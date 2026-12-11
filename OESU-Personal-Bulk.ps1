<#
=======================================================================
 OESU-Personal-Bulk.ps1
 Version 1.2  (2026-12-11)  1.1: alias and address shape matching,
                              EmailHints, empty folders skipped
                              1.2: Freeze and Unfreeze for the cutover;
                              --update so a file edited in Drive after
                              the copy is never overwritten

 Copies every personal home folder on OESU2019 (C:\Data\users\<Person>)
 into Google Drive in one unattended run, so a complete duplicate exists
 before the Monday failover.

   Current staff  -> their OWN My Drive, folder "<Letter> Drive" (or the
                     server folder name when no letter is known). Uploaded
                     AS THAT PERSON through the GAM service account's
                     domain wide delegation (rclone --drive-impersonate),
                     so the person owns every file. No IT account owns
                     anything, which is the point of the standing rule.
   Former staff   -> Archive - Former Staff Shared Drive, one folder each,
                     the same place the September runs used for former
                     staff folders.

 COPY ONLY. Nothing on the server is changed except a small receipt file
 (.oesu-move-receipt.json) written into each current staff folder after
 its copy verifies, in the format OESU-Personal-Move -Action Freeze
 already reads. Nothing is deleted on either side: rclone copy, never
 sync, never move. Freezing stays a separate, later step.

 Held back for current staff, per the standing decision: .pst .ost
 .accdb .mdb .qbw .qbb .laccdb .ldb. They stay on the server and are
 listed per person. Shortcuts, lock files and OS droppings are skipped.

 ACTIONS
   Plan     Read only. Finds GAM's key, installs rclone (hash pinned),
            reads the Google directory, matches each folder to a person,
            tests impersonation, sizes everything, writes manifest.csv.
   Start    Runs Plan's manifest as a SYSTEM scheduled task in the
            background (weekday daytime bandwidth capped at 40 Mbps).
   Status   Progress table from status.csv plus the worker log tail.
   Stop     Ends the scheduled task and any rclone it started.
   Worker   What the task runs. Not for direct use.
   Freeze   Monday cutover. For each current staff folder whose copy
            verified within MaxAgeHours (default 24): saves the ACL to
            C:\Migration\freeze-acl-backup, denies that person write and
            delete, leaves MOVED TO GOOGLE DRIVE.txt. Plan only unless
            WhatIf=false. Former staff folders are not touched.
   Unfreeze Removes those denies again (WhatIf=false).

 FILES   C:\Migration\personal-bulk\  manifest.csv, overrides.csv,
         status.csv, google-users.csv, logs\
 OVERRIDES  overrides.csv (Folder,Route,Email,Leaf) beats the matcher.
            Route is MyDrive, Archive or Skip.
=======================================================================
#>
param(
    [string]$Action = '',
    [string]$Only = '',
    [string]$ArchiveAs = ''
)
# Through the OESU - Run Script launcher: Mode is the action, WhatIf must be
# an explicit false for Start or Stop, and Params JSON keys arrive as env vars
# (Only, ArchiveAs, KnownArchive, NameHints, EmailHints). Staff names live in those
# variables, not in this public file.
if (-not $Action) { $Action = if ($env:Mode) { $env:Mode } else { 'Plan' } }
if ($Action -notin @('Plan','Start','Status','Stop','Worker','Freeze','Unfreeze')) { Write-Output "STOP: unknown action $Action"; exit 2 }
if (-not $Only -and $env:Only) { $Only = $env:Only }
if (-not $ArchiveAs) { $ArchiveAs = $env:ArchiveAs }
$Live = ($env:WhatIf -eq 'false')

$ErrorActionPreference = 'Continue'
$Version   = '1.2'
$Base      = 'C:\Migration\personal-bulk'
$Users     = 'C:\Data\users'
$Domain    = 'oesu.org'
$TaskName  = 'OESU Personal Bulk Copy'
$RcloneVer = 'v1.76.1'
$RcloneSha = 'DD427474E0CDB8BF1461C742340C893F153EC7BEDE92E5C1C80659248EC1DFA8'
$RcloneExe = Join-Path $Base 'rclone.exe'
$Manifest  = Join-Path $Base 'manifest.csv'
$StatusCsv = Join-Path $Base 'status.csv'
$Overrides = Join-Path $Base 'overrides.csv'
$LogDir    = Join-Path $Base 'logs'
$Stamp     = Get-Date -Format 'yyyyMMdd-HHmm'
$ReceiptName = '.oesu-move-receipt.json'

# Every folder under C:\Data\users that is not a department or system folder
# is treated as a person's folder. Listed at run time, never hardcoded.
# Department and system folders: handled by the Shared Drive kit, or stay put.
$NotPersonal = @(
 '.TemporaryItems','.Trashes','2014 - 2015 Literacy work','Beth-n-Sherry','Boards',
 'Bruce-n-Sherry','Canon','Contracts','Curriculum.Coordinator','Delete Possibles',
 'E-Rate','Emilie-n-Sherry','Fax','IT','OESU Data','Policy','Shared Accounting',
 'Shared Admin','Shared BMU','Shared Files All Staff','Shared HR',
 'Shared HR and Accounting','Shared SPED','Shared Superintendent','SNAP backup',
 'Staff.Template','Symantec_Endpoint_Protection_12.1.6_MP1a_All_Clients_EN',
 'TAX EXEMPT CERTIFICATES','Tech')

