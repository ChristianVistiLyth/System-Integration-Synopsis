<#
.SYNOPSIS
Demo til en præsentation: workeren udskiftes, mens den er midt i jobs, og mens der stadig ankommer nye jobs.

.DESCRIPTION
Scriptet viser det samme forløb som eksperimentet, men for én variant ad gangen, så man kan
følge med i workerens log og i RabbitMQ's management-UI imens. Det gør følgende:
1. Starter det hele forfra med en tom database og en tom queue.
2. Venter, til du trykker Enter, så du kan nå at åbne loggen og UI'et.
3. Opretter fire jobs med 6, 8, 12 og 14 trin.
4. Udskifter workeren efter 4,5 sekunder med `docker compose up -d --force-recreate worker`.
   Samtidig sender det 10 nye jobs med 2 trin, ét i sekundet.
5. Viser, hvad Docker gjorde under deploymentet, og hvad databasen siger om de fire første jobs.

Containerne kører videre bagefter, så du kan vise UI'et og databasen. Stop dem med `docker compose down -v`.

.EXAMPLE
./scripts/demo.ps1

.EXAMPLE
./scripts/demo.ps1 -Idempotent
#>
param(
    [switch]$Idempotent # med idempotente trin, ellers uden
)

$ErrorActionPreference = 'Continue' # docker skriver statusbeskeder til stderr
$encodingBefore = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8 # så æ, ø og å fra docker og psql vises rigtigt
$idempotentBefore = $env:IDEMPOTENT
$api = 'http://localhost:5080'
$steps = 6, 8, 12, 14
$deployAfter = 4.5
$newJobs = 10
$newJobSteps = 2

function Invoke-Sql([string]$Sql) {
    $result = docker compose exec -T postgres psql -U jobs -d jobs -tAc $Sql
    if ($LASTEXITCODE -ne 0) { throw "SQL fejlede: $Sql" }
    $result
}

# Viser en forespørgsel som tabel, så den ser ud, som når man selv kører psql
function Show-Sql([string]$Sql) {
    docker compose exec -T postgres psql -U jobs -d jobs -P footer=off -c $Sql | ForEach-Object { Write-Host "    $_" }
}

function Wait-Until([scriptblock]$Condition, [int]$Seconds, [string]$What) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Condition)) {
        if ((Get-Date) -gt $deadline) { throw "Gav op efter $Seconds s: $What" }
        Start-Sleep -Milliseconds 500
    }
}

