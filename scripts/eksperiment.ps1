<#
.SYNOPSIS
Eksperimentet fra synopsen: de samme jobs køres mod hver variant, og workeren udskiftes, mens de kører.

.DESCRIPTION
For hver variant gør scriptet følgende:
1. Starter det hele forfra med en tom database og en tom kø.
2. Opretter jobs med det antal trin, der står i -Steps.
3. Udskifter workeren efter -DeployAfter sekunder med `docker compose up -d --force-recreate worker`.
4. Venter, til alle jobs er færdige, og tæller op i databasen.

Undervejs viser det, hvad den gamle og den nye worker logger. Til sidst skriver det en
sammenligningstabel i Markdown. Kun tabellen går til output, så den kan gemmes i en fil.

.EXAMPLE
./scripts/eksperiment.ps1

.EXAMPLE
./scripts/eksperiment.ps1 -Variants 2, 3 > resultat.md
#>
param(
    [ValidateRange(1, 3)][int[]]$Variants = @(1, 2, 3),
    [ValidateRange(1, 100)][int[]]$Steps = @(6, 8, 12, 14),
    [double]$DeployAfter = 4.5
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

function Invoke-Variant([int]$Variant) {
    Write-Host "`n=== Variant $Variant" -ForegroundColor Cyan

    # 1. Start forfra
    $env:VARIANT = "$Variant"
    docker compose down -v 2>&1 | Out-Null
    docker compose up -d --build --wait 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'docker compose up fejlede' }
    Wait-Until { (docker compose logs worker 2>&1) -match 'er klar' } 60 'workeren blev klar'
    Wait-Until { try { Invoke-RestMethod "$api/health" -TimeoutSec 2 | Out-Null; $true } catch { $false } } 30 'API''et svarede'

    # 2. Opret jobs, og gem den gamle workers log, før containeren bliver fjernet
    foreach ($s in $Steps) {
        Invoke-RestMethod -Method Post "$api/jobs" -ContentType 'application/json' -Body "{`"steps`":$s}" | Out-Null
    }
    $oldWorker = (docker compose ps -q worker).Substring(0, 12) # containerens hostname = workerens navn
    $oldLog = Join-Path $env:TEMP "synopsis-variant-$Variant.log"
    $logger = Start-Process docker -ArgumentList 'logs', '-f', $oldWorker -NoNewWindow -PassThru `
        -RedirectStandardOutput $oldLog -RedirectStandardError "$oldLog.err"
    Write-Host "Jobs med $($Steps -join ', ') trin er oprettet. Udskifter workeren om $(Format-Seconds $DeployAfter)."

    # 3. Udskift workeren
    Start-Sleep -Seconds $DeployAfter
    $clock = [Diagnostics.Stopwatch]::StartNew()
    docker compose up -d --force-recreate worker 2>&1 | Out-Null
    $replaceTime = $clock.Elapsed.TotalSeconds

    # 4. Vent, til alle jobs er færdige, og tæl op
    Wait-Until { (Invoke-Sql 'SELECT count(*) FROM jobs WHERE completed_at IS NULL') -eq '0' } 120 'alle jobs blev færdige'
    $logger.WaitForExit(10000) | Out-Null

    $log = Get-Content $oldLog -Encoding UTF8
    $sigterm = [array]::FindIndex([string[]]$log, [Predicate[string]] { param($line) $line -match 'SIGTERM' })
    Write-Host '--- Den gamle worker efter SIGTERM:'
    if ($sigterm -ge 0) { $log[$sigterm..($log.Count - 1)] | Where-Object { $_ -match 'JobWorker' } | ForEach-Object { Write-Host $_.Trim() } }
    Write-Host '--- Den nye worker:'
    docker compose logs worker --no-log-prefix 2>&1 | Select-String 'er klar|startet|fortsætter|færdigt' | ForEach-Object { Write-Host $_.Line.Trim() }

    $shutdown = if ($log -match 'stopper med det samme') { 'med det samme' }
                elseif (($log -join "`n") -match 'Nedlukning \S+ efter ([\d.,]+) s') { Format-Seconds ([double]::Parse($Matches[1].Replace(',', '.'), [cultureinfo]::InvariantCulture)) }
                else { 'ukendt' }

    $c = (Invoke-Sql "SELECT
        (SELECT count(*) FROM jobs WHERE completed_at IS NOT NULL),
        (SELECT count(*) FROM jobs),
        (SELECT count(*) FROM deliveries WHERE outcome = 'completed' AND worker = '$oldWorker'),
        (SELECT count(*) FROM deliveries WHERE outcome = 'handed_back'),
        (SELECT count(*) FROM deliveries WHERE outcome IS NULL),
        (SELECT count(*) FROM deliveries WHERE redelivered),
        (SELECT count(*) FROM step_executions),
        (SELECT sum(steps) FROM jobs),
        (SELECT count(*) - count(DISTINCT (job_id, step)) FROM step_executions)").Split('|')
    $perJob = Invoke-Sql "SELECT string_agg((SELECT count(*) - count(DISTINCT step) FROM step_executions s WHERE s.job_id = j.id)::text, ' + ' ORDER BY j.id) FROM jobs j"

    [pscustomobject]@{
        'Jobs færdige'                   = "$($c[0]) af $($c[1])"
        'Færdige af den gamle worker'    = $c[2]
        'Givet tilbage til køen (nack)'  = $c[3]
        'Afbrudt uden ack'               = $c[4]
        'Leveret igen'                   = $c[5]
        "Trin udført (af $($c[7]))"      = $c[6]
        'Dobbelte trin'                  = $c[8]
        'Dobbelte trin pr. job'          = $perJob
        'Nedlukning af den gamle worker' = $shutdown
        'Udskiftningen tog'              = Format-Seconds $replaceTime
    }
}

Push-Location (Split-Path $PSScriptRoot) # repoets rod, hvor docker-compose.yml ligger
$variantBefore = $env:VARIANT
try {
    $results = foreach ($v in $Variants) { Invoke-Variant $v }

    Write-Host "`n=== Resultat: jobs med $($Steps -join ', ') trin, workeren udskiftet efter $(Format-Seconds $DeployAfter)`n" -ForegroundColor Cyan
    '| | ' + (($Variants | ForEach-Object { "Variant $_" }) -join ' | ') + ' |'
    '|---' * ($Variants.Count + 1) + '|'
    foreach ($row in $results[0].PSObject.Properties.Name) {
        "| $row | " + (($results | ForEach-Object { $_.$row }) -join ' | ') + ' |'
    }
}
finally {
    docker compose down -v 2>&1 | Out-Null
    $env:VARIANT = $variantBefore
    [Console]::OutputEncoding = $encodingBefore
    Pop-Location
}
