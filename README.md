# System Integration Synopsis

Kode til min synopsis til eksamen i System Integration (E2026) på EASV om emnet *A deployment while messages are still arriving*: Hvad sker der med de jobs, en worker er i gang med, når den bliver udskiftet under en deployment?

## Indhold

- [CONTRIBUTING.md](CONTRIBUTING.md): sådan arbejder vi i repoet.
- [docker-compose.yml](docker-compose.yml): API, RabbitMQ og Postgres.
- [db/init.sql](db/init.sql): databaseskemaet, som tæller jobs, leveringer og udførte trin.
- [src/Api](src/Api): API'et, som opretter jobs og lægger dem i køen.

Workeren kommer til i næste trin.

## Sådan kører du det

Kræver Docker Desktop. Byg og start det hele, og vent, til RabbitMQ og Postgres er klar:

```powershell
docker compose up -d --build --wait
```

Opret et job med 5 trin:

```powershell
Invoke-RestMethod -Method Post http://localhost:5080/jobs -ContentType application/json -Body '{"steps":5}'
```

API'et gemmer jobbet i databasen, lægger en besked i køen `jobs` og svarer med jobbets id.

RabbitMQ's management-UI ligger på http://localhost:15672 med brugernavn og adgangskode `jobs`. Under Queues kan du se beskederne i køen. Det er kun til lokal brug.

Se jobbene i databasen:

```powershell
docker compose exec postgres psql -U jobs -d jobs -c "SELECT * FROM jobs"
```

Stop alt, og slet data:

```powershell
docker compose down -v
```
