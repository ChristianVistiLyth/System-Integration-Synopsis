using System.Text.Json;
using Npgsql;
using RabbitMQ.Client;
using RabbitMQ.Client.Events;

// Henter jobs fra køen og udfører deres trin. Det her er variant 1:
// ack efter endt arbejde, men ingen graceful shutdown og ingen idempotente trin.
sealed class JobWorker(NpgsqlDataSource db, IConfiguration config, ILogger<JobWorker> logger) : BackgroundService
{
    const string Queue = "jobs";

    // Containerens hostname, så man kan se, hvilken worker der gjorde hvad.
    static readonly string Worker = Environment.MachineName;

    readonly int stepMs = config.GetValue("Worker:StepMs", 1000);
    readonly ushort concurrency = config.GetValue<ushort>("Worker:Concurrency", 4);

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var factory = new ConnectionFactory
        {
            Uri = new Uri(config.GetConnectionString("RabbitMQ")!),
            // Så mange jobs kan workeren arbejde på samtidig.
            ConsumerDispatchConcurrency = concurrency,
        };
        await using var connection = await factory.CreateConnectionAsync($"worker {Worker}", stoppingToken);
        await using var channel = await connection.CreateChannelAsync(cancellationToken: stoppingToken);

        await channel.QueueDeclareAsync(Queue, durable: true, exclusive: false, autoDelete: false,
            cancellationToken: stoppingToken);

        // Prefetch: RabbitMQ sender højst så mange beskeder uden ack til workeren.
        // Det er det samme tal som concurrency, så workeren aldrig holder på beskeder, den ikke arbejder på.
        await channel.BasicQosAsync(prefetchSize: 0, prefetchCount: concurrency, global: false, stoppingToken);

        var consumer = new AsyncEventingBasicConsumer(channel);
        consumer.ReceivedAsync += (_, delivery) => HandleAsync(channel, delivery, stoppingToken);

        // autoAck: false er manuel ack. RabbitMQ beholder beskeden, indtil workeren sender ack.
        await channel.BasicConsumeAsync(Queue, autoAck: false, consumer, stoppingToken);
        logger.LogInformation("Worker {Worker} er klar: {Concurrency} jobs ad gangen, {StepMs} ms pr. trin",
            Worker, concurrency, stepMs);

        try
        {
            await Task.Delay(Timeout.Infinite, stoppingToken);
        }
        catch (OperationCanceledException)
        {
            // stoppingToken bliver annulleret, når containeren får SIGTERM.
        }

        // Variant 1 stopper med det samme. Igangværende jobs er afbrudt uden ack, og når
        // forbindelsen lukker her, lægger RabbitMQ deres beskeder tilbage i køen.
        logger.LogInformation("SIGTERM: stopper med det samme");
    }

    async Task HandleAsync(IChannel channel, BasicDeliverEventArgs delivery, CancellationToken stoppingToken)
    {
        var job = JsonSerializer.Deserialize<JobMessage>(delivery.Body.Span, JsonSerializerOptions.Web)!;
        var step = 0;

        try
        {
            var deliveryId = (long)(await QueryAsync(
                "INSERT INTO deliveries (job_id, worker, redelivered) VALUES ($1, $2, $3) RETURNING id",
                job.JobId, Worker, delivery.Redelivered))!;
            logger.LogInformation("Job {JobId} startet: {Steps} trin (leveret igen: {Redelivered})",
                job.JobId, job.Steps, delivery.Redelivered);

            for (step = 1; step <= job.Steps; step++)
            {
                await Task.Delay(stepMs, stoppingToken); // det simulerede arbejde
                await QueryAsync(                         // den simulerede sideeffekt
                    "INSERT INTO step_executions (job_id, step, worker) VALUES ($1, $2, $3)",
                    job.JobId, step, Worker);
            }

            await QueryAsync("UPDATE jobs SET completed_at = now() WHERE id = $1", job.JobId);
            await QueryAsync("UPDATE deliveries SET outcome = 'completed' WHERE id = $1", deliveryId);

            // Ack efter endt arbejde: først nu må RabbitMQ glemme beskeden.
            await channel.BasicAckAsync(delivery.DeliveryTag, multiple: false);
            logger.LogInformation("Job {JobId} færdigt", job.JobId);
        }
        catch (OperationCanceledException)
        {
            logger.LogWarning("Job {JobId} afbrudt under trin {Step}/{Steps} uden ack", job.JobId, step, job.Steps);
        }
        catch (Exception ex)
        {
            logger.LogError(ex, "Job {JobId} fejlede under trin {Step}/{Steps}", job.JobId, step, job.Steps);
        }
    }

    async Task<object?> QueryAsync(string sql, params object[] values)
    {
        await using var command = db.CreateCommand(sql);
        foreach (var value in values)
            command.Parameters.AddWithValue(value);
        return await command.ExecuteScalarAsync();
    }
}
