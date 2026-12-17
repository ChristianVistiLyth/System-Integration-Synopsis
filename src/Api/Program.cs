using System.Text.Json;
using Npgsql;
using RabbitMQ.Client;

const string Queue = "jobs";

var builder = WebApplication.CreateBuilder(args);

// Forbindelserne til Postgres og RabbitMQ. Værdierne kommer fra docker-compose.yml.
var db = NpgsqlDataSource.Create(builder.Configuration.GetConnectionString("Postgres")!);
var factory = new ConnectionFactory { Uri = new Uri(builder.Configuration.GetConnectionString("RabbitMQ")!) };
await using var connection = await factory.CreateConnectionAsync("api");
await using var channel = await connection.CreateChannelAsync();

// Queuen er durable, så den overlever en genstart af RabbitMQ.
// Workeren erklærer den på samme måde, så det er lige meget, hvem der starter først.
await channel.QueueDeclareAsync(Queue, durable: true, exclusive: false, autoDelete: false);

// En channel må ikke bruges af flere requests på samme tid, så kun én sender ad gangen.
var publishLock = new SemaphoreSlim(1, 1);

var app = builder.Build();

app.MapGet("/health", () => Results.Ok("ok"));

app.MapPost("/jobs", async (CreateJob request) =>
{
    if (request.Steps is < 1 or > 100)
        return Results.BadRequest("steps skal være mellem 1 og 100");

    // 1. Gem jobbet, så vi bagefter kan se, om det blev gjort færdigt.
    await using var insert = db.CreateCommand("INSERT INTO jobs (steps) VALUES ($1) RETURNING id");
    insert.Parameters.AddWithValue(request.Steps);
    var id = (int)(await insert.ExecuteScalarAsync())!;

    // 2. Læg en message i queuen. Persistent betyder, at RabbitMQ gemmer den på disk.
    //    API'et venter ikke på workeren, så det tager også imod jobs, mens workeren udskiftes.
    var body = JsonSerializer.SerializeToUtf8Bytes(new JobMessage(id, request.Steps), JsonSerializerOptions.Web);
    var properties = new BasicProperties { Persistent = true };

    await publishLock.WaitAsync();
    try
    {
        await channel.BasicPublishAsync(exchange: "", routingKey: Queue, mandatory: false, properties, body);
    }
    finally
    {
        publishLock.Release();
    }

    return Results.Accepted(value: new { id, request.Steps });
});

app.Run();

// Det, klienten sender: { "steps": 10 }
record CreateJob(int Steps);

// Messagen i queuen: { "jobId": 1, "steps": 10 }
record JobMessage(int JobId, int Steps);