$PersonalFolders = @(Get-ChildItem -LiteralPath $Users -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notlike '.*' -and $NotPersonal -notcontains $_.Name } | Select-Object -ExpandProperty Name)

# Known facts that beat the matcher, passed in at run time.
#   KnownArchive  comma list of folders that go to the archive regardless
#   NameHints     Folder=Given Family;Folder=Given Family
$KnownArchive = @(); if ($env:KnownArchive) { $KnownArchive = @($env:KnownArchive -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
$EmailHints = @{}
if ($env:EmailHints) { foreach ($p in ($env:EmailHints -split ';')) { if ($p -match '^\s*([^=]+?)\s*=\s*(\S+@\S+)\s*$') { $EmailHints[$Matches[1]] = $Matches[2] } } }
$KnownNames = @{}
if ($env:NameHints) { foreach ($p in ($env:NameHints -split ';')) { if ($p -match '^\s*([^=]+?)\s*=\s*(\S+)\s+(.+?)\s*$') { $KnownNames[$Matches[1]] = @($Matches[2], $Matches[3]) } } }

$JunkExcludes = @('Thumbs.db','desktop.ini','~$*','*.tmp','*.lnk','.DS_Store','._*',
                  '.apdisk','.TemporaryItems/**','.Trashes/**',$ReceiptName,
                  'MOVED TO GOOGLE DRIVE.txt')
$HeldBack     = @('*.pst','*.ost','*.accdb','*.mdb','*.qbw','*.qbb','*.laccdb','*.ldb')

# Weekdays 7:30 to 5:00 capped at 5 MB/s (40 Mbps) for the Bradford
# circuit; nights and weekends uncapped. The Friday 17:00 entry carries
# through the weekend.
$BwLimit = 'Mon-07:30,5M Mon-17:00,off Tue-07:30,5M Tue-17:00,off Wed-07:30,5M Wed-17:00,off Thu-07:30,5M Thu-17:00,off Fri-07:30,5M Fri-17:00,off'

function Say([string]$m) { Write-Output $m }
function Stop-Now([string]$m, [string]$code) {
    Say "STOP: $m"; Say "DONE|OESU-Personal-Bulk|$Version|$code|$env:COMPUTERNAME"; exit 2
}
function Ensure-Dir([string]$p) { if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null } }

Say '======================================================================='
Say " OESU-Personal-Bulk v$Version   action: $Action   computer: $env:COMPUTERNAME"
Say " time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Say '======================================================================='
Ensure-Dir $Base; Ensure-Dir $LogDir

# ----------------------------------------------------------------------
# GAM: where its config and service account key live. The key path is
# handed to rclone; its contents are never printed.
# ----------------------------------------------------------------------
function Find-GamConfig {
    $cands = New-Object System.Collections.Generic.List[string]
    foreach ($v in @([Environment]::GetEnvironmentVariable('GAMCFGDIR','Machine'),
                     [Environment]::GetEnvironmentVariable('GAMCFGDIR','Process'))) { if ($v) { $cands.Add($v) } }
    foreach ($p in @('C:\GAM7','C:\GAMConfig','C:\GAM','C:\Windows\System32\config\systemprofile\.gam')) { $cands.Add($p) }
    Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $cands.Add((Join-Path $_.FullName '.gam')); $cands.Add((Join-Path $_.FullName 'GAMConfig')) }
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'oauth2service.json'))) { return $c }
    }
    return $null
}
function Find-Gam {
    foreach ($p in @('C:\GAM7\gam.exe','C:\GAM\gam.exe')) { if (Test-Path -LiteralPath $p) { return $p } }
    $g = Get-Command gam.exe -ErrorAction SilentlyContinue; if ($g) { return $g.Source }
    return $null
}

