using Npgsql;

var builder = Host.CreateApplicationBuilder(args);

// Én linje pr. logbesked med millisekunder, så man kan følge en nedlukning i loggen.
builder.Logging.AddSimpleConsole(options =>
{
    options.SingleLine = true;
    options.TimestampFormat = "HH:mm:ss.fff ";
});

// Så længe venter .NET på, at workeren lukker ned efter SIGTERM. Det skal være længere end
// workerens shutdown timeout (5 s) og kortere end Dockers grace period (15 s).
builder.Services.Configure<HostOptions>(options => options.ShutdownTimeout = TimeSpan.FromSeconds(10));

builder.Services.AddSingleton(NpgsqlDataSource.Create(builder.Configuration.GetConnectionString("Postgres")!));
builder.Services.AddHostedService<JobWorker>();

builder.Build().Run();

// Messagen i queuen, som API'et sender den: { "jobId": 1, "steps": 10 }
record JobMessage(int JobId, int Steps);
