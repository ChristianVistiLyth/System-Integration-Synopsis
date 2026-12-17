<#
.SYNOPSIS
Eksperimentet fra synopsen: workeren udskiftes, mens den er midt i jobs, og mens der stadig ankommer nye jobs.

.DESCRIPTION
Scriptet kører de samme jobs uden og med idempotente trin. Workeren bruger altid manual ack og
graceful shutdown. For hver variant gør scriptet følgende:
1. Starter det hele forfra med en tom database og en tom queue.
2. Opretter jobs med det antal trin, der står i -Steps.
3. Udskifter workeren efter -DeployAfter sekunder med `docker compose up -d --force-recreate worker`.
   Samtidig sender det -NewJobs nye jobs med -NewJobSteps trin, ét i sekundet.
4. Venter, til alle jobs er færdige, og tæller op i databasen.

Undervejs viser det, hvad den gamle og den nye worker logger. Til sidst skriver det en
sammenligningstabel i Markdown. Kun tabellen går til output, så den kan gemmes i en fil.

.EXAMPLE
./scripts/eksperiment.ps1

.EXAMPLE
./scripts/eksperiment.ps1 -Variants med -NewJobs 20 > resultat.md
#>
param(
    [ValidateSet('uden', 'med')][string[]]$Variants = @('uden', 'med'), # uden eller med idempotente trin
    [ValidateRange(1, 100)][int[]]$Steps = @(6, 8, 12, 14),
    [double]$DeployAfter = 4.5,
    [ValidateRange(0, 100)][int]$NewJobs = 10,
    [ValidateRange(1, 100)][int]$NewJobSteps = 2
)

$ErrorActionPreference = 'Continue' # docker skriver statusbeskeder til stderr
$encodingBefore = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8 # så æ, ø og å fra docker og psql vises rigtigt
$da = [cultureinfo]'da-DK'
$api = 'http://localhost:5080'

function Invoke-Sql([string]$Sql) {
    $result = docker compose exec -T postgres psql -U jobs -d jobs -tAc $Sql
    if ($LASTEXITCODE -ne 0) { throw "SQL fejlede: $Sql" }
    $result
}

function Wait-Until([scriptblock]$Condition, [int]$Seconds, [string]$What) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Condition)) {
        if ((Get-Date) -gt $deadline) { throw "Gav op efter $Seconds s: $What" }
        Start-Sleep -Milliseconds 500
    }
}

function Format-Seconds([double]$Seconds) { '{0} s' -f $Seconds.ToString('N1', $da) }

function Get-VariantName([string]$Variant) {
    if ($Variant -eq 'med') { 'Med idempotente trin' } else { 'Uden idempotente trin' }
}

