<#
.SYNOPSIS
    Diagnose whether the packaged (MSIX) Codex desktop app can be migrated to a second
    profile and run side by side with the existing one.

.DESCRIPTION
    Read-only by default. Answers four questions in order:

      Q1  Where does the app keep its state, and is any of it outside CODEX_HOME?
      Q2  Is there a launchable, environment-inheriting entry point (an app execution
          alias) as opposed to broker-only activation?
      Q3  Does the package permit multiple simultaneous instances?
      Q4  Is the app Electron-based (so --user-data-dir means anything)?

    Then it inventories CODEX_HOME and reports what a migration would and would not carry,
    and prints a verdict on side-by-side feasibility.

    -Probe adds two live tests that briefly launch the app. -Probe temporarily sets a
    User-scope CODEX_HOME and always restores the previous value, including on Ctrl-C.

.PARAMETER Probe
    Run the live launch tests. Requires the app to be closed first. Mutates User-scope
    CODEX_HOME for the duration of the test only.

.PARAMETER SourceHome
    CODEX_HOME to inspect as the migration source. Default: %USERPROFILE%\.codex

.PARAMETER TargetHome
    CODEX_HOME to inspect as the migration target. Default: %USERPROFILE%\.codex-work

.PARAMETER ReportPath
    Where to write the Markdown report. Default: .\codex-diagnostic-<timestamp>.md

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Codex-Desktop-Diagnose.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Codex-Desktop-Diagnose.ps1 -Probe

.NOTES
    Read-only unless -Probe is passed. Never touches CODEX_HOME contents.
#>

[CmdletBinding()]
param(
    [switch]$Probe,
    [string]$SourceHome  = (Join-Path $env:USERPROFILE '.codex'),
    [string]$TargetHome  = (Join-Path $env:USERPROFILE '.codex-work'),
    [string]$ReportPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

if (-not $ReportPath) {
    $ReportPath = Join-Path (Get-Location) ("codex-diagnostic-{0}.md" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

# ---------------------------------------------------------------------------
# Output helpers - everything echoed also lands in the report
# ---------------------------------------------------------------------------

$Script:Report  = [System.Collections.Generic.List[string]]::new()
$Script:Facts   = [ordered]@{}

function Add-Line { param([string]$Text = '') $Script:Report.Add($Text) }

function Section {
    param([Parameter(Mandatory)][string]$Title)
    Write-Host ''
    Write-Host "  == $Title " -NoNewline -ForegroundColor Cyan
    Write-Host ('=' * [Math]::Max(4, 66 - $Title.Length)) -ForegroundColor DarkCyan
    Add-Line ''
    Add-Line "## $Title"
    Add-Line ''
}

function Item {
    param(
        [Parameter(Mandatory)][string]$Label,
        [AllowNull()]$Value,
        [ValidateSet('info','good','warn','bad')][string]$Level = 'info'
    )
    $v = if ($null -eq $Value -or "$Value" -eq '') { '(none)' } else { "$Value" }
    $mark, $col = switch ($Level) {
        'good' { '[+]', 'Green' }
        'warn' { '[!]', 'Yellow' }
        'bad'  { '[x]', 'Red' }
        default { '[i]', 'Gray' }
    }
    Write-Host ("  {0} {1,-30} {2}" -f $mark, $Label, $v) -ForegroundColor $col
    Add-Line ("- **{0}**: {1}" -f $Label, $v)
}

function Note {
    param([Parameter(Mandatory)][string]$Text, [ValidateSet('info','good','warn','bad')][string]$Level = 'info')
    $col = switch ($Level) { 'good' {'Green'} 'warn' {'Yellow'} 'bad' {'Red'} default {'DarkGray'} }
    Write-Host ("      {0}" -f $Text) -ForegroundColor $col
    Add-Line ("  - {0}" -f $Text)
}

function Fact { param([string]$Key, $Value) $Script:Facts[$Key] = $Value }

function Get-DirSize {
    <# Strict-mode-safe: Measure-Object returns nothing for an empty pipeline, so
       $m.Count / $m.Sum would be a null property access on empty directories. #>
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Files = 0; Bytes = [int64]0; SizeMB = 0 }
    }
    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)
    $bytes = [int64]0
    if ($files.Count -gt 0) {
        $m = $files | Measure-Object -Property Length -Sum
        if ($m -and $null -ne $m.Sum) { $bytes = [int64]$m.Sum }
    }
    [pscustomobject]@{
        Files  = $files.Count
        Bytes  = $bytes
        SizeMB = [math]::Round($bytes / 1MB, 1)
    }
}

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------

