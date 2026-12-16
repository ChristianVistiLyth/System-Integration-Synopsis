using System.Diagnostics;
using System.Text.Json;
using Npgsql;
using RabbitMQ.Client;
using RabbitMQ.Client.Events;

// Henter jobs fra køen og udfører deres trin. Varianten vælges med Worker:Variant,
// og hver variant tilføjer én mekanisme, som i synopsens tabel:
//   1: ack efter endt arbejde
//   2: + graceful shutdown
//   3: + idempotente trin
sealed class JobWorker(NpgsqlDataSource db, IConfiguration config, ILogger<JobWorker> logger) : BackgroundService
{
    const string Queue = "jobs";

    // Containerens hostname, så man kan se, hvilken worker der gjorde hvad.
    static readonly string Worker = Environment.MachineName;

    readonly int variant = config.GetValue("Worker:Variant", 1);
    readonly int stepMs = config.GetValue("Worker:StepMs", 1000);
    readonly ushort concurrency = config.GetValue<ushort>("Worker:Concurrency", 4);
    readonly int drainSeconds = config.GetValue("Worker:DrainSeconds", 5);

    bool GracefulShutdown => variant >= 2;
    bool IdempotentSteps => variant >= 3;

    // Bliver annulleret, når fristen ved graceful shutdown er gået.
    // Jobs, der ikke er færdige til den tid, giver op og afleveres til køen igen.
    readonly CancellationTokenSource drainDeadline = new();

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

        // Prefetch: RabbitMQ sender højst så mange beskeder uden ack til workeren.
        // Det er det samme tal som concurrency, så workeren aldrig holder på beskeder, den ikke arbejder på.
        await channel.BasicQosAsync(prefetchSize: 0, prefetchCount: concurrency, global: false, stoppingToken);

        // Variant 1 afbryder jobs, så snart containeren får SIGTERM (stoppingToken).
        // Variant 2 lader dem køre videre, indtil fristen er gået (drainDeadline).
        var jobToken = GracefulShutdown ? drainDeadline.Token : stoppingToken;

        var consumer = new AsyncEventingBasicConsumer(channel);
        consumer.ReceivedAsync += (_, delivery) => HandleAsync(channel, delivery, jobToken);

        // autoAck: false er manuel ack. RabbitMQ beholder beskeden, indtil workeren sender ack.
        var consumerTag = await channel.BasicConsumeAsync(Queue, autoAck: false, consumer, stoppingToken);
        logger.LogInformation("Worker {Worker} er klar: variant {Variant}, {Concurrency} jobs ad gangen, {StepMs} ms pr. trin",
            Worker, variant, concurrency, stepMs);

        try
        {
            await Task.Delay(Timeout.Infinite, stoppingToken);
        }
        catch (OperationCanceledException)
        {
            // stoppingToken bliver annulleret, når containeren får SIGTERM.
        }

        if (!GracefulShutdown)
        {
            // Variant 1 stopper med det samme. Igangværende jobs er afbrudt uden ack, og når
            // forbindelsen lukker her, lægger RabbitMQ deres beskeder tilbage i køen.
            logger.LogInformation("SIGTERM: stopper med det samme");
            return;
        }

        // Variant 2: graceful shutdown.
        var stopwatch = Stopwatch.StartNew();
        logger.LogInformation("SIGTERM: tager ikke flere jobs og giver {InFlight} igangværende job(s) {Seconds} s til at blive færdige",
            Volatile.Read(ref inFlight), drainSeconds);

        // 1. Stop med at tage nye beskeder fra køen.
        await channel.BasicCancelAsync(consumerTag);

        // 2. Start fristen. Når den er gået, giver de jobs, der stadig kører, op.
        drainDeadline.CancelAfter(TimeSpan.FromSeconds(drainSeconds));

        // 3. Vent, til alle jobs enten er færdige eller givet tilbage til køen.
        while (Volatile.Read(ref inFlight) > 0)
            await Task.Delay(100);

        logger.LogInformation("Nedlukning færdig efter {Seconds:F1} s", stopwatch.Elapsed.TotalSeconds);
    }

    async Task HandleAsync(IChannel channel, BasicDeliverEventArgs delivery, CancellationToken jobToken)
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

            // Variant 3: Hent de trin, der allerede er udført for jobbet, fx af en worker,
            // der blev stoppet. De bliver sprunget over, så jobbet fortsætter, hvor det slap.
            var doneSteps = IdempotentSteps ? await GetDoneStepsAsync(job.JobId) : [];
            if (doneSteps.Count > 0)
                logger.LogInformation("Job {JobId} fortsætter: {Done} af {Steps} trin er allerede udført",
                    job.JobId, doneSteps.Count, job.Steps);

            for (step = 1; step <= job.Steps; step++)
            {
                if (doneSteps.Contains(step))
                    continue; // idempotent: trinnet er allerede udført, så det udføres ikke igen

                await Task.Delay(stepMs, jobToken); // det simulerede arbejde
                await QueryAsync(                    // den simulerede sideeffekt
                    "INSERT INTO step_executions (job_id, step, worker) VALUES ($1, $2, $3)",
                    job.JobId, step, Worker);
            }

            await QueryAsync("UPDATE jobs SET completed_at = now() WHERE id = $1", job.JobId);
            await QueryAsync("UPDATE deliveries SET outcome = 'completed' WHERE id = $1", deliveryId);

            // Ack efter endt arbejde: først nu må RabbitMQ glemme beskeden.
            await channel.BasicAckAsync(delivery.DeliveryTag, multiple: false);
            logger.LogInformation("Job {JobId} færdigt", job.JobId);
        }
        catch (OperationCanceledException) when (!GracefulShutdown)
        {
            // Variant 1: ingen ack. RabbitMQ lægger beskeden tilbage i køen, når forbindelsen lukker.
            logger.LogWarning("Job {JobId} afbrudt under trin {Step}/{Steps} uden ack", job.JobId, step, job.Steps);
        }
        catch (OperationCanceledException)
        {
            // Variant 2: fristen er gået. Giv beskeden tilbage til køen med nack og requeue,
            // så en anden worker kan tage jobbet med det samme.
            await QueryAsync("UPDATE deliveries SET outcome = 'handed_back' WHERE id = $1", deliveryId);
            await channel.BasicNackAsync(delivery.DeliveryTag, multiple: false, requeue: true);
            logger.LogWarning("Job {JobId} givet tilbage under trin {Step}/{Steps}: fristen er gået", job.JobId, step, job.Steps);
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
        drainDeadline.Dispose();
        base.Dispose();
    }
}
