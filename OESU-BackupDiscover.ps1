<#
=======================================================================
 OESU-BackupDiscover.ps1
 Version 1.0  (2026-11-30)

 READ ONLY discovery for the OESU Vault backup project. Run it through
 the OESU - Run Script launcher (Datto RMM) on every Windows server, or
 by hand in an elevated PowerShell. It answers the questions the design
 needs before anything is bought:

   1. What does this server do (DC, DNS, DHCP, file, Hyper-V, SQL)?
   2. How much data is on it (volumes, shares, Hyper-V virtual disks)?
   3. Is anything already backing it up, and when did it last succeed?
   4. How many Veeam "workloads" does it count as (Community Edition
      is free up to 10)?

 IT CANNOT CHANGE ANYTHING. No Set-, New-, Remove-, Copy-, Move-,
 Rename-, Start-, Stop-, Out-File, or redirection to disk. wbadmin and
 vssadmin are only called with their read verbs (get / list). If you
 find a write verb in here, someone has edited it.

 It never reads file CONTENT. Share sizing only adds up file lengths,
 so it is safe on OESU2019 (HR Privileged, Personnel Files).

 PARAMETERS (Params JSON on the launcher, or environment variables)
   SizeShares   true to total the size of each non-admin share   default false
                (walks every file; can take many minutes on a big share)
   MaxShareMin  give up sizing one share after N minutes          default 10

 OUTPUT
   Human readable sections, plus machine readable lines that start with
   HOST|, ROLE|, VOL|, SHARE|, VM|, BACKUP|, WSB|, VSS|, SQL|, SUM|.
   Paste the job log back to Claude (or let the status job collect it)
   and the lines become the sizing sheet.
=======================================================================
#>

$ErrorActionPreference = 'Continue'
$Computer   = $env:COMPUTERNAME
$SizeShares = ($env:SizeShares -eq 'true')
$MaxShareMin = if ($env:MaxShareMin) { [int]$env:MaxShareMin } else { 10 }

function Say {
    param([Parameter(ValueFromPipeline = $true, Position = 0)][string]$m)
    process { Write-Host $m }
}
function GB([double]$bytes) { [math]::Round($bytes / 1GB, 1) }
function Clean([object]$v) { if ($null -eq $v) { '' } else { ("$v" -replace '\|', '/').Trim() } }

Say "=== OESU-BackupDiscover 1.0 on $Computer at $(Get-Date -Format s) ==="

# ------------------------------------------------------------------ host
$os  = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$cs  = Get-CimInstance Win32_ComputerSystem  -ErrorAction SilentlyContinue
$isVirtual = $false
if ($cs -and ($cs.Model -match 'Virtual|VMware|KVM|HVM' -or $cs.Manufacturer -match 'Microsoft Corporation|VMware|QEMU|Xen')) { $isVirtual = $true }
$lastBoot = if ($os) { $os.LastBootUpTime } else { $null }
Say ("HOST|{0}|{1}|build {2}|domain {3}|{4}|virtual={5}|lastboot {6}" -f $Computer, (Clean $os.Caption), (Clean $os.BuildNumber), (Clean $cs.Domain), (Clean $cs.Model), $isVirtual, (Clean $lastBoot))

# ------------------------------------------------------------------ roles
$roleNames = @{}
if (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) {
    $wanted = 'AD-Domain-Services','DNS','DHCP','FS-FileServer','Hyper-V','Print-Server','Windows-Server-Backup','RDS-RD-Server','ADCS-Cert-Authority','WDS'
    Get-WindowsFeature -Name $wanted -ErrorAction SilentlyContinue | Where-Object Installed | ForEach-Object {
        $roleNames[$_.Name] = $true
        Say "ROLE|$Computer|$($_.Name)"
    }
}
$isDC = ($cs -and $cs.DomainRole -ge 4)
if ($isDC) { Say "ROLE|$Computer|DomainController (DomainRole $($cs.DomainRole))" }

# ------------------------------------------------------------------ volumes
Say ""
Say "--- Volumes ---"
$usedTotal = 0
Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue | ForEach-Object {
    $used = $_.Size - $_.FreeSpace
    $usedTotal += $used
    Say ("VOL|{0}|{1}|size {2} GB|used {3} GB|free {4} GB|{5}" -f $Computer, $_.DeviceID, (GB $_.Size), (GB $used), (GB $_.FreeSpace), (Clean $_.VolumeName))
}

# ------------------------------------------------------------------ shares
Say ""
Say "--- SMB shares (admin shares hidden) ---"
$shares = @()
try { $shares = Get-SmbShare -ErrorAction Stop | Where-Object { -not $_.Special -and $_.Name -notmatch '\$$' -and $_.Path } } catch { Say "INFO|$Computer|Get-SmbShare failed: $($_.Exception.Message)" }
foreach ($s in $shares) {
    $sizeText = 'not sized'
    if ($SizeShares -and (Test-Path -LiteralPath $s.Path)) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $total = [double]0; $count = 0; $timedOut = $false
        try {
            foreach ($f in [IO.Directory]::EnumerateFiles($s.Path, '*', [IO.SearchOption]::AllDirectories)) {
                try { $total += ([IO.FileInfo]::new($f)).Length; $count++ } catch { }
                if (($count % 5000) -eq 0 -and $sw.Elapsed.TotalMinutes -gt $MaxShareMin) { $timedOut = $true; break }
            }
        } catch { $sizeText = "partial, enumeration error: $($_.Exception.Message)" }
        if ($sizeText -eq 'not sized') {
            $sizeText = "{0} GB in {1} files{2}" -f (GB $total), $count, $(if ($timedOut) { " (stopped after $MaxShareMin min, at least this much)" } else { '' })
        }
    }
    Say ("SHARE|{0}|{1}|{2}|{3}" -f $Computer, $s.Name, $s.Path, $sizeText)
}
if (-not $shares) { Say "INFO|$Computer|no non-admin shares" }

