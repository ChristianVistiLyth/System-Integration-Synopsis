# System Integration Synopsis

Kode til min synopsis til eksamen i System Integration (E2026) på EASV om emnet *A deployment while messages are still arriving*: Hvad sker der med de jobs, en worker er i gang med, og med de messages, der stadig ankommer, når workeren bliver udskiftet under en deployment?

## Indhold

- [CONTRIBUTING.md](CONTRIBUTING.md): sådan arbejder vi i repoet.
- [docker-compose.yml](docker-compose.yml): API, worker, RabbitMQ og Postgres.
- [db/init.sql](db/init.sql): databaseskemaet, som tæller jobs, leveringer og udførte trin.
- [src/Api](src/Api): API'et, som opretter jobs og lægger dem i queuen.
- [src/Worker](src/Worker): workeren, som henter jobs fra queuen og udfører deres trin.
- [scripts/eksperiment.ps1](scripts/eksperiment.ps1): eksperimentet, som sammenligner workeren uden og med idempotente trin.

## Workeren

Workeren bruger altid manual ack: Den sender ack, når et job er færdigt, og først da sletter RabbitMQ messagen.

Den bruger også altid graceful shutdown. Når den får SIGTERM, gør den følgende:

1. Den stopper sin consumer, så den ikke får flere messages. Messages, der ankommer nu, bliver i queuen, til den nye worker er klar.
2. Den giver igangværende jobs 5 sekunder til at blive færdige. Det er workerens shutdown timeout.
3. Jobs, der ikke er færdige til den tid, sender den tilbage til queuen med nack.
4. Den lukker ned, før Docker dræber den.

Tiderne passer sammen: Workerens shutdown timeout på 5 sekunder er kortere end .NET's ShutdownTimeout på 10 sekunder, og den er igen kortere end Dockers grace period på 15 sekunder, før Docker sender SIGKILL.

## Idempotente trin

Med idempotente trin tjekker workeren, når den modtager et job, hvilke trin der allerede er udført. Dem springer den over, så et job, der er sendt tilbage eller leveret igen, fortsætter, hvor det slap, i stedet for at starte forfra.

Idempotente trin er slået fra som standard. Slå dem til med miljøvariablen `IDEMPOTENT`, før du starter:

```powershell
$env:IDEMPOTENT = "true"
```

## Kør eksperimentet

Kræver Docker Desktop og PowerShell. Kør fra repoets rod:

```powershell
./scripts/eksperiment.ps1
```

Scriptet kører eksperimentet to gange: uden og med idempotente trin. Hver gang starter det forfra med en tom database og en tom queue. Det opretter fire jobs med 6, 8, 12 og 14 trin og udskifter workeren efter 4,5 sekunder. Samtidig sender det 10 nye jobs med 2 trin, ét i sekundet, så der stadig ankommer messages, mens den gamle worker lukker ned, og mens den nye starter. Når alle jobs er færdige, tæller det op i databasen. Undervejs viser det, hvad den gamle og den nye worker logger, og til sidst skriver det en sammenligningstabel i Markdown. Det tager 2-3 minutter og rydder op efter sig.

Kun tabellen går til output, så du kan gemme den i en fil:

```powershell
./scripts/eksperiment.ps1 > resultat.md
```

Du kan vælge andre varianter, jobs og tidspunkter, fx `-Variants med -Steps 10, 20 -DeployAfter 8 -NewJobs 20`.

Tallene kan flytte sig ét trin fra kørsel til kørsel, fordi workeren ikke altid er nået lige langt, når den bliver udskiftet. Mønsteret mellem varianterne er det samme.

## Prøv det selv

Kræver Docker Desktop. Byg og start det hele, og vent, til RabbitMQ og Postgres er klar:

```powershell
docker compose up -d --build --wait
```

Opret et job med 10 trin:

```powershell
Invoke-RestMethod -Method Post http://localhost:5080/jobs -ContentType application/json -Body '{"steps":10}'
```

API'et gemmer jobbet i databasen og lægger en message i queuen `jobs`. Workeren henter messagen og udfører et trin i sekundet. Følg med i workerens log:

```powershell
docker compose logs -f worker
```

RabbitMQ's management-UI ligger på http://localhost:15672 med brugernavn og adgangskode `jobs`. Under Queues kan du se de messages, der ligger i queuen. Det er kun til lokal brug.

## Udskift workeren, mens den arbejder

Opret nogle jobs, og udskift workeren, mens de kører. Compose stopper den gamle worker med SIGTERM og starter en ny:

```powershell
docker compose up -d --force-recreate worker
```

Se bagefter, hvilke trin der blev udført mere end én gang:

```powershell
docker compose exec postgres psql -U jobs -d jobs -c "SELECT job_id, step, count(*) FROM step_executions GROUP BY job_id, step HAVING count(*) > 1 ORDER BY job_id, step"
```

Stop alt, og slet data:

```powershell
docker compose down -v
```