Clear-Host
Write-Host ''
Write-Host '  +--------------------------------------------------------------------+' -ForegroundColor DarkCyan
Write-Host '  |  Codex Desktop - migration & side-by-side feasibility diagnostic   |' -ForegroundColor Cyan
Write-Host '  +--------------------------------------------------------------------+' -ForegroundColor DarkCyan

Add-Line "# Codex Desktop diagnostic"
Add-Line ''
Add-Line ("Generated: {0}  " -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'))
Add-Line ("Machine: {0}  User: {1}  PowerShell: {2}" -f $env:COMPUTERNAME, $env:USERNAME, $PSVersionTable.PSVersion)
Add-Line ("Source CODEX_HOME: ``{0}``  " -f $SourceHome)
Add-Line ("Target CODEX_HOME: ``{0}``" -f $TargetHome)

# ---------------------------------------------------------------------------
# 1. Package identity
# ---------------------------------------------------------------------------

Section 'Package identity'

$pkg = Get-AppxPackage -ErrorAction SilentlyContinue |
       Where-Object { $_.Name -match 'Codex|OpenAI|ChatGPT' } | Select-Object -First 1

if (-not $pkg) {
    Item 'MSIX package' 'not found' 'warn'
    Note 'If the app is installed unpackaged, Codex-Desktop-MultiProfile.ps1 should work as designed.'
    Fact 'Packaged' $false
} else {
    Fact 'Packaged' $true
    Item 'Name'              $pkg.Name             'info'
    Item 'PackageFamilyName' $pkg.PackageFamilyName 'info'
    Item 'Version'           $pkg.Version          'info'
    Item 'Architecture'      $pkg.Architecture     'info'
    Item 'InstallLocation'   $pkg.InstallLocation  'info'
    Item 'SignatureKind'     $pkg.SignatureKind    'info'
    Item 'IsFramework'       $pkg.IsFramework      'info'
    Fact 'InstallLocation'   $pkg.InstallLocation
    Fact 'PFN'               $pkg.PackageFamilyName

    $container = Join-Path $env:LOCALAPPDATA ("Packages\" + $pkg.PackageFamilyName)
    Item 'Container'         $container 'info'
    Fact 'Container'         $container
}

# ---------------------------------------------------------------------------
# 2. Manifest: entry points, aliases, multi-instance
# ---------------------------------------------------------------------------

Section 'Manifest: entry points and instancing'

$aliasNames    = @()
$multiInstance = $null
$appIds        = @()

if ($pkg) {
    try {
        $mx  = (Get-AppxPackageManifest -Package $pkg.PackageFullName).Package
        $apps = @($mx.Applications.Application)
        foreach ($a in $apps) {
            $appIds += $a.Id
            Item 'Application Id' $a.Id 'info'
            foreach ($f in 'Executable','EntryPoint') {
                $val = $a.PSObject.Properties[$f]
                if ($val -and $val.Value) { Note ("{0}: {1}" -f $f, $val.Value) }
            }
        }
        Fact 'AppIds' ($appIds -join ', ')
    } catch {
        Item 'Manifest via API' "failed: $($_.Exception.Message)" 'warn'
    }

    # Raw XML is more reliable for attributes the API flattens away.
    $manifestPath = Join-Path $pkg.InstallLocation 'AppxManifest.xml'
    if (Test-Path -LiteralPath $manifestPath) {
        $raw = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction SilentlyContinue

        $aliasNames = [regex]::Matches($raw, 'appExecutionAlias[^>]*?>|<\w*:?ExecutionAlias[^>]*Alias="([^"]+)"') |
                      ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ }
        if (-not $aliasNames) {
            $aliasNames = [regex]::Matches($raw, 'Alias="([^"]+\.exe)"') |
                          ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
        }

        if ($aliasNames) {
            Item 'App execution alias(es)' ($aliasNames -join ', ') 'good'
            Note 'An alias is a real launchable exe stub. Processes started through it inherit the'
            Note 'calling shell environment - which is what makes a per-instance CODEX_HOME possible.' 'good'
        } else {
            Item 'App execution alias(es)' 'none declared' 'warn'
            Note 'Without an alias the app is activated through the shell broker, which does not'
            Note 'inherit your environment. A .cmd setting CODEX_HOME would be ignored.' 'warn'
        }
        Fact 'Aliases' ($aliasNames -join ', ')

        if ($raw -match 'SupportsMultipleInstances\s*=\s*"([^"]+)"') {
            $multiInstance = $Matches[1]
            Item 'SupportsMultipleInstances' $multiInstance $(if ($multiInstance -eq 'true') { 'good' } else { 'bad' })
        } elseif ($raw -match 'MultipleInstance') {
            $multiInstance = 'declared (see manifest)'
            Item 'SupportsMultipleInstances' $multiInstance 'good'
        } else {
            $multiInstance = 'not declared (default: single instance)'
            Item 'SupportsMultipleInstances' $multiInstance 'warn'
            Note 'Packaged apps are single-instance unless they opt in. A second activation is'
            Note 'normally redirected to the running process. An alias launch may bypass this;'
            Note 'the -Probe test settles it empirically.' 'warn'
        }
        Fact 'MultiInstance' $multiInstance
    } else {
        Item 'AppxManifest.xml' 'unreadable' 'warn'
        Note 'Run as Administrator to read the package manifest.'
    }
}

# Aliases present on disk, regardless of manifest parsing
$aliasDir = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
$aliasHits = @()
if (Test-Path -LiteralPath $aliasDir) {
    $aliasHits = @(Get-ChildItem -LiteralPath $aliasDir -Filter '*.exe' -File -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -match 'codex|chatgpt|openai' })
    if ($aliasHits) {
        Item 'Alias stubs on disk' (($aliasHits | ForEach-Object { $_.Name }) -join ', ') 'good'
        foreach ($h in $aliasHits) { Note $h.FullName }
    } else {
        Item 'Alias stubs on disk' 'none matching codex/chatgpt/openai' 'warn'
    }
}
Fact 'AliasStubs' (($aliasHits | ForEach-Object { $_.Name }) -join ', ')