# ------------------------------------------------------------------ Hyper-V
$vmCount = 0
if (Get-Command Get-VM -ErrorAction SilentlyContinue) {
    Say ""
    Say "--- Hyper-V guests ---"
    try {
        foreach ($vm in (Get-VM -ErrorAction Stop)) {
            $vmCount++
            $disks = Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue
            $onDisk = [double]0; $maxSize = [double]0
            foreach ($d in $disks) {
                if ($d.Path -and (Test-Path -LiteralPath $d.Path)) {
                    $onDisk += (Get-Item -LiteralPath $d.Path).Length
                    $vhd = Get-VHD -Path $d.Path -ErrorAction SilentlyContinue
                    if ($vhd) { $maxSize += $vhd.Size }
                }
            }
            $cps = @(Get-VMSnapshot -VM $vm -ErrorAction SilentlyContinue).Count
            Say ("VM|{0}|{1}|{2}|gen {3}|disks {4}|on disk {5} GB|provisioned {6} GB|checkpoints {7}|mem {8} GB" -f $Computer, $vm.Name, $vm.State, $vm.Generation, @($disks).Count, (GB $onDisk), (GB $maxSize), $cps, (GB $vm.MemoryStartup))
        }
    } catch { Say "INFO|$Computer|Get-VM failed: $($_.Exception.Message)" }
    if ($vmCount -eq 0) { Say "INFO|$Computer|Hyper-V present, no guests" }
}

# ------------------------------------------------------------------ backup products
Say ""
Say "--- Existing backup software ---"
$backupPattern = 'Veeam|Unitrends|Datto|Acronis|StorageCraft|ShadowProtect|Backup Exec|Arcserve|Carbonite|Cove|N-able Backup|Druva|Commvault|Rubrik|Cohesity|Altaro|Nakivo|Synology Active Backup|Macrium|UrBackup|Duplicati|restic|Kopia'
$found = $false
Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $backupPattern -or $_.Name -match $backupPattern } | ForEach-Object {
    $found = $true
    Say ("BACKUP|{0}|service|{1}|{2}|{3}" -f $Computer, $_.Name, (Clean $_.DisplayName), $_.Status)
}
$uninstallKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $backupPattern } |
    Sort-Object DisplayName -Unique | ForEach-Object {
        $found = $true
        Say ("BACKUP|{0}|installed|{1}|{2}|{3}" -f $Computer, (Clean $_.DisplayName), (Clean $_.DisplayVersion), (Clean $_.InstallDate))
    }
if (-not $found) { Say "BACKUP|$Computer|none|no third party backup software found" }

# Windows Server Backup history (read verb only)
if (Get-Command wbadmin.exe -ErrorAction SilentlyContinue) {
    $wb = & wbadmin.exe get versions 2>&1 | Out-String
    $times = [regex]::Matches($wb, 'Backup time:\s*(.+)') | ForEach-Object { $_.Groups[1].Value.Trim() }
    if ($times) { Say ("WSB|{0}|{1} versions|latest {2}" -f $Computer, @($times).Count, ($times | Select-Object -Last 1)) }
    else { Say "WSB|$Computer|no Windows Server Backup versions" }
}

# Volume shadow copies (local only, not a backup, but worth knowing)
$vss = @(Get-CimInstance Win32_ShadowCopy -ErrorAction SilentlyContinue)
if ($vss.Count) {
    $newest = ($vss | Sort-Object InstallDate | Select-Object -Last 1).InstallDate
    Say ("VSS|{0}|{1} shadow copies|newest {2}" -f $Computer, $vss.Count, $newest)
} else { Say "VSS|$Computer|no shadow copies" }

# ------------------------------------------------------------------ SQL and other app data
Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^MSSQL' -and $_.Name -notmatch 'FDLauncher|Launchpad' } | ForEach-Object {
    Say ("SQL|{0}|{1}|{2}" -f $Computer, $_.Name, $_.Status)
}

# ------------------------------------------------------------------ summary
# Veeam counts each protected VM, and each physical server protected with
# the agent, as one workload. A Hyper-V host's own OS is not usually backed
# up when its guests are; a non-virtual server without Hyper-V guests is.
$workloads = if ($vmCount -gt 0) { $vmCount } else { 1 }
$roles = ($roleNames.Keys | Sort-Object) -join ','
if ($isDC) { $roles = ($roles + ',DC').Trim(',') }
Say ""
Say ("SUM|{0}|roles {1}|used on volumes {2} GB|hyper-v guests {3}|veeam workloads {4}|existing backup {5}" -f $Computer, $(if ($roles) { $roles } else { 'none detected' }), (GB $usedTotal), $vmCount, $workloads, $(if ($found) { 'yes' } else { 'NO' }))
Say "DONE|OESU-BackupDiscover|1.0|ok|$Computer"
exit 0
