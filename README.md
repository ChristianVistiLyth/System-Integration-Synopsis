# System Integration Synopsis

Kode til min synopsis til eksamen i System Integration (E2026) på EASV om emnet *A deployment while messages are still arriving*: Hvad sker der med de jobs, en worker er i gang med, når den bliver udskiftet under en deployment?

## Indhold

- [CONTRIBUTING.md](CONTRIBUTING.md): sådan arbejder vi i repoet.
- [docker-compose.yml](docker-compose.yml): API, worker, RabbitMQ og Postgres.
- [db/init.sql](db/init.sql): databaseskemaet, som tæller jobs, leveringer og udførte trin.
- [src/Api](src/Api): API'et, som opretter jobs og lægger dem i køen.
- [src/Worker](src/Worker): workeren, som henter jobs fra køen og udfører deres trin.
- [scripts/eksperiment.ps1](scripts/eksperiment.ps1): eksperimentet, som sammenligner de tre varianter.

## Varianterne

Hver variant tilføjer én mekanisme. Alle sender ack efter endt arbejde.

| Variant | Graceful shutdown | Idempotente trin |
|---|---|---|
| 1 | Nej, workeren stopper med det samme | Nej |
| 2 | Ja | Nej |
| 3 | Ja | Ja |

Ved graceful shutdown gør workeren følgende, når den får SIGTERM:

1. Den stopper med at tage nye beskeder fra køen.
2. Den giver igangværende jobs 5 sekunder til at blive færdige.
3. Jobs, der ikke er færdige til den tid, giver den tilbage til køen.
4. Den lukker ned, før Docker dræber den.

Fristerne passer sammen: workerens 5 sekunder er kortere end de 10 sekunder, .NET venter, og de er igen kortere end de 15 sekunder, Docker venter, før den sender SIGKILL.

Med idempotente trin tjekker workeren, når den modtager et job, hvilke trin der allerede er udført. Dem springer den over, så et job, der er givet tilbage eller leveret igen, fortsætter, hvor det slap, i stedet for at starte forfra.

Vælg varianten med miljøvariablen `VARIANT`, før du starter. Standard er variant 1:

```powershell
$env:VARIANT = "2"
```

## Kør eksperimentet

Kræver Docker Desktop og PowerShell. Kør fra repoets rod:

```powershell
./scripts/eksperiment.ps1
```

For hver variant starter scriptet forfra med en tom database og en tom kø. Det opretter fire jobs med 6, 8, 12 og 14 trin og udskifter workeren efter 4,5 sekunder. Når alle jobs er færdige, tæller det op i databasen. Undervejs viser det, hvad den gamle og den nye worker logger, og til sidst skriver det en sammenligningstabel i Markdown. Det tager cirka 3 minutter og rydder op efter sig.

Kun tabellen går til output, så du kan gemme den i en fil:

```powershell
./scripts/eksperiment.ps1 > resultat.md
```

Du kan vælge andre varianter, jobs og tidspunkt, fx `-Variants 2, 3 -Steps 10, 20 -DeployAfter 8`.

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

API'et gemmer jobbet i databasen og lægger en besked i køen `jobs`. Workeren henter beskeden og udfører et trin i sekundet. Følg med i workerens log:

```powershell
docker compose logs -f worker
```

RabbitMQ's management-UI ligger på http://localhost:15672 med brugernavn og adgangskode `jobs`. Under Queues kan du se beskederne i køen. Det er kun til lokal brug.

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