# ----------------------------------------------------------------------
# rclone: download once, hash pinned, no config file (env vars only).
# ----------------------------------------------------------------------
function Ensure-Rclone {
    if (Test-Path -LiteralPath $RcloneExe) { return }
    Say "Installing rclone $RcloneVer to $Base"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $zip = Join-Path $env:TEMP "rclone-$RcloneVer.zip"
    $url = "https://github.com/rclone/rclone/releases/download/$RcloneVer/rclone-$RcloneVer-windows-amd64.zip"
    try { (New-Object Net.WebClient).DownloadFile($url, $zip) } catch { Stop-Now "Could not download rclone: $($_.Exception.Message)" 'nodownload' }
    $h = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ($h -ne $RcloneSha) { Remove-Item $zip -Force -ErrorAction SilentlyContinue; Stop-Now "rclone zip hash $h does not match the pinned $RcloneSha. Not installed." 'badhash' }
    $tmp = Join-Path $env:TEMP "rclone-x-$Stamp"
    Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
    $exe = Get-ChildItem $tmp -Recurse -Filter rclone.exe | Select-Object -First 1
    if (-not $exe) { Stop-Now 'rclone.exe not found in the zip.' 'noexe' }
    Copy-Item -LiteralPath $exe.FullName -Destination $RcloneExe -Force
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    Say "  rclone installed, zip SHA-256 verified"
}
function Set-RcloneEnv([string]$keyFile) {
    $conf = Join-Path $Base 'rclone.conf'
    if (-not (Test-Path -LiteralPath $conf)) { Set-Content -LiteralPath $conf -Value '' -Encoding ASCII }
    $env:RCLONE_CONFIG = $conf
    $env:RCLONE_CONFIG_GD_TYPE = 'drive'
    $env:RCLONE_CONFIG_GD_SCOPE = 'drive'
    $env:RCLONE_CONFIG_GD_SERVICE_ACCOUNT_FILE = $keyFile
}
function Filter-Args([string]$route) {
    $a = @('--ignore-case')
    foreach ($x in $JunkExcludes) { $a += @('--exclude', $x) }
    if ($route -eq 'MyDrive') { foreach ($x in $HeldBack) { $a += @('--exclude', $x) } }
    return $a
}
function Dest-Remote($row) {
    if ($row.Route -eq 'Archive') { return "gd,team_drive=$($row.ArchiveId):$($row.Folder)" }
    return "gd:$($row.Leaf)"
}
function As-Who($row) { if ($row.Route -eq 'Archive') { return $ArchiveAs } else { return $row.Email } }
function Rc-Size([string]$path, [string]$who, [string[]]$filters) {
    $a = @('size', $path, '--json') + $filters
    if ($who) { $a += @('--drive-impersonate', $who) }
    $out = & $RcloneExe @a 2>$null
    try { return ($out -join '' | ConvertFrom-Json) } catch { return $null }
}

# ----------------------------------------------------------------------
# Status and Stop need nothing else.
# ----------------------------------------------------------------------
if ($Action -eq 'Status') {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) { $i = $t | Get-ScheduledTaskInfo; Say "Task: $($t.State)   last run: $($i.LastRunTime)   result: $($i.LastTaskResult)" } else { Say 'Task: not registered' }
    $rc = @(Get-Process rclone -ErrorAction SilentlyContinue)
    Say "rclone processes running: $($rc.Count)"
    if (Test-Path -LiteralPath $StatusCsv) {
        $s = @(Import-Csv -LiteralPath $StatusCsv)
        $s | Format-Table Folder,Route,State,SrcFiles,DstFiles,CheckDiffs,EndUtc -AutoSize | Out-String -Width 220 | Say
        foreach ($r in $s) { Say "STATUS|$($r.Folder)|$($r.Route)|$($r.State)|$($r.SrcFiles)|$($r.DstFiles)|$($r.CheckDiffs)" }
        $done = @($s | Where-Object State -eq 'verified').Count
        $m = @(Import-Csv -LiteralPath $Manifest | Where-Object Route -ne 'Skip').Count
        Say "INFO|progress|$done of $m verified"
    } else { Say 'No status.csv yet.' }
    $wl = Get-ChildItem $LogDir -Filter 'worker-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if ($wl) { Say ''; Say "Last 25 lines of $($wl.Name):"; Get-Content -LiteralPath $wl.FullName -Tail 25 | ForEach-Object { Say "  $_" } }
    Say "DONE|OESU-Personal-Bulk|$Version|status|$env:COMPUTERNAME"; exit 0
}
if ($Action -in @('Start','Stop','Unfreeze') -and -not $Live) {
    Say "DRY RUN: $Action changes things, so it needs WhatIf=false. Nothing done."
    Say "DONE|OESU-Personal-Bulk|$Version|dryrun|$env:COMPUTERNAME"; exit 0
}
if ($Action -eq 'Stop') {
    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop; Say 'Task stopped.' } catch { Say "Task: $($_.Exception.Message)" }
    Get-Process rclone -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $RcloneExe } | Stop-Process -Force -ErrorAction SilentlyContinue
    Say 'rclone stopped. Rerunning Start later resumes where it left off; nothing is lost.'
    Say "DONE|OESU-Personal-Bulk|$Version|stop|$env:COMPUTERNAME"; exit 0
}

# ----------------------------------------------------------------------
# Common setup for Plan, Start, Worker
# ----------------------------------------------------------------------
$GamCfg = Find-GamConfig
if (-not $GamCfg) { Stop-Now 'No GAM oauth2service.json found (checked GAMCFGDIR, C:\GAM7, C:\GAMConfig, every profile''s .gam). Point GAMCFGDIR at the GAM config folder.' 'nogam' }
$KeyFile = Join-Path $GamCfg 'oauth2service.json'
$saEmail = ''; $saClient = ''
try { $k = Get-Content -LiteralPath $KeyFile -Raw | ConvertFrom-Json; $saEmail = $k.client_email; $saClient = $k.client_id } catch { }
Say "GAM config     : $GamCfg"
Say "Service account: $saEmail (client ID $saClient)"
Ensure-Rclone
Set-RcloneEnv $KeyFile