# ---------------------------------------------------------------------------
# 3. The decisive clue: where does the working CLI come from?
# ---------------------------------------------------------------------------

Section 'CLI provenance (the key signal)'

$codexCmd = Get-Command codex -ErrorAction SilentlyContinue
if (-not $codexCmd) {
    Item 'codex on PATH' 'not found' 'warn'
} else {
    $src = $codexCmd.Source
    Item 'codex resolves to' $src 'info'
    Fact 'CliPath' $src

    $fromPackage = $false
    if ($src -like (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\*')) {
        $fromPackage = $true
        Item 'CLI is an app execution alias' 'YES' 'good'
        Note 'Your CLI already switches accounts via CODEX_HOME, and it is an alias from this'
        Note 'same package family. That is direct evidence the packaged binaries DO read the'
        Note 'inherited environment. Strong indicator the GUI entry point will too.' 'good'
    } elseif ($pkg -and $src -like (Join-Path $pkg.InstallLocation '*')) {
        $fromPackage = $true
        Item 'CLI lives inside the package' 'YES' 'good'
    } else {
        Item 'CLI is independent of the package' 'YES' 'info'
        Note 'The CLI is a separate install (npm/standalone). Its working CODEX_HOME switching'
        Note 'therefore says nothing about the packaged GUI. The -Probe test is required.' 'warn'
    }
    Fact 'CliFromPackage' $fromPackage

    try {
        $ver = & $src --version 2>$null
        Item 'codex --version' ($ver -join ' ') 'info'
    } catch { }
}

# ---------------------------------------------------------------------------
# 4. Is it Electron?
# ---------------------------------------------------------------------------

Section 'Runtime framework'

$isElectron = $false
if ($pkg -and (Test-Path -LiteralPath $pkg.InstallLocation)) {
    $markers = @('app.asar','resources.pak','chrome_100_percent.pak','libEGL.dll','ffmpeg.dll','icudtl.dat','snapshot_blob.bin')
    $found = @()
    foreach ($m in $markers) {
        $hit = Get-ChildItem -LiteralPath $pkg.InstallLocation -Filter $m -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if ($hit) { $found += $m }
    }
    if ($found.Count -ge 2) {
        $isElectron = $true
        Item 'Electron/Chromium markers' ($found -join ', ') 'good'
        Note '--user-data-dir is meaningful for this app.' 'good'
    } else {
        Item 'Electron/Chromium markers' $(if ($found) { $found -join ', ' } else { 'none' }) 'warn'
        Note 'Likely not Electron (or a WebView2 host). --user-data-dir may be ignored entirely,'
        Note 'which matches the absence of a Preferences file in the container.' 'warn'
    }

    $exes = @(Get-ChildItem -LiteralPath $pkg.InstallLocation -Filter '*.exe' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notmatch 'crashpad|updater|setup|uninstall' })
    if ($exes) {
        Item 'Executables in package' ($exes.Count) 'info'
        foreach ($e in ($exes | Select-Object -First 8)) { Note $e.FullName }
    }
} else {
    Item 'Package payload' 'not readable (try Administrator)' 'warn'
}
Fact 'Electron' $isElectron