function New-Job([int]$JobSteps) {
    Invoke-RestMethod -Method Post "$api/jobs" -ContentType 'application/json' -Body "{`"steps`":$JobSteps}" -TimeoutSec 5 | Out-Null
}

function Invoke-Variant([string]$Variant) {
    Write-Host "`n=== $(Get-VariantName $Variant)" -ForegroundColor Cyan

    # 1. Start forfra
    $env:IDEMPOTENT = if ($Variant -eq 'med') { 'true' } else { 'false' }
    docker compose down -v 2>&1 | Out-Null
    docker compose up -d --build --wait 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'docker compose up fejlede' }
    Wait-Until { (docker compose logs worker 2>&1) -match 'er klar' } 60 'workeren blev klar'
    Wait-Until { try { Invoke-RestMethod "$api/health" -TimeoutSec 2 | Out-Null; $true } catch { $false } } 30 'API''et svarede'

    # 2. Opret jobs, og gem den gamle workers log, før containeren bliver fjernet
    foreach ($s in $Steps) { New-Job $s }
    $firstJobs = $Steps.Count # de første jobs har id 1 til $firstJobs, de nye jobs har højere id
    $oldWorker = (docker compose ps -q worker).Substring(0, 12) # containerens hostname = workerens navn
    $oldLog = Join-Path $env:TEMP "synopsis-$Variant.log"
    $logger = Start-Process docker -ArgumentList 'logs', '-f', $oldWorker -NoNewWindow -PassThru `
        -RedirectStandardOutput $oldLog -RedirectStandardError "$oldLog.err"
    Write-Host "Jobs med $($Steps -join ', ') trin er oprettet. Udskifter workeren om $(Format-Seconds $DeployAfter) og sender samtidig $NewJobs nye jobs med $NewJobSteps trin, ét i sekundet."

    # 3. Udskift workeren, og send nye jobs, mens det sker. Compose kører i baggrunden, så
    #    scriptet kan sende jobs, mens den gamle worker lukker ned, og mens den nye starter.
    Start-Sleep -Seconds $DeployAfter
    $deploy = Start-Process docker -ArgumentList 'compose', 'up', '-d', '--force-recreate', 'worker' -NoNewWindow -PassThru `
        -RedirectStandardOutput "$oldLog.deploy" -RedirectStandardError "$oldLog.deploy.err"
    $null = $deploy.Handle # ellers kan Windows PowerShell ikke læse ExitCode bagefter
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $accepted = 0
    for ($i = 0; $i -lt $NewJobs; $i++) {
        $wait = $i * 1000 - $clock.ElapsedMilliseconds # ét nyt job hvert sekund fra udskiftningens start
        if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
        try { New-Job $NewJobSteps; $accepted++ }
        catch { Write-Host "API'et afviste et nyt job: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    $deploy.WaitForExit()
    if ($deploy.ExitCode -ne 0) { throw 'docker compose up --force-recreate worker fejlede' }
    $replaceTime = ($deploy.ExitTime - $deploy.StartTime).TotalSeconds

    # 4. Vent højst 2 minutter, til alle jobs er færdige, og tæl op. Et job, der ikke er færdigt til den tid, er tabt.
    $deadline = (Get-Date).AddMinutes(2)
    while ((Invoke-Sql 'SELECT count(*) FROM jobs WHERE completed_at IS NULL') -ne '0' -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }
    $logger.WaitForExit(10000) | Out-Null

    $log = Get-Content $oldLog -Encoding UTF8
    $sigterm = [array]::FindIndex([string[]]$log, [Predicate[string]] { param($line) $line -match 'SIGTERM' })
    Write-Host '--- Den gamle worker efter SIGTERM:'
    if ($sigterm -ge 0) { $log[$sigterm..($log.Count - 1)] | Where-Object { $_ -match 'JobWorker' } | ForEach-Object { Write-Host $_.Trim() } }
    Write-Host '--- Den nye worker:'
    docker compose logs worker --no-log-prefix 2>&1 | Select-String 'er klar|startet|fortsætter|færdigt' | ForEach-Object { Write-Host $_.Line.Trim() }

    $shutdown = if (($log -join "`n") -match 'Nedlukning \S+ efter ([\d.,]+) s') { Format-Seconds ([double]::Parse($Matches[1].Replace(',', '.'), [cultureinfo]::InvariantCulture)) }
                else { 'ukendt' }

    # Ventetid: fra API'et tog imod et nyt job, til en worker fik det første gang.
    # Ekstra tid: fra API'et tog imod et afbrudt job, til det var færdigt, minus den tid, arbejdet tager.
    # Et job er afbrudt, hvis en worker fik det uden at gøre det færdigt.
    $c = (Invoke-Sql "SELECT
        (SELECT count(*) FROM jobs WHERE completed_at IS NULL),
        (SELECT count(*) FROM jobs),
        (SELECT count(*) FROM deliveries WHERE outcome = 'completed' AND worker = '$oldWorker'),
        (SELECT count(*) FROM deliveries WHERE job_id > $firstJobs AND worker = '$oldWorker'),
        (SELECT count(*) FROM deliveries WHERE outcome = 'handed_back'),
        (SELECT count(*) FROM deliveries WHERE outcome IS NULL),
        (SELECT count(*) FROM deliveries WHERE redelivered),
        (SELECT count(*) FROM step_executions),
        (SELECT sum(steps) FROM jobs),
        (SELECT count(*) - count(DISTINCT (job_id, step)) FROM step_executions),
        (SELECT coalesce(round(extract(epoch FROM max(d.first - j.created_at))::numeric, 1)::text, '')
           FROM jobs j JOIN (SELECT job_id, min(received_at) AS first FROM deliveries GROUP BY job_id) d ON d.job_id = j.id
          WHERE j.id > $firstJobs),
        (SELECT coalesce(string_agg(round((extract(epoch FROM j.completed_at - j.created_at) - j.steps * $stepMs / 1000.0)::numeric, 1)::text, ';' ORDER BY j.id), '')
           FROM jobs j
          WHERE j.completed_at IS NOT NULL
            AND j.id IN (SELECT job_id FROM deliveries WHERE outcome IS DISTINCT FROM 'completed'))").Split('|')
    $perJob = Invoke-Sql "SELECT string_agg((SELECT count(*) - count(DISTINCT step) FROM step_executions s WHERE s.job_id = j.id)::text, ' + ' ORDER BY j.id) FROM jobs j WHERE j.id <= $firstJobs"
    $longestWait = if ($c[10]) { Format-Seconds ([double]::Parse($c[10], [cultureinfo]::InvariantCulture)) } else { '-' }
    $extraTime = if ($c[11]) { ($c[11].Split(';') | ForEach-Object { Format-Seconds ([double]::Parse($_, [cultureinfo]::InvariantCulture)) }) -join ' og ' } else { '-' }

    [pscustomobject]@{
        'Tabte jobs'                           = "$($c[0]) af $($c[1])"
        'Nye jobs, som API''et tog imod'       = "$accepted af $NewJobs"
        'Nye jobs startet af den gamle worker' = $c[3]
        'Jobs færdige før udskiftningen'       = "$($c[2]) af $firstJobs"
        'Sendt tilbage til queuen (nack)'      = $c[4]
        'Afbrudt uden ack'                     = $c[5]
        'Leveret igen'                         = $c[6]
        'Trin udført'                          = "$($c[7]) af $($c[8])"
        'Dobbelte trin'                        = $c[9]
        'Dobbelte trin i de første jobs'       = $perJob
        'Ekstra tid for de afbrudte jobs'      = $extraTime
        'Nedlukning af den gamle worker'       = $shutdown
        'Udskiftningen tog'                    = Format-Seconds $replaceTime
        'Længste ventetid for nye jobs'        = $longestWait
    }
}

Push-Location (Split-Path $PSScriptRoot) # repoets rod, hvor docker-compose.yml ligger
$idempotentBefore = $env:IDEMPOTENT
# Varigheden af ét trin, som den står i docker-compose.yml. Den bruges til at regne den ekstra tid ud.
$stepMs = [int](Select-String -Path docker-compose.yml -Pattern 'Worker__StepMs: "(\d+)"').Matches[0].Groups[1].Value
try {
    $results = foreach ($v in $Variants) { Invoke-Variant $v }

    Write-Host "`n=== Resultat: jobs med $($Steps -join ', ') trin, workeren udskiftet efter $(Format-Seconds $DeployAfter), $NewJobs nye jobs med $NewJobSteps trin under udskiftningen`n" -ForegroundColor Cyan
    '| | ' + (($Variants | ForEach-Object { Get-VariantName $_ }) -join ' | ') + ' |'
    '|---' * ($Variants.Count + 1) + '|'
    foreach ($row in $results[0].PSObject.Properties.Name) {
        "| $row | " + (($results | ForEach-Object { $_.$row }) -join ' | ') + ' |'
    }
}
finally {
    docker compose down -v 2>&1 | Out-Null
    $env:IDEMPOTENT = $idempotentBefore
    [Console]::OutputEncoding = $encodingBefore
    Pop-Location
}
