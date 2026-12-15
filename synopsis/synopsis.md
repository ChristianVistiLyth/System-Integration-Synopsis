# En deployment, mens beskeder stadig ankommer

System Integration (E2026), EASV. Afleveres 18. december 2026.

> **Status: udkast.** Afsnit 2 er besluttet. De andre afsnit indeholder noter om de beslutninger, der er truffet indtil nu, og skrives som prosa senere.

## 1. Indledning og motivation

Noter:

- Emnet fra underviseren: *A deployment while messages are still arriving*.
- Valgt fejlscenarie: en planlagt udskiftning af en worker under en deployment. Af de fire scenarier, vi overvejede, er det det hyppigste, fordi det sker ved hver deploy, hver nedskalering og hver opgradering af clusteret.
- Ændringer i et kørende system er den hyppigste årsag til nedbrud. Beyer et al. (2016) anslår, at det gælder omkring 70 % af nedbruddene.
- Docker og Kubernetes giver workeren et varsel (SIGTERM) og en frist, men de ved ikke, at workeren er midt i et job. Det er workeren og brokeren, der afgør, hvad der sker med jobbet.
- Fravalgte scenarier: hård nedlukning uden for en deploy, en ny worker, der ikke er klar (readiness), og et ændret beskedformat.

## 2. Problemformulering

> Hvordan kan graceful shutdown, ack efter endt arbejde og idempotente trin sikre, at ingen jobs går tabt, og at intet trin udføres to gange, når en købaseret worker udskiftes under en deployment, mens den behandler jobs, der tager længere tid end nedlukningsfristen?

**Fejltilfælde, der undersøges:** Workeren får SIGTERM, fordi den udskiftes med `docker compose up`, mens den har flere jobs i gang. Det kan gå på to måder:

1. Jobbet når at blive færdigt inden fristen.
2. Jobbet når det ikke, og workeren bliver dræbt med SIGKILL.

**Uden for scope:**

- Nedbrud, der ikke skyldes en deployment, fx hardwarefejl.
- Hullet mellem den gamle og den nye worker (readiness).
- Ændringer i beskedformatet (poison messages).
- Fejl i RabbitMQ eller databasen.
- Flere workers på samme kø.
- Rigtige sideeffekter. De simuleres med rækker i databasen.
- Kubernetes. Mekanismen er den samme, men den bliver ikke testet.

## 3. Metode

Noter:

- **Teoretisk fundament**, fire begreber:
  - leveringsgarantier (Newman, 2021, kap. 5)
  - ack (RabbitMQ, n.d.-a; RabbitMQ, n.d.-b, tutorialen fra uge 37)
  - graceful shutdown (Docker, n.d.; Kubernetes, n.d.; Wiggins, n.d.)
  - idempotens og checkpoint (Newman, 2021, kap. 6 og 12)
- **System:** API, RabbitMQ, worker og Postgres i Docker Compose, skrevet i C# og .NET med RabbitMQ.Client. EasyNetQ er fravalgt, fordi det selv sender ack, når handleren returnerer (EasyNetQ, n.d.), så man ikke kan styre, hvornår ack sendes, eller give et job tilbage ved nedlukning.
- **Job:** et simpelt job med et antal trin og hardcodede delays, fx 1 sekund pr. trin. Hvert trin skriver en række i databasen, som simulerer en sideeffekt.
- **Deploy:** `docker compose up -d --force-recreate worker`, mens jobs kører.
- **Varianter:** Alle sender ack efter endt arbejde. Auto-ack er udeladt, fordi tutorialen fra uge 37 allerede viser, at det mister jobs, når workeren stopper.

  | Variant | Graceful shutdown | Idempotente trin |
  |---|---|---|
  | 1 | Nej, workeren stopper med det samme | Nej |
  | 2 | Ja | Nej |
  | 3 | Ja | Ja |

- **Hypotese:** Ingen af varianterne mister jobs, men kun variant 3 undgår, at trin udføres to gange. Hypotesen støttes, hvis målingerne viser præcis det, og udfordres, hvis variant 3 gentager trin eller mister jobs.
- **Målinger:** tabte jobs, trin udført to gange, jobs leveret igen, nedlukningstid og samlet tid. Et script sender jobs, udløser deployen, venter, til alt er færdigt, og tæller op.
- **Kubernetes:** testes ikke. Når en pod stoppes, sker det samme: SIGTERM, en frist (30 sekunder som standard) og derefter SIGKILL (Kubernetes, n.d.).

## 4. Analyse og resultater

Skrives, når eksperimentet er kørt.

## 5. Konklusion

Skrives til sidst.

## Mulige perspektiver til diskussionen

- Twelve-Factor anbefaler, at en worker giver jobbet tilbage til køen ved SIGTERM i stedet for at gøre det færdigt (Wiggins, n.d.).
- Crash-only software går helt uden pæn nedlukning og stoler kun på redelivery og idempotens (Candea & Fox, 2003).
- Robustness og rebound (Newman, 2021, kap. 12): graceful shutdown er robustness, redelivery er rebound.

## Referencer (foreløbige)

- Beyer, B., Jones, C., Petoff, J. & Murphy, N. R. (2016). *Site reliability engineering: How Google runs production systems*. O'Reilly.
- Candea, G. & Fox, A. (2003). Crash-only software. *Proceedings of the 9th Workshop on Hot Topics in Operating Systems (HotOS IX)*.
- Docker. (n.d.). *Compose file reference: services* (`stop_grace_period`).
- EasyNetQ. (n.d.). *Error conditions*. GitHub wiki.
- Kubernetes. (n.d.). *Pod lifecycle: termination of pods*.
- Newman, S. (2021). *Building microservices* (2. udg.). O'Reilly.
- RabbitMQ. (n.d.-a). *Consumer acknowledgements and publisher confirms*.
- RabbitMQ. (n.d.-b). *Work queues* (.NET-tutorial).
- Wiggins, A. (n.d.). *The twelve-factor app: IX. Disposability*.
