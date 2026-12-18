# System Integration Synopsis

Kode til min synopsis til eksamen i System Integration (E2026) på EASV: *Afbrudte jobs under en deployment*. Hvad sker der med de jobs, en worker er i gang med, når den bliver udskiftet, og hvordan undgår man, at de går tabt, bliver udført to gange eller bliver unødigt forsinket?

## Casen

Synopsen bruger udsendelse af nyhedsbreve som case. Koden bruger de generelle navne:

- Et job er ét nyhedsbrev med en liste af modtagere. Message'en i queuen indeholder kun antallet af modtagere (`steps`), og modtagerne er nummereret fra 1.
- Et trin sender nyhedsbrevet til én modtager på listen. I testen skriver trinnet en række med modtagerens nummer i `step_executions` i stedet for at sende en e-mail.
- Dobbelte trin i eksperimentets tabel er dobbelte e-mails, og et tabt job er et nyhedsbrev, der aldrig blev sendt færdigt.

## Indhold

- [CONTRIBUTING.md](CONTRIBUTING.md): sådan arbejder vi i repoet.
- [docker-compose.yml](docker-compose.yml): API, worker, RabbitMQ og Postgres.
- [db/init.sql](db/init.sql): databaseskemaet, som tæller jobs, leveringer og udførte trin.
- [src/Api](src/Api): API'et, som opretter jobs og lægger dem i queuen.
- [src/Worker](src/Worker): workeren, som henter jobs fra queuen og udfører deres trin.
- [scripts/eksperiment.ps1](scripts/eksperiment.ps1): eksperimentet, som sammenligner workeren uden og med idempotente trin.
- [scripts/demo.ps1](scripts/demo.ps1): en demo af udskiftningen til en præsentation.
- [docs/diagrammer](docs/diagrammer): sekvensdiagrammer over udskiftningen uden og med idempotente trin. Se [Diagrammerne](#diagrammerne).

## Workeren

Workeren bruger altid manual ack: Den sender ack, når et job er færdigt, og først da sletter RabbitMQ messagen.

Den bruger også altid graceful shutdown. Når den får SIGTERM, gør den følgende:

1. Den tager ikke flere messages: Den afmelder sit abonnement på queuen med `BasicCancelAsync`, men beholder forbindelsen, så den stadig kan sende ack og nack. Messages, der ankommer nu, bliver i queuen, til den nye worker er klar.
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

## Demo til en præsentation

`scripts/demo.ps1` viser udskiftningen live for én variant ad gangen. Kør fra repoets rod, uden idempotente trin:

```powershell
./scripts/demo.ps1
```

Eller med idempotente trin:

```powershell
./scripts/demo.ps1 -Idempotent
```

Scriptet starter det hele forfra og venter, til du trykker Enter. Imens kan du stille skærmen op med tre vinduer:

1. En terminal i repoets rod med workerens log. Den følger med fra den gamle worker over i den nye:

   ```powershell
   docker compose logs -f worker
   ```

2. RabbitMQ's management-UI på http://localhost:15672 under Queues og `jobs`. Her går Consumers fra 1 til 0 og tilbage til 1, mens nye messages venter som Ready. UI'et opdaterer tallene cirka hvert 5. sekund.
3. Terminalen med demo-scriptet.

Når du trykker Enter, kører scriptet samme forløb som eksperimentet. Bagefter viser det, hvad Docker gjorde under deploymentet: Kun workeren bliver genskabt, og RabbitMQ og Postgres kører videre. Derefter viser det ud fra workernes egne tidsstempler, hvor længe der ikke kørte nogen worker (cirka 2 sekunder), og hvor længe ingen worker tog nye messages (cirka 7 sekunder). Hullet skyldes, at Compose stopper den gamle worker, før den starter den nye. Ved en rolling upgrade ville den nye worker starte først. I loggen er det tidsstemplerne på den gamle workers `Nedlukning færdig` og den nye workers `er klar`. Til sidst viser det fra Postgres, hvor mange trin de fire første jobs fik udført, og hvilke workers der fik dem. I loggen kan du se workerens navn skifte til den nye containers id, og de to lange jobs starte igen med `leveret igen: True`.

Containerne kører videre bagefter. Stop dem med `docker compose down -v`. Næste kørsel af scriptet starter forfra, så loggen skal også startes igen.

## Diagrammerne

[docs/diagrammer](docs/diagrammer) har et sekvensdiagram for hver variant, både som Mermaid-fil (`.mmd`) og som PNG. Tiderne i diagrammerne er regnet fra det øjeblik, den gamle worker får de fire første jobs. De er målt i tre kørsler af eksperimentet for hver variant og afrundet, fordi de flytter sig et par tiendedele fra kørsel til kørsel. Byg en PNG igen fra repoets rod:

```powershell
npx -y -p @mermaid-js/mermaid-cli@11 mmdc -i docs/diagrammer/uden-idempotente-trin.mmd -o docs/diagrammer/uden-idempotente-trin.png -c docs/diagrammer/mermaid-config.json -b white -s 3 -w 900
```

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