# ======================================================================
# PLAN
# ======================================================================
if ($Action -eq 'Plan') {
    $gam = Find-Gam
    if (-not $gam) { Stop-Now 'gam.exe not found.' 'nogamexe' }
    $env:GAMCFGDIR = $GamCfg
    $gu = Join-Path $Base 'google-users.csv'
    Say "Reading the Google directory with $gam"
    if (Test-Path -LiteralPath $gu) { Remove-Item -LiteralPath $gu -Force }
    & $gam redirect csv $gu print users fields primaryemail,name,suspended,ou 2>&1 | Select-Object -Last 3 | ForEach-Object { Say "  gam: $_" }
    $G = @()
    if (Test-Path -LiteralPath $gu) { $G = @(Import-Csv -LiteralPath $gu) }
    if ($G.Count -eq 0) { Say 'WARN|GAM could not list users; matching from AD and folder names only, impersonation test decides' }
    Say "  $($G.Count) Google accounts"
    $byEmail = @{}; foreach ($u in $G) { $byEmail[$u.primaryEmail.ToLower()] = $u }

    # Drive letters people know, from the September live mapping scan.
    $letters = @{}
    $lm = 'C:\Migration\live-mappings.csv'
    if (Test-Path -LiteralPath $lm) {
        foreach ($r in (Import-Csv -LiteralPath $lm)) {
            $vals = @($r.PSObject.Properties | ForEach-Object { [string]$_.Value })
            $letter = $vals | Where-Object { $_ -match '^[D-Zd-z]:?$' } | Select-Object -First 1
            $remote = $vals | Where-Object { $_ -like '\\*' } | Select-Object -First 1
            if ($letter -and $remote) {
                $leaf = ($remote.TrimEnd('\') -split '\\')[-1]
                if ($PersonalFolders -contains $leaf -and -not $letters.ContainsKey($leaf)) { $letters[$leaf] = $letter.Substring(0,1).ToUpper() }
            }
        }
    }
    Say "  drive letters known for $($letters.Count) personal folders (live-mappings.csv)"

    # Archive - Former Staff shared drive ID.
    $archiveId = ''
    foreach ($f in @('C:\Migration\shared-drive-ids.csv','C:\Migration\drivefs-map.csv')) {
        if (-not $archiveId -and (Test-Path -LiteralPath $f)) {
            foreach ($r in (Import-Csv -LiteralPath $f)) {
                $vals = @($r.PSObject.Properties | ForEach-Object { [string]$_.Value })
                if (($vals -join '|') -match 'Archive - Former Staff') {
                    $id = $vals | Where-Object { $_ -match '^0A[A-Za-z0-9_-]{15,}$' } | Select-Object -First 1
                    if ($id) { $archiveId = $id; break }
                }
            }
        }
    }
    Say "  Archive - Former Staff drive ID: $(if ($archiveId) { $archiveId } else { 'NOT FOUND' })"

    $archiveAuth = ''
    if ($archiveId -and $ArchiveAs) {
        $al = & $RcloneExe lsf "gd,team_drive=${archiveId}:" --dirs-only --max-depth 1 --drive-impersonate $ArchiveAs 2>&1
        if ($LASTEXITCODE -eq 0) { $archiveAuth = 'ok'; Say "  Archive drive reachable as $ArchiveAs; existing folders: $((@($al) | ForEach-Object { "$_".TrimEnd('/') }) -join ', ')" }
        else { $archiveAuth = 'error'; Say "WARN|Archive drive not reachable as ${ArchiveAs}: $((@($al) | Select-Object -Last 1))" }
    }

    $ov = @{}
    if (Test-Path -LiteralPath $Overrides) { foreach ($r in (Import-Csv -LiteralPath $Overrides)) { $ov[$r.Folder] = $r } }

    Say "  $($PersonalFolders.Count) personal folders under $Users"
    if (-not $ArchiveAs) { Say 'WARN|ArchiveAs not set; former staff rows will be skipped' }

    $adOk = $false; try { Import-Module ActiveDirectory -ErrorAction Stop; $adOk = $true } catch { }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($f in $PersonalFolders) {
        if ($Only -and (($Only -split ',') -notcontains $f)) { continue }
        $src = Join-Path $Users $f
        if (-not (Test-Path -LiteralPath $src)) { Say "MISSING|$f"; continue }
        $notes = New-Object System.Collections.Generic.List[string]
        $email = ''; $sam = ''; $adEnabled = ''

        # Who is it in AD: the explicit, non built in ACE on the folder.
        try {
            $ace = (Get-Acl -LiteralPath $src).Access | Where-Object { -not $_.IsInherited -and $_.AccessControlType -eq 'Allow' -and "$($_.IdentityReference)" -match '^OESU\\' -and "$($_.IdentityReference)" -notmatch '\\(Administrator|Domain Admins|Scanner)$' } | Select-Object -First 1
            if ($ace) { $sam = ("$($ace.IdentityReference)" -split '\\')[1] }
        } catch { }
        if ($adOk -and $sam) {
            try { $ad = Get-ADUser $sam -Properties mail, Enabled -ErrorAction Stop
                  $adEnabled = "$($ad.Enabled)"
                  foreach ($e in @($ad.mail, $ad.UserPrincipalName)) { if ($e -and -not $email -and $byEmail.ContainsKey($e.ToLower())) { $email = $e.ToLower() } } } catch { }
        }
        if (-not $email) { $guess = ($f -replace '_','.').ToLower() + "@$Domain"; if ($byEmail.ContainsKey($guess)) { $email = $guess } }
        if (-not $email) {
            $parts = if ($KnownNames.ContainsKey($f)) { $KnownNames[$f] } else { @($f -split '[._]', 2) }
            if ($parts.Count -eq 2) {
                $fam1 = $parts[1]; $fam2 = $parts[1] -replace '-',' '
                $hit = @($G | Where-Object { $_.'name.givenName' -eq $parts[0] -and ($_.'name.familyName' -eq $fam1 -or $_.'name.familyName' -eq $fam2) })
                if ($hit.Count -eq 1) { $email = $hit[0].primaryEmail.ToLower(); $notes.Add('matched by name') }
                elseif ($hit.Count -gt 1) { $notes.Add("$($hit.Count) name matches, none chosen") }
            }
        }
        if (-not $email -and $G.Count -eq 0) { $email = ($f -replace '_','.').ToLower() + "@$Domain"; $notes.Add('email guessed, no directory') }
        # Last tries: common address shapes, then ask Google to resolve the
        # guess in case it is an alias of a different primary address.
        if (-not $email -and $G.Count -gt 0) {
            $pp = @($f -split '[._]', 2)
            if ($pp.Count -eq 2) {
                $fn = $pp[0].ToLower(); $ln = ($pp[1] -replace '[^A-Za-z-]','').ToLower()
                foreach ($c in @("$fn$ln@$Domain", "$($fn.Substring(0,1))$ln@$Domain", "$fn.$($ln -replace '-','')@$Domain")) {
                    if (-not $email -and $byEmail.ContainsKey($c)) { $email = $c; $notes.Add('matched by address shape') }
                }
            }
            if (-not $email) {
                $guess = ($f -replace '_','.').ToLower() + "@$Domain"
                $inf = & $gam info user $guess fields primaryemail 2>&1 | Select-Object -First 3
                $m = [regex]::Match(($inf -join ' '), 'User:\s*([^\s,]+@[^\s,]+)')
                if ($m.Success -and $byEmail.ContainsKey($m.Groups[1].Value.ToLower())) { $email = $m.Groups[1].Value.ToLower(); $notes.Add("alias $guess resolves here") }
            }
        }
        if ($EmailHints.ContainsKey($f)) { $email = $EmailHints[$f].ToLower(); $notes.Add('email from hint') }
        $gUser = if ($email) { $byEmail[$email] } else { $null }
        $suspended = if ($gUser) { "$($gUser.suspended)" } else { '' }
        $ou = if ($gUser) { "$($gUser.orgUnitPath)" } else { '' }

        $route = 'MyDrive'
        if (-not $gUser -and $G.Count -gt 0) { $route = 'Archive'; $notes.Add('no Google account') }
        elseif ($suspended -eq 'True') { $route = 'Archive'; $notes.Add('Google suspended') }
        elseif ($ou -match 'Gone|Former|Inactive|Suspend') { $route = 'Archive'; $notes.Add("OU $ou") }
        if ($KnownArchive -contains $f) { if ($route -ne 'Archive') { $notes.Add('known former staff') }; $route = 'Archive' }
        if ($adEnabled -eq 'False' -and $route -eq 'MyDrive') { $notes.Add('AD disabled but Google active: check') }

        $leaf = if ($letters.ContainsKey($f)) { "$($letters[$f]) Drive" } else { $f }
        if ($ov.ContainsKey($f)) {
            $o = $ov[$f]
            if ($o.Route) { $route = $o.Route }
            if ($o.Email) { $email = $o.Email.ToLower() }
            if ($o.Leaf)  { $leaf = $o.Leaf }
            $notes.Add('override')
        }

        # Impersonation test, and whether a Drive copy already exists.
        $auth = ''; $existing = ''
        if ($route -eq 'MyDrive') {
            $ls = & $RcloneExe lsf 'gd:' --dirs-only --max-depth 1 --drive-impersonate $email 2>&1
            if ($LASTEXITCODE -eq 0) {
                $auth = 'ok'
                $dirs = @($ls | ForEach-Object { "$_".TrimEnd('/') })
                if ($dirs -contains $leaf) { $existing = $leaf }
                elseif ($dirs -contains $f) { $existing = $f; $leaf = $f; $notes.Add('reusing existing Drive folder') }
                else {
                    $other = @($dirs | Where-Object { $_ -match '^[A-Z] Drive$' })
                    if ($other.Count -gt 0 -and -not $letters.ContainsKey($f)) { $leaf = $other[0]; $existing = $other[0]; $notes.Add("reusing existing $($other[0])") }
                }
            } else {
                $msg = (@($ls) | Select-Object -Last 1) -replace '\s+',' '
                if ($msg -match 'unauthorized_client|access_denied') { $auth = 'delegation' } else { $auth = 'error' }
                $notes.Add("impersonation failed: $msg")
            }
        } elseif ($route -eq 'Archive') {
            if (-not $archiveId) { $auth = 'noarchive' } elseif ($archiveAuth -eq 'ok') { $auth = 'ok' } else { $auth = 'error' }
        }

        $fa = Filter-Args $route
        $sz = Rc-Size $src '' $fa
        if ($sz -and [long]$sz.count -eq 0 -and -not $ov.ContainsKey($f)) { $route = 'Skip'; $notes.Add('no files to copy') }
        $hb = $null
        if ($route -eq 'MyDrive') {
            $ia = @('--ignore-case'); foreach ($x in $HeldBack) { $ia += @('--include', $x) }
            $hb = Rc-Size $src '' $ia
        }
        $rows.Add([pscustomobject]@{
            Folder = $f; Route = $route; Email = $email; Sam = $sam; Leaf = $leaf
            ArchiveId = $archiveId; Files = $(if ($sz) { $sz.count } else { '' })
            GB = $(if ($sz) { [math]::Round($sz.bytes / 1GB, 2) } else { '' })
            HeldBackFiles = $(if ($hb) { $hb.count } else { 0 })
            HeldBackGB = $(if ($hb) { [math]::Round($hb.bytes / 1GB, 2) } else { 0 })
            Existing = $existing; Auth = $auth; ADEnabled = $adEnabled
            Notes = ($notes -join '; ')
        })
    }
    $rows | Export-Csv -LiteralPath $Manifest -NoTypeInformation -Encoding UTF8
    Say ''
    $rows | Format-Table Folder,Route,Email,Leaf,Files,GB,HeldBackFiles,Auth,Notes -AutoSize | Out-String -Width 260 | Say
    foreach ($r in $rows) { Say "ROW|$($r.Folder)|$($r.Route)|$($r.Email)|$($r.Leaf)|$($r.Files)|$($r.GB)|$($r.HeldBackFiles)|$($r.HeldBackGB)|$($r.Auth)|$($r.Existing)|$($r.Notes)" }
    $my = @($rows | Where-Object Route -eq 'MyDrive'); $ar = @($rows | Where-Object Route -eq 'Archive')
    $gbAll = ($rows | Where-Object Route -ne 'Skip' | Measure-Object GB -Sum).Sum
    Say ''
    Say ("INFO|plan|{0} to My Drive, {1} to Archive, {2:N1} GB total" -f $my.Count, $ar.Count, $gbAll)
    $bad = @($rows | Where-Object { $_.Route -ne 'Skip' -and $_.Auth -ne 'ok' })
    if ($bad.Count -gt 0) { Say "WARN|$($bad.Count) rows failed the access test; Start skips them until fixed: $(($bad | ForEach-Object Folder) -join ', ')" }
    if (@($rows | Where-Object Auth -eq 'delegation').Count -gt 0) {
        Say "WARN|delegation: in Admin console, Security, API controls, Domain wide delegation, client ID $saClient needs scope https://www.googleapis.com/auth/drive"
    }
    Say "Manifest: $Manifest   (edit overrides.csv and rerun Plan to change a row)"
    Say "DONE|OESU-Personal-Bulk|$Version|plan|$env:COMPUTERNAME"; exit 0
}

# ======================================================================
# FREEZE / UNFREEZE: Monday cutover, current staff folders only
# ======================================================================
if ($Action -in @('Freeze','Unfreeze')) {
    if (-not (Test-Path -LiteralPath $Manifest)) { Stop-Now 'Run Plan first.' 'noplan' }
    $MaxAge = 24; if ($env:MaxAgeHours) { $MaxAge = [double]$env:MaxAgeHours }
    $rows = @(Import-Csv -LiteralPath $Manifest | Where-Object Route -eq 'MyDrive')
    if ($Only) { $rows = @($rows | Where-Object { ($Only -split ',') -contains $_.Folder }) }
    $aclDir = 'C:\Migration\freeze-acl-backup'; Ensure-Dir $aclDir
    $nb = 'OESU'; try { $nb = (Get-ADDomain -ErrorAction Stop).NetBIOSName } catch { }
    $done = 0; $skipped = 0
    foreach ($r in $rows) {
        $folder = Join-Path $Users $r.Folder
        if (-not $r.Sam) { Say "SKIP|$($r.Folder)|no personal account on the folder ACL, cannot freeze per folder (share level read only covers it)"; $skipped++; continue }
        $who = "$nb\$($r.Sam)"
        if ($Action -eq 'Unfreeze') {
            if (-not $Live) { Say "PLAN|unfreeze|$folder|$who"; continue }
            & icacls.exe $folder /remove:d $who /T /C 2>&1 | Out-Null
            Say "UNFROZE|$($r.Folder)|$who"; $done++; continue
        }
        $rp = Join-Path $folder $ReceiptName
        $rec = $null; try { $rec = Get-Content -LiteralPath $rp -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
        if (-not $rec) { Say "SKIP|$($r.Folder)|no receipt, copy not verified"; $skipped++; continue }
        $age = ([datetimeoffset]::UtcNow.ToUnixTimeMilliseconds() - [long]$rec.FinishedUnixMs) / 3600000.0
        if (-not $rec.Matched) { Say "SKIP|$($r.Folder)|last copy did not verify"; $skipped++; continue }
        if ($age -gt $MaxAge) { Say ("SKIP|{0}|receipt {1:N1} h old, rerun Start first" -f $r.Folder, $age); $skipped++; continue }
        $open = @(); try { $open = @(Get-SmbOpenFile -ErrorAction Stop | Where-Object { $_.Path -like "$folder\*" }) } catch { }
        if (-not $Live) { Say ("PLAN|freeze|{0}|{1}|receipt {2:N1} h old|{3} open files" -f $folder, $who, $age, $open.Count); continue }
        if ($open.Count -gt 0) { $open | Close-SmbOpenFile -Force -ErrorAction SilentlyContinue }
        $aclFile = Join-Path $aclDir ("{0}_{1}.acl" -f (($folder -replace '[:\\/ ]+','_').Trim('_')), $Stamp)
        Push-Location -LiteralPath $Users; & icacls.exe $r.Folder /save $aclFile /T /C 2>&1 | Out-Null; Pop-Location
        if (-not (Test-Path -LiteralPath $aclFile)) { Say "SKIP|$($r.Folder)|ACL backup failed, nothing changed"; $skipped++; continue }
        & icacls.exe $folder /deny "${who}:(OI)(CI)(W,D,DC)" /C 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Say "SKIP|$($r.Folder)|icacls deny failed"; $skipped++; continue }
        $note = "These files moved to Google Drive on $(Get-Date -Format 'MMMM d, yyyy'). They are in your own My Drive, in the folder $($r.Leaf), and open from the same drive letter on your PC. This folder is now read only and is kept as a safety copy. Questions: Jeff Jamele, jeff.jamele@oesu.org"
        try { Set-Content -LiteralPath (Join-Path $folder 'MOVED TO GOOGLE DRIVE.txt') -Value $note -Encoding UTF8 -ErrorAction Stop } catch { }
        Say "FROZE|$($r.Folder)|$who|acl $(Split-Path -Leaf $aclFile)"; $done++
    }
    Say "INFO|$Action|$done done|$skipped skipped|live=$Live"
    Say "DONE|OESU-Personal-Bulk|$Version|$($Action.ToLower())|$env:COMPUTERNAME"; exit 0
}

# ======================================================================
# START: hand the manifest to a SYSTEM scheduled task
# ======================================================================
if ($Action -eq 'Start') {
    if (-not (Test-Path -LiteralPath $Manifest)) { Stop-Now 'Run Plan first.' 'noplan' }
    $age = (New-TimeSpan -Start (Get-Item -LiteralPath $Manifest).LastWriteTime -End (Get-Date)).TotalHours
    if ($age -gt 72) { Stop-Now ("The manifest is {0:N0} hours old. Rerun Plan." -f $age) 'staleplan' }
    $self = Join-Path $Base 'OESU-Personal-Bulk.ps1'
    if (-not $PSCommandPath) { Stop-Now 'Cannot tell where this script was run from, so it cannot be saved for the task.' 'noself' }
    if ($PSCommandPath -ne $self) { Copy-Item -LiteralPath $PSCommandPath -Destination $self -Force }
    Say "Worker script saved: $self  SHA-256 $((Get-FileHash -LiteralPath $self -Algorithm SHA256).Hash)"
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing -and $existing.State -eq 'Running') { Stop-Now 'The copy task is already running. Use Status.' 'running' }
    $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$self`" -Action Worker"
    if ($ArchiveAs) { $arg += " -ArchiveAs $ArchiveAs" }
    if ($Only) { $arg += " -Only `"$Only`"" }
    $act  = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $arg
    $prin = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $set  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Days 4) -StartWhenAvailable -DontStopOnIdleEnd -AllowStartIfOnBatteries
    Register-ScheduledTask -TaskName $TaskName -Action $act -Principal $prin -Settings $set -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName
    Say "Started scheduled task '$TaskName' as SYSTEM. Check progress with -Action Status."
    Say "DONE|OESU-Personal-Bulk|$Version|start|$env:COMPUTERNAME"; exit 0
}

