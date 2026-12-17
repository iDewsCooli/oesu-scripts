<#
=======================================================================
 Install-VaultStandby.ps1   Version 1.0 (2026-12-17)

 Prepares JeffStation as the STANDBY for OESU Vault. Nothing runs on a
 schedule afterward: the scheduled task is created DISABLED, and the primary
 Linux server keeps doing the nightly backup. If the primary fails, follow
 the failover steps printed at the end.

 Run in an elevated PowerShell from this folder:
   .\Install-VaultStandby.ps1 -QnapAddress 192.168.10.20 -QnapExport /oesu-vault

 Requires Docker Desktop (WSL2 backend) running. Safe to run again.
=======================================================================
#>
param(
    [Parameter(Mandatory)] [string]$QnapAddress,
    [Parameter(Mandatory)] [string]$QnapExport,
    [string]$VaultRoot = 'C:\oesu-vault'
)
$ErrorActionPreference = 'Stop'
$Here = $PSScriptRoot

function Say([string]$m) { Write-Host $m }

Say '--- Docker Desktop'
docker version --format '{{.Server.Version}}' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Docker Desktop is not running.' }

Say "--- Folders under $VaultRoot"
foreach ($d in 'secrets','kopia','kopia-cache','gyb') {
    New-Item -ItemType Directory -Force -Path (Join-Path $VaultRoot $d) | Out-Null
}
# secrets: only Administrators and SYSTEM
$sec = Join-Path $VaultRoot 'secrets'
icacls $sec /inheritance:r /grant:r 'Administrators:(OI)(CI)F' 'SYSTEM:(OI)(CI)F' | Out-Null

Say '--- .env for the compose override'
$root = $VaultRoot -replace '\\','/'
@"
VAULT_ROOT=$root
QNAP_ADDR=$QnapAddress
QNAP_EXPORT=$QnapExport
"@ | Set-Content -Encoding ascii (Join-Path $Here '.env')

if (-not (Test-Path (Join-Path $Here 'config.yaml'))) {
    Copy-Item (Join-Path $Here 'config.example.yaml') (Join-Path $Here 'config.yaml')
    Say 'NOTE: config.yaml created from the example. Replace it with the primary''s config.yaml.'
}

Say '--- Build the image'
$compose = @('compose','-f','docker-compose.yml','-f','docker-compose.jeffstation.yml')
Push-Location $Here
try {
    docker @compose build
    if ($LASTEXITCODE -ne 0) { throw 'image build failed' }
} finally { Pop-Location }

Say '--- Scheduled task (created DISABLED)'
$action = New-ScheduledTaskAction -Execute 'docker.exe' -WorkingDirectory $Here `
    -Argument 'compose -f docker-compose.yml -f docker-compose.jeffstation.yml run --rm vault run'
$trigger = New-ScheduledTaskTrigger -Daily -At '7:30PM'
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Days 7) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'OESU Vault (standby)' -Action $action -Trigger $trigger -Settings $settings `
    -Description 'Enable only when the primary oesu-ops server is down.' -Force | Out-Null
Disable-ScheduledTask -TaskName 'OESU Vault (standby)' | Out-Null

Say ''
Say 'Standby ready. Still to copy by hand (from IT Glue or the primary):'
Say "  $sec\vault-sa.json, $sec\kopia-password, $VaultRoot\gyb\oauth2service.json,"
Say "  $VaultRoot\kopia\repository.config (or run kopia repository connect), and config.yaml."
Say ''
Say 'FAILOVER when the primary is down:'
Say '  1. On the primary (if reachable): sudo systemctl disable --now oesu-vault.timer'
Say '  2. Here: docker compose -f docker-compose.yml -f docker-compose.jeffstation.yml run --rm vault status'
Say '  3. If state is missing: ... run --rm vault recover-state'
Say "  4. Enable-ScheduledTask -TaskName 'OESU Vault (standby)'"
Say 'The run lock on the QNAP share stops both machines running at once.'