# ---------------------------------------------------------------------------
# 5. Container: is any state hiding outside CODEX_HOME?
# ---------------------------------------------------------------------------

Section 'Package container state'

if ($pkg) {
    $container = Join-Path $env:LOCALAPPDATA ("Packages\" + $pkg.PackageFamilyName)
    if (Test-Path -LiteralPath $container) {
        $cSize = Get-DirSize $container
        Item 'Container size' ("{0} MB in {1} files" -f $cSize.SizeMB, $cSize.Files) 'info'

        $recent = @(Get-ChildItem -LiteralPath $container -Recurse -File -Force -ErrorAction SilentlyContinue |
                  Where-Object { $_.LastWriteTime -gt (Get-Date).AddDays(-14) } |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 12)

        if ($recent) {
            Item 'Files written in last 14 days' $recent.Count 'warn'
            Note 'The container IS in active use - migration must account for it:' 'warn'
            foreach ($f in $recent) {
                Note ("{0}  {1}" -f $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $f.FullName.Replace($container,'...'))
            }
        } else {
            Item 'Files written in last 14 days' '0' 'good'
            Note 'Container appears dormant - all live state is in CODEX_HOME. Nothing to migrate here.' 'good'
        }
        Fact 'ContainerActive' ([bool]$recent)

        # Electron profile markers inside the container
        $prefs = @(Get-ChildItem -LiteralPath $container -Filter 'Preferences' -File -Recurse -Depth 8 -ErrorAction SilentlyContinue)
        if ($prefs) {
            Item 'Electron profile in container' (($prefs | ForEach-Object { $_.DirectoryName.Replace($container,'...') }) -join '; ') 'warn'
        } else {
            Item 'Electron profile in container' 'none' 'good'
        }

        # Registry hive redirection
        $hives = @(Get-ChildItem -LiteralPath $container -Filter '*.dat' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue)
        if ($hives) { Item 'Redirected registry hives' (($hives | ForEach-Object { $_.Name }) -join ', ') 'info' }
    } else {
        Item 'Container' 'does not exist' 'good'
    }
}

# ---------------------------------------------------------------------------
# 6. CODEX_HOME inventory - what a migration would carry
# ---------------------------------------------------------------------------

Section 'CODEX_HOME inventory'

foreach ($pair in @(@{L='Source'; P=$SourceHome}, @{L='Target'; P=$TargetHome})) {
    $p = $pair.P
    if (-not (Test-Path -LiteralPath $p)) {
        Item ("{0} ({1})" -f $pair.L, (Split-Path -Leaf $p)) 'does not exist' 'warn'
        continue
    }
    $s = Get-DirSize $p
    $auth = Test-Path -LiteralPath (Join-Path $p 'auth.json')
    Item ("{0} ({1})" -f $pair.L, (Split-Path -Leaf $p)) `
         ("{0} MB, {1} files, auth.json: {2}" -f $s.SizeMB, $s.Files, $(if ($auth) { 'yes' } else { 'NO' })) `
         $(if ($auth) { 'good' } else { 'warn' })
}

if (Test-Path -LiteralPath $SourceHome) {
    Add-Line ''
    Write-Host ''
    Write-Host '  Source breakdown (largest first):' -ForegroundColor White

    $rows = @(Get-ChildItem -LiteralPath $SourceHome -Directory -Force -ErrorAction SilentlyContinue |
            ForEach-Object {
                $d = Get-DirSize $_.FullName
                [pscustomobject]@{ Name = $_.Name; SizeMB = $d.SizeMB; Files = $d.Files }
            } | Sort-Object SizeMB -Descending | Select-Object -First 12)

    foreach ($r in $rows) {
        Write-Host ("      {0,-28} {1,8} MB  {2,6} files" -f $r.Name, $r.SizeMB, $r.Files) -ForegroundColor Gray
        Add-Line ("  - ``{0}`` - {1} MB, {2} files" -f $r.Name, $r.SizeMB, $r.Files)
    }

    # Migration hazards
    Write-Host ''
    Write-Host '  Migration hazards:' -ForegroundColor White
    Add-Line ''
    Add-Line '### Migration hazards'
    Add-Line ''

    $wal = @(Get-ChildItem -LiteralPath $SourceHome -Filter '*-wal' -File -Force -ErrorAction SilentlyContinue)
    $shm = @(Get-ChildItem -LiteralPath $SourceHome -Filter '*-shm' -File -Force -ErrorAction SilentlyContinue)
    if ($wal -or $shm) {
        Item 'Live SQLite WAL/SHM files' (($wal.Count + $shm.Count)) 'warn'
        Note 'Copy only with the app fully closed, and exclude *-wal / *-shm so the copy reads'
        Note 'from checkpointed .sqlite files rather than stale journals.' 'warn'
    } else {
        Item 'Live SQLite WAL/SHM files' '0' 'good'
    }

    $locks = @(Get-ChildItem -LiteralPath $SourceHome -Filter '*lock*' -Force -Recurse -Depth 1 -ErrorAction SilentlyContinue)
    if ($locks) { Item 'Lock files/dirs' (($locks | ForEach-Object { $_.Name }) -join ', ') 'warn' }

    $tmps = @(Get-ChildItem -LiteralPath $SourceHome -Filter '*.tmp-*' -File -Force -ErrorAction SilentlyContinue)
    if ($tmps) {
        Item 'Orphaned .tmp-* files' $tmps.Count 'warn'
        Note 'Safe to exclude from the copy.'
    }

    foreach ($f in 'installation_id','cap_sid','.codex-global-state.json','version.json') {
        $fp = Join-Path $SourceHome $f
        if (Test-Path -LiteralPath $fp) {
            Item ("Machine/install-scoped: {0}" -f $f) 'present' 'warn'
        }
    }
    Note 'installation_id and cap_sid identify this install. Copying them gives two profiles the'
    Note 'same identity, which can confuse telemetry, sandbox capability grants and update logic.'
    Note 'Prefer excluding them and letting the new profile generate its own.' 'warn'

    foreach ($d in 'plugins','skills','rules','memories','sessions','archived_sessions') {
        $dp = Join-Path $SourceHome $d
        if (Test-Path -LiteralPath $dp) {
            $ds = Get-DirSize $dp
            Item ("Carries over: {0}" -f $d) ("{0} MB, {1} files" -f $ds.SizeMB, $ds.Files) 'good'
        }
    }

    $free = (Get-PSDrive -Name ($SourceHome.Substring(0,1))).Free / 1GB
    $srcS = Get-DirSize $SourceHome
    Item 'Free space on drive' ("{0} GB (need ~{1} MB)" -f [math]::Round($free,1), $srcS.SizeMB) `
         $(if ($free * 1024 -gt $srcS.SizeMB * 2) { 'good' } else { 'warn' })
}

# ---------------------------------------------------------------------------
# 7. Environment and running processes
# ---------------------------------------------------------------------------

Section 'Environment and running processes'

Item 'CODEX_HOME (this shell)' $env:CODEX_HOME 'info'
foreach ($scope in 'User','Machine') {
    $v = [Environment]::GetEnvironmentVariable('CODEX_HOME', $scope)
    Item ("CODEX_HOME ({0} scope)" -f $scope) $v $(if ($v) { 'warn' } else { 'good' })
    if ($v) { Note 'A persistent value overrides your per-shell launcher functions.' 'warn' }
}
Fact 'PersistentCodexHome' ([Environment]::GetEnvironmentVariable('CODEX_HOME','User'))

$procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Codex|ChatGPT' })
if ($procs) {
    Item 'Codex processes running' $procs.Count 'warn'
    foreach ($p in $procs) {
        $cmd = $null
        try { $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction SilentlyContinue).CommandLine } catch { }
        Note ("PID {0}  {1}" -f $p.Id, $p.Path)
        if ($cmd) { Note ("  cmdline: {0}" -f $cmd) }
        if ($cmd -match '--user-data-dir') { Note '  --user-data-dir IS in use' 'good' }
    }
    Note 'Close the app before copying data or running -Probe.' 'warn'
} else {
    Item 'Codex processes running' '0' 'good'
}
Fact 'AppRunning' ([bool]$procs)

# ---------------------------------------------------------------------------
# 8. Live probes (opt-in)
# ---------------------------------------------------------------------------

$probeResult = 'not run'

if ($Probe) {
    Section 'Live probes'

    if ($procs) {
        Item 'Probe' 'skipped - app is running' 'bad'
        Note 'Close all Codex windows (including the tray) and re-run with -Probe.'
        $probeResult = 'skipped (app running)'
    } else {
        $saved   = [Environment]::GetEnvironmentVariable('CODEX_HOME','User')
        $testDir = Join-Path $env:USERPROFILE '.codex-probe'

        try {
            Write-Host ''
            Write-Host '  Probe A: does the packaged app honour a User-scope CODEX_HOME?' -ForegroundColor White
            New-Item -ItemType Directory -Force -Path $testDir | Out-Null
            $before = @(Get-ChildItem -LiteralPath $testDir -Force -Recurse -ErrorAction SilentlyContinue).Count
            [Environment]::SetEnvironmentVariable('CODEX_HOME', $testDir, 'User')

            $appId  = if (@($appIds).Count -gt 0) { @($appIds)[0] } else { $null }
            if ($pkg -and $appId) {
                $target = "shell:AppsFolder\{0}!{1}" -f $pkg.PackageFamilyName, $appId
                Note ("launching {0}" -f $target)
                Start-Process 'explorer.exe' -ArgumentList $target
                Write-Host '      waiting 25s for the app to initialise...' -ForegroundColor DarkGray
                Start-Sleep -Seconds 25

                $after = @(Get-ChildItem -LiteralPath $testDir -Force -Recurse -ErrorAction SilentlyContinue).Count
                if ($after -gt $before) {
                    Item 'Probe A result' 'HONOURS User-scope CODEX_HOME' 'good'
                    Note ("{0} item(s) created in {1}" -f ($after - $before), $testDir) 'good'
                    $probeResult = 'honours User-scope CODEX_HOME'
                } else {
                    Item 'Probe A result' 'IGNORES User-scope CODEX_HOME' 'bad'
                    Note 'The app is pinned to its default state directory.' 'bad'
                    $probeResult = 'ignores CODEX_HOME'
                }
            } else {
                Item 'Probe A' 'cannot determine Application Id' 'warn'
            }
        }
        finally {
            [Environment]::SetEnvironmentVariable('CODEX_HOME', $saved, 'User')
            Item 'User-scope CODEX_HOME restored to' $(if ($saved) { $saved } else { '(unset)' }) 'good'
            Remove-Item -LiteralPath $testDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        if ($aliasHits) {
            Write-Host ''
            Write-Host '  Probe B: alias launch with a per-process CODEX_HOME' -ForegroundColor White
            Note 'Close the app, then run these three lines manually and watch which account appears:' 'info'
            foreach ($h in $aliasHits) {
                Note ('  $env:CODEX_HOME = "{0}"' -f $TargetHome)
                Note ('  & "{0}"' -f $h.FullName)
            }
            Note 'If a SECOND window opens while the first is running, side-by-side is possible.' 'info'
        }
    }
}
Fact 'ProbeResult' $probeResult

# ---------------------------------------------------------------------------
# 9. Verdict
# ---------------------------------------------------------------------------

Section 'Verdict'

$canMigrateData = (Test-Path -LiteralPath $SourceHome)
$sideBySide     = 'unknown'
$reasons        = @()

if (-not $pkg) {
    $sideBySide = 'likely YES (unpackaged install)'
    $reasons += 'No MSIX package detected, so the standard portable-copy + --user-data-dir approach applies.'
} else {
    if ($multiInstance -like '*true*' -or $multiInstance -like 'declared*') {
        $reasons += 'Package declares multi-instance support.'
    } else {
        $reasons += 'Package does not declare multi-instance support, so a second activation is normally redirected to the running process.'
    }
    if ($aliasHits) { $reasons += 'An app execution alias exists, so an environment-inheriting launch path is available.' }
    else            { $reasons += 'No app execution alias found, so shell activation will not inherit CODEX_HOME from a calling shell.' }
    $reasons += 'For a full-trust package, Invoke-CommandInDesktopPackage can still launch the exe with arguments; set CODEX_HOME via cmd.exe INSIDE the package, since the cmdlet does not propagate the caller environment.'
    $reasons += "Electron's single-instance lock is keyed to --user-data-dir, so a distinct user-data directory permits a genuinely separate window even without SupportsMultipleInstances."
    if (-not $isElectron) { $reasons += 'No Electron markers found, so --user-data-dir is probably a no-op.' }

    if ($probeResult -eq 'honours User-scope CODEX_HOME') {
        $sideBySide = 'SWITCHING yes, SIMULTANEOUS unlikely'
    } elseif ($probeResult -eq 'ignores CODEX_HOME') {
        $sideBySide = 'NO for the packaged app'
    } elseif ($isElectron) {
        $sideBySide = 'likely YES via Invoke-CommandInDesktopPackage - run with -Probe to confirm'
    } else {
        $sideBySide = 'unclear - run with -Probe to confirm'
    }
}

Item 'Data migration feasible' $(if ($canMigrateData) { 'YES' } else { 'source not found' }) $(if ($canMigrateData) { 'good' } else { 'bad' })
Item 'Side-by-side desktop apps' $sideBySide $(if ($sideBySide -like '*YES*') { 'good' } elseif ($sideBySide -like 'NO*') { 'bad' } else { 'warn' })

Write-Host ''
Add-Line ''
Add-Line '### Reasoning'
Add-Line ''
foreach ($r in $reasons) {
    Write-Host ("      - {0}" -f $r) -ForegroundColor Gray
    Add-Line ("- {0}" -f $r)
}

Write-Host ''
Write-Host '  Suggested copy command (app closed):' -ForegroundColor White
$cmdText = @"
robocopy "$SourceHome" "$TargetHome" /E /R:1 /W:1 /NFL /NDL /NJH /NJS ``
  /XF "*-wal" "*-shm" "*.tmp-*" "installation_id" "cap_sid" ``
  /XD tmp .tmp cache TempState node_repl process_manager thread-writer-locks
"@
Write-Host $cmdText -ForegroundColor DarkGray
Add-Line ''
Add-Line '### Suggested copy command'
Add-Line ''
Add-Line '```powershell'
Add-Line $cmdText
Add-Line '```'

Add-Line ''
Add-Line '### Fact summary'
Add-Line ''
Add-Line '| Key | Value |'
Add-Line '|---|---|'
foreach ($k in $Script:Facts.Keys) {
    Add-Line ("| {0} | {1} |" -f $k, $(if ($null -eq $Script:Facts[$k] -or "$($Script:Facts[$k])" -eq '') { '(none)' } else { $Script:Facts[$k] }))
}

Set-Content -LiteralPath $ReportPath -Value ($Script:Report -join "`r`n") -Encoding UTF8

Write-Host ''
Write-Host "  Report written: $ReportPath" -ForegroundColor Green
Write-Host ''
if (-not $Probe) {
    Write-Host '  Re-run with -Probe (app closed) to settle the CODEX_HOME question empirically.' -ForegroundColor Yellow
    Write-Host ''
}