# ======================================================================
# WORKER: copy, check, receipt. One folder at a time, smallest first.
# ======================================================================
if ($Action -eq 'Worker') {
    $wlog = Join-Path $LogDir "worker-$Stamp.log"
    Start-Transcript -LiteralPath $wlog -Append | Out-Null
    $rows = @(Import-Csv -LiteralPath $Manifest | Where-Object { $_.Route -ne 'Skip' })
    $rows = @($rows | Where-Object { $_.Auth -eq 'ok' })
    if ($Only) { $rows = @($rows | Where-Object { ($Only -split ',') -contains $_.Folder }) }
    $rows = @($rows | Sort-Object { [double]("0" + $_.GB) })
    $status = @{}
    if (Test-Path -LiteralPath $StatusCsv) { foreach ($s in (Import-Csv -LiteralPath $StatusCsv)) { $status[$s.Folder] = $s } }
    function Save-Status { $status.Values | Sort-Object Folder | Export-Csv -LiteralPath $StatusCsv -NoTypeInformation -Encoding UTF8 }

    foreach ($pass in 1..2) {
        foreach ($r in $rows) {
            if ($pass -eq 2 -and $status[$r.Folder].State -eq 'verified') { continue }
            $src  = Join-Path $Users $r.Folder
            $dst  = Dest-Remote $r
            $who  = As-Who $r
            $fa   = Filter-Args $r.Route
            $flog = Join-Path $LogDir ("{0}-{1}.log" -f ($r.Folder -replace '[^\w.-]','_'), $Stamp)
            $st = [pscustomobject]@{ Folder=$r.Folder; Route=$r.Route; Email=$r.Email; Dest=$dst; State='copying'
                    StartUtc=(Get-Date).ToUniversalTime().ToString('s'); EndUtc=''; CopyExit=''; CheckDiffs=''
                    SrcFiles=''; DstFiles=''; SrcBytes=''; DstBytes=''; Pass=$pass }
            $status[$r.Folder] = $st; Save-Status
            Write-Output "[$(Get-Date -Format s)] pass $pass  $($r.Folder) -> $dst as $who"

            $ca = @('copy', $src, $dst, '--drive-impersonate', $who, '--transfers', '4', '--checkers', '8',
                    '--drive-chunk-size', '64M', '--retries', '5', '--low-level-retries', '20',
                    '--local-no-check-updated', '--create-empty-src-dirs', '--update', '--bwlimit', $BwLimit,
                    '--log-file', $flog, '--log-level', 'INFO', '--stats', '5m') + $fa
            & $RcloneExe @ca
            $st.CopyExit = $LASTEXITCODE

            $st.State = 'checking'; Save-Status
            $ka = @('check', $src, $dst, '--one-way', '--drive-impersonate', $who, '--log-file', $flog, '--log-level', 'NOTICE') + $fa
            $chk = & $RcloneExe @ka 2>&1
            $checkExit = $LASTEXITCODE
            $diffs = 0
            foreach ($l in @($chk) + @(Get-Content -LiteralPath $flog -Tail 40 -ErrorAction SilentlyContinue)) {
                if ("$l" -match '(\d+) differences found') { $diffs = [int]$Matches[1] }
            }
            if ($checkExit -ne 0 -and $diffs -eq 0) { $diffs = -1 }
            $st.CheckDiffs = $diffs
            $s1 = Rc-Size $src '' $fa; $s2 = Rc-Size $dst $who $fa
            if ($s1) { $st.SrcFiles = $s1.count; $st.SrcBytes = $s1.bytes }
            if ($s2) { $st.DstFiles = $s2.count; $st.DstBytes = $s2.bytes }
            $ok = ($st.CopyExit -eq 0 -and $checkExit -eq 0)
            $st.State = if ($ok) { 'verified' } else { 'needs rerun' }
            $st.EndUtc = (Get-Date).ToUniversalTime().ToString('s')
            Save-Status
            Write-Output "    exit $($st.CopyExit), differences $diffs, files $($st.SrcFiles) -> $($st.DstFiles): $($st.State)"

            # Receipt for the later freeze, current staff only, same fields
            # OESU-Personal-Move -Action Freeze reads.
            if ($r.Route -eq 'MyDrive') {
                $who2 = if ($r.Sam) { "OESU\$($r.Sam)" } else { $r.Email }
                $rec = [pscustomobject]@{
                    Version = "Bulk $Version"; User = "$who2 ($($r.Email), impersonated by OESU-Personal-Bulk)"
                    Computer = $env:COMPUTERNAME; Source = $src; Destination = "My Drive\$($r.Leaf)"
                    DestinationLeaf = $r.Leaf; ServerFiles = $st.SrcFiles; DriveFiles = $st.DstFiles
                    Matched = $ok; RobocopyExit = $st.CopyExit; Failed = $diffs
                    Excluded = (($JunkExcludes + $HeldBack) -join ' '); Log = $flog
                    FinishedUtc = (Get-Date).ToUniversalTime().ToString('o')
                    FinishedUnixMs = [long]([datetimeoffset]::UtcNow.ToUnixTimeMilliseconds())
                }
                try { $rec | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $src $ReceiptName) -Encoding UTF8 -ErrorAction Stop
                      $rf = Get-Item -LiteralPath (Join-Path $src $ReceiptName) -Force; $rf.Attributes = $rf.Attributes -bor [IO.FileAttributes]::Hidden }
                catch { Write-Output "    receipt not written: $($_.Exception.Message)" }
            }
        }
    }
    $v = @($status.Values | Where-Object State -eq 'verified').Count
    Write-Output "[$(Get-Date -Format s)] finished: $v of $($rows.Count) verified"
    Stop-Transcript | Out-Null
    exit 0
}