function New-Job([int]$JobSteps) {
    Invoke-RestMethod -Method Post "$api/jobs" -ContentType 'application/json' -Body "{`"steps`":$JobSteps}" -TimeoutSec 5
}

Push-Location (Split-Path $PSScriptRoot -Parent) # docker compose skal køre fra repoets rod
try {
    $variant = if ($Idempotent) { 'med idempotente trin' } else { 'uden idempotente trin' }
    Write-Host "`n=== Demo $variant" -ForegroundColor Cyan

    # 1. Start forfra
    $env:IDEMPOTENT = if ($Idempotent) { 'true' } else { 'false' }
    Write-Host 'Starter API, worker, RabbitMQ og Postgres med en tom database og en tom queue ...'
    docker compose down -v 2>&1 | Out-Null
    docker compose up -d --build --wait 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'docker compose up fejlede' }
    Wait-Until { (docker compose logs worker 2>&1) -match 'er klar' } 60 'workeren blev klar'
    Wait-Until { try { Invoke-RestMethod "$api/health" -TimeoutSec 2 | Out-Null; $true } catch { $false } } 30 'API''et svarede'

    # 2. Giv tid til at åbne loggen og UI'et
    Write-Host 'Systemet kører. Åbn nu:'
    Write-Host '  - workerens log i en anden terminal i repoets rod: docker compose logs -f worker'
    Write-Host '  - RabbitMQ''s management-UI: http://localhost:15672 (jobs/jobs), Queues > jobs'
    Write-Host 'Tryk Enter for at starte.' -ForegroundColor Yellow
    [void][Console]::In.ReadLine()

    # 3. De fire første jobs
    $clock = [Diagnostics.Stopwatch]::StartNew()
    function Write-Step([string]$Text) { Write-Host ('[{0,5:N1} s] {1}' -f $clock.Elapsed.TotalSeconds, $Text) }
    foreach ($s in $steps) { $job = New-Job $s; Write-Step "Job $($job.id) oprettet: $s trin" }

    # 4. Udskift workeren, og send nye jobs, mens det sker. Compose kører i baggrunden, så
    #    scriptet kan sende jobs, mens den gamle worker lukker ned, og mens den nye starter.
    $wait = [int]($deployAfter * 1000 - $clock.ElapsedMilliseconds)
    if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
    Write-Step 'Deployment: docker compose up -d --force-recreate worker'
    $deployLog = Join-Path $env:TEMP 'synopsis-demo-deploy.log'
    $deploy = Start-Process docker -ArgumentList 'compose', 'up', '-d', '--force-recreate', 'worker' -NoNewWindow -PassThru `
        -RedirectStandardOutput "$deployLog.out" -RedirectStandardError $deployLog
    $null = $deploy.Handle # ellers kan Windows PowerShell ikke læse ExitCode bagefter
    $deployStart = $clock.ElapsedMilliseconds
    for ($i = 0; $i -lt $newJobs; $i++) {
        $wait = [int]($deployStart + $i * 1000 - $clock.ElapsedMilliseconds) # ét nyt job hvert sekund
        if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
        try { $job = New-Job $newJobSteps; Write-Step "Nyt job $($job.id) oprettet: $newJobSteps trin" }
        catch { Write-Step "API'et afviste et nyt job: $($_.Exception.Message)" }
    }
    $deploy.WaitForExit()
    if ($deploy.ExitCode -ne 0) { throw 'docker compose up --force-recreate worker fejlede' }
    $deploySeconds = ($deploy.ExitTime - $deploy.StartTime).TotalSeconds
    Write-Step ('Deploymentet tog {0:N1} s. Docker gjorde følgende:' -f $deploySeconds)
    Get-Content $deployLog -Encoding UTF8 | Where-Object { $_.Trim() } | ForEach-Object { Write-Host "    $($_.Trim())" }

    # 5. Vent, til alle jobs er færdige, og vis, hvad databasen siger
    Write-Step 'Venter på, at alle jobs bliver færdige ...'
    Wait-Until { (Invoke-Sql 'SELECT count(*) FROM jobs WHERE completed_at IS NULL') -eq '0' } 120 'alle jobs blev færdige'
    Write-Step 'Alle jobs er færdige.'

    Write-Host "`nTrin i Postgres for de fire første jobs:"
    Show-Sql 'SELECT j.id AS job, j.steps AS trin, count(s.id) AS udførte_trin, count(s.id) - count(DISTINCT s.step) AS dobbelte_trin
              FROM jobs j LEFT JOIN step_executions s ON s.job_id = j.id WHERE j.id <= 4 GROUP BY j.id ORDER BY j.id'
    Write-Host 'Hvilke workers fik de fire første jobs (worker = containerens id):'
    Show-Sql "SELECT job_id AS job, worker, redelivered AS leveret_igen,
                     CASE outcome WHEN 'completed' THEN 'færdigt' WHEN 'handed_back' THEN 'sendt tilbage med nack' ELSE 'afbrudt' END AS resultat
              FROM deliveries WHERE job_id <= 4 ORDER BY job_id, id"
    $lost = Invoke-Sql 'SELECT count(*) FROM jobs WHERE completed_at IS NULL'
    $duplicates = Invoke-Sql 'SELECT count(*) - count(DISTINCT (job_id, step)) FROM step_executions'
    Write-Host "Tabte jobs: $lost. Dobbelte trin i alt: $duplicates." -ForegroundColor Cyan
    Write-Host 'Containerne kører stadig, så du kan vise UI''et og databasen. Stop dem med: docker compose down -v'
}
finally {
    $env:IDEMPOTENT = $idempotentBefore
    [Console]::OutputEncoding = $encodingBefore
    Pop-Location
}
