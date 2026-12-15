# System Integration Synopsis

Synopsis til eksamen i System Integration (E2026) på EASV om emnet *A deployment while messages are still arriving*: Hvad sker der med de jobs, en worker er i gang med, når den bliver udskiftet under en deployment?

## Indhold

- [synopsis/synopsis.md](synopsis/synopsis.md): synopsen (udkast).
- [CONTRIBUTING.md](CONTRIBUTING.md): sådan arbejder vi i repoet.
- [docker-compose.yml](docker-compose.yml): RabbitMQ og Postgres.
- [db/init.sql](db/init.sql): databaseskemaet, som tæller jobs, leveringer og udførte trin.

API og worker kommer til i de næste trin.

## Sådan kører du det

Kræver Docker Desktop. Start RabbitMQ og Postgres, og vent, til de er klar:

```powershell
docker compose up -d --wait
```

RabbitMQ's management-UI ligger på http://localhost:15672 med brugernavn og adgangskode `jobs`. Det er kun til lokal brug.

Se tabellerne i databasen:

```powershell
docker compose exec postgres psql -U jobs -d jobs -c "\dt"
```

Stop alt, og slet data:

```powershell
docker compose down -v
```
