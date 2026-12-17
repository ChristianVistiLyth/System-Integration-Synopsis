using System.Diagnostics;
using System.Text.Json;
using Npgsql;
using RabbitMQ.Client;
using RabbitMQ.Client.Events;

// Henter jobs fra queuen og udfører deres trin. Workeren bruger altid manual ack og graceful shutdown.
// Worker:IdempotentSteps slår idempotente trin til, så et job fortsætter, hvor det slap.
sealed class JobWorker(NpgsqlDataSource db, IConfiguration config, ILogger<JobWorker> logger) : BackgroundService
{
    const string Queue = "jobs";

    // Containerens hostname, så man kan se, hvilken worker der gjorde hvad.
    static readonly string Worker = Environment.MachineName;

    readonly bool idempotentSteps = config.GetValue("Worker:IdempotentSteps", false);
    readonly int stepMs = config.GetValue("Worker:StepMs", 1000);
    readonly ushort concurrency = config.GetValue<ushort>("Worker:Concurrency", 4);
    readonly int shutdownTimeoutSeconds = config.GetValue("Worker:ShutdownTimeoutSeconds", 5);

    // Bliver annulleret, når workerens shutdown timeout er gået.
    // Jobs, der ikke er færdige til den tid, giver op og sendes tilbage til queuen.
    readonly CancellationTokenSource shutdownTimeout = new();

    // Antal jobs, workeren arbejder på lige nu.
    int inFlight;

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

        // Prefetch: RabbitMQ sender højst så mange messages uden ack til workeren.
        // Det er det samme tal som concurrency, så workeren aldrig holder på messages, den ikke arbejder på.
        await channel.BasicQosAsync(prefetchSize: 0, prefetchCount: concurrency, global: false, stoppingToken);

        // Jobs bliver ikke afbrudt af SIGTERM, men først når shutdown timeout er gået.
        var consumer = new AsyncEventingBasicConsumer(channel);
        consumer.ReceivedAsync += (_, delivery) => HandleAsync(channel, delivery, shutdownTimeout.Token);

        // autoAck: false er manual ack. RabbitMQ beholder messagen, indtil workeren sender ack.
        var consumerTag = await channel.BasicConsumeAsync(Queue, autoAck: false, consumer, stoppingToken);
        logger.LogInformation("Worker {Worker} er klar: idempotente trin {Idempotent}, {Concurrency} jobs ad gangen, {StepMs} ms pr. trin",
            Worker, idempotentSteps ? "til" : "fra", concurrency, stepMs);

        try
        {
            await Task.Delay(Timeout.Infinite, stoppingToken);
        }
        catch (OperationCanceledException)
        {
            // stoppingToken bliver annulleret, når containeren får SIGTERM.
        }

        // Graceful shutdown.
        var stopwatch = Stopwatch.StartNew();
        logger.LogInformation("SIGTERM: tager ikke flere messages og giver {InFlight} igangværende job(s) {Seconds} s til at blive færdige",
            Volatile.Read(ref inFlight), shutdownTimeoutSeconds);

        // 1. Stop consumeren, så workeren ikke får flere messages. Messages, der ankommer nu,
        //    bliver i queuen, til den nye worker er klar.
        await channel.BasicCancelAsync(consumerTag);

        // 2. Start shutdown timeout. Når den er gået, giver de jobs, der stadig kører, op.
        shutdownTimeout.CancelAfter(TimeSpan.FromSeconds(shutdownTimeoutSeconds));

        // 3. Vent, til alle jobs enten er færdige eller sendt tilbage til queuen.
        while (Volatile.Read(ref inFlight) > 0)
            await Task.Delay(100);

        logger.LogInformation("Nedlukning færdig efter {Seconds:F1} s", stopwatch.Elapsed.TotalSeconds);
    }

    async Task HandleAsync(IChannel channel, BasicDeliverEventArgs delivery, CancellationToken timeoutToken)
    {
        Interlocked.Increment(ref inFlight);
        var job = JsonSerializer.Deserialize<JobMessage>(delivery.Body.Span, JsonSerializerOptions.Web)!;
        long deliveryId = 0;
        var step = 0;

        try
        {
            deliveryId = (long)(await QueryAsync(
                "INSERT INTO deliveries (job_id, worker, redelivered) VALUES ($1, $2, $3) RETURNING id",
                job.JobId, Worker, delivery.Redelivered))!;
            logger.LogInformation("Job {JobId} startet: {Steps} trin (leveret igen: {Redelivered})",
                job.JobId, job.Steps, delivery.Redelivered);

            // Idempotente trin: Hent de trin, der allerede er udført for jobbet, fx af en worker,
            // der blev stoppet. De bliver sprunget over, så jobbet fortsætter, hvor det slap.
            var doneSteps = idempotentSteps ? await GetDoneStepsAsync(job.JobId) : [];
            if (doneSteps.Count > 0)
                logger.LogInformation("Job {JobId} fortsætter: {Done} af {Steps} trin er allerede udført",
                    job.JobId, doneSteps.Count, job.Steps);

            for (step = 1; step <= job.Steps; step++)
            {
                if (doneSteps.Contains(step))
                    continue; // idempotent: trinnet er allerede udført, så det udføres ikke igen

                await Task.Delay(stepMs, timeoutToken); // det simulerede arbejde
                await QueryAsync(                       // den simulerede sideeffekt
                    "INSERT INTO step_executions (job_id, step, worker) VALUES ($1, $2, $3)",
                    job.JobId, step, Worker);
            }

            await QueryAsync("UPDATE jobs SET completed_at = now() WHERE id = $1", job.JobId);
            await QueryAsync("UPDATE deliveries SET outcome = 'completed' WHERE id = $1", deliveryId);

            // Manual ack, når jobbet er færdigt: først nu må RabbitMQ slette messagen.
            await channel.BasicAckAsync(delivery.DeliveryTag, multiple: false);
            logger.LogInformation("Job {JobId} færdigt", job.JobId);
        }
        catch (OperationCanceledException)
        {
            // Shutdown timeout er gået. Send messagen tilbage til queuen med nack og requeue,
            // så den nye worker kan tage jobbet.
            await QueryAsync("UPDATE deliveries SET outcome = 'handed_back' WHERE id = $1", deliveryId);
            await channel.BasicNackAsync(delivery.DeliveryTag, multiple: false, requeue: true);
            logger.LogWarning("Job {JobId} sendt tilbage under trin {Step}/{Steps}: shutdown timeout er gået", job.JobId, step, job.Steps);
        }
        catch (Exception ex)
        {
            logger.LogError(ex, "Job {JobId} fejlede under trin {Step}/{Steps}", job.JobId, step, job.Steps);
        }
        finally
        {
            Interlocked.Decrement(ref inFlight);
        }
    }

    async Task<HashSet<int>> GetDoneStepsAsync(int jobId)
    {
        var steps = (int[])(await QueryAsync(
            "SELECT coalesce(array_agg(DISTINCT step), '{}') FROM step_executions WHERE job_id = $1", jobId))!;
        return [.. steps];
    }

    async Task<object?> QueryAsync(string sql, params object[] values)
    {
        await using var command = db.CreateCommand(sql);
        foreach (var value in values)
            command.Parameters.AddWithValue(value);
        return await command.ExecuteScalarAsync();
    }

    public override void Dispose()
    {
        shutdownTimeout.Dispose();
        base.Dispose();
    }
}
