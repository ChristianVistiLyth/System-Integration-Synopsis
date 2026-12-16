using Npgsql;

var builder = Host.CreateApplicationBuilder(args);

// Én linje pr. logbesked med millisekunder, så man kan følge en nedlukning i loggen.
builder.Logging.AddSimpleConsole(options =>
{
    options.SingleLine = true;
    options.TimestampFormat = "HH:mm:ss.fff ";
});

builder.Services.AddSingleton(NpgsqlDataSource.Create(builder.Configuration.GetConnectionString("Postgres")!));
builder.Services.AddHostedService<JobWorker>();

builder.Build().Run();

// Beskeden i køen, som API'et sender den: { "jobId": 1, "steps": 10 }
record JobMessage(int JobId, int Steps);
