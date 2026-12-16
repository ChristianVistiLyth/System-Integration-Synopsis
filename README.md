# System Integration Synopsis

Kode til min synopsis til eksamen i System Integration (E2026) på EASV om emnet *A deployment while messages are still arriving*: Hvad sker der med de jobs, en worker er i gang med, når den bliver udskiftet under en deployment?

## Indhold

- [CONTRIBUTING.md](CONTRIBUTING.md): sådan arbejder vi i repoet.
- [docker-compose.yml](docker-compose.yml): API, worker, RabbitMQ og Postgres.
- [db/init.sql](db/init.sql): databaseskemaet, som tæller jobs, leveringer og udførte trin.
- [src/Api](src/Api): API'et, som opretter jobs og lægger dem i køen.
- [src/Worker](src/Worker): workeren, som henter jobs fra køen og udfører deres trin. Lige nu er det variant 1: ack efter endt arbejde, men ingen graceful shutdown og ingen idempotente trin.

## Sådan kører du det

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
