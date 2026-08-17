<#
.SYNOPSIS
    Move Codex profile data from one CODEX_HOME to another, preserving the destination's
    credentials and leaving the source usable as a separate account.

.DESCRIPTION
    Built for this specific situation:

      Source  ~/.codex          - long-standing profile: work history, plugins, skills,
                                  memories, sessions. Its auth.json is now a DIFFERENT
                                  (personal) account.
      Target  ~/.codex-work   - freshly created profile already signed in to the work
                                  account. Its auth.json must be preserved.

    So this is a selective move, not a mirror. Three categories:

      MOVE      account history and tooling that belongs with the work profile
      NEVER     credentials and install identity (auth.json, installation_id, cap_sid)
      SKIP      regenerable caches, sandboxes, logs, locks, journals

    Runs as a dry run by default. Nothing is written without -Execute.
    -PruneSource then quarantines the moved data out of the source (by rename, never
    delete) so the source becomes a clean profile for the other account.

.PARAMETER Source
    Source CODEX_HOME. Default: %USERPROFILE%\.codex

.PARAMETER Target
    Target CODEX_HOME. Default: %USERPROFILE%\.codex-work

.PARAMETER Execute
    Actually perform the copy. Without this, everything is reported and nothing changes.

.PARAMETER PruneSource
    After a verified copy, move the migrated items out of the source into a quarantine
    directory. Requires -Execute. Reversible.

.PARAMETER SkipBackup
    Do not back up the target first. Not recommended.

.EXAMPLE
    .\Codex-Migrate-Profile.ps1
    Dry run: shows exactly what would move, what would be preserved, and sizes.

.EXAMPLE
    .\Codex-Migrate-Profile.ps1 -Execute

.EXAMPLE
    .\Codex-Migrate-Profile.ps1 -Execute -PruneSource

.NOTES
    Close the Codex desktop app AND all Codex CLI sessions first. SQLite databases are
    copied, and copying them mid-write produces corruption.
#>

[CmdletBinding()]
param(
    [string]$Source = (Join-Path $env:USERPROFILE '.codex'),
    [string]$Target = (Join-Path $env:USERPROFILE '.codex-work'),
    [switch]$Execute,
    [switch]$PruneSource,
    [switch]$SkipBackup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# What moves, what never moves, what gets skipped
# ---------------------------------------------------------------------------

# Directories carrying account history / tooling.
$MoveDirs = @(
    'sessions'              # conversation transcripts
    'archived_sessions'
    'memories'              # persistent memory store
    'plugins'
    'skills'
    'rules'
    'attachments'
    'visualizations'
    'vendor_imports'
    'computer-use'
    'dictation-history'
    'ambient-suggestions'
    'pets'
    'sqlite'
)

# Files carrying account history / configuration.
$MoveFiles = @(
    'config.toml'
    'AGENTS.md'
    'keybindings.json'
    'history.jsonl'
    'session_index.jsonl'
    'transcription-history.jsonl'
    'realtime-voice-continuity.json'
    'chrome-native-hosts-v2.json'
    '.codex-global-state.json'
)

# SQLite databases: copied only as the main file, never the -wal/-shm journals.
$MoveSqlite = @(
    'goals_1.sqlite'
    'logs_2.sqlite'
    'memories_1.sqlite'
    'queue_1.sqlite'
    'state_5.sqlite'
)

# Never copied. Credentials and per-install identity.
$NeverCopy = @(
    'auth.json'             # source's is the OTHER account; target's must survive
    'installation_id'
    'cap_sid'
    'version.json'
    '.sandbox-secrets'
)

# Regenerable or machine-local. Not worth moving.
$SkipItems = @(
    '.tmp'; 'tmp'; 'cache'; 'log'; 'logs'
    '.sandbox'; '.sandbox-bin'
    'process_manager'; 'thread-writer-locks'; 'node_repl'
    'skills - Copy'         # stale duplicate
    'models_cache.json'
    '.app-server-state-reconciled-v1'
    '.personality_migration'; '.sandbox_migration'
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-Rule  { param([int]$W=70) Write-Host ('  ' + ('-' * $W)) -ForegroundColor DarkGray }
function Info  { param([string]$m) Write-Host "  [i] $m" -ForegroundColor Gray }
function Good  { param([string]$m) Write-Host "  [+] $m" -ForegroundColor Green }
function Warn2 { param([string]$m) Write-Host "  [!] $m" -ForegroundColor Yellow }
function Bad   { param([string]$m) Write-Host "  [x] $m" -ForegroundColor Red }
function Step  { param([string]$m) Write-Host "  --> $m" -ForegroundColor DarkCyan }

function Section {
    param([string]$Title)
    Write-Host ''
    Write-Host "  == $Title " -NoNewline -ForegroundColor Cyan
    Write-Host ('=' * [Math]::Max(4, 68 - $Title.Length)) -ForegroundColor DarkCyan
}

function Get-Size {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Files=0; SizeMB=0 } }
    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)
    $bytes = [int64]0
    if ($files.Count -gt 0) {
        $m = $files | Measure-Object -Property Length -Sum
        if ($m -and $null -ne $m.Sum) { $bytes = [int64]$m.Sum }
    }
    [pscustomobject]@{ Files = $files.Count; SizeMB = [math]::Round($bytes / 1MB, 1) }
}

function Invoke-Mirror {
    param([string]$From, [string]$To)
    $rcArgs = @($From, $To, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP',
                '/XF', '*-wal', '*-shm', '*.tmp-*', '*.lock')
    & robocopy @rcArgs | Out-Null
    $code = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    if ($code -ge 8) { throw "robocopy failed (exit $code): $From -> $To" }
}

function Get-Fingerprint {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '(absent)' }
    $i = Get-Item -LiteralPath $Path -Force
    $h = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.Substring(0,12)
    "{0} bytes, modified {1}, sha256:{2}" -f $i.Length, $i.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $h
}

# ---------------------------------------------------------------------------
# Banner
# ---------------------------------------------------------------------------

Clear-Host
Write-Host ''
Write-Host '  +----------------------------------------------------------------------+' -ForegroundColor DarkCyan
Write-Host '  |  Codex profile migration - selective move, credentials preserved     |' -ForegroundColor Cyan
Write-Host '  +----------------------------------------------------------------------+' -ForegroundColor DarkCyan
Write-Host ''
Info ("Source : {0}" -f $Source)
Info ("Target : {0}" -f $Target)
Info ("Mode   : {0}" -f $(if ($Execute) { 'EXECUTE' } else { 'DRY RUN (no changes)' }))
if ($PruneSource -and -not $Execute) { Warn2 '-PruneSource ignored without -Execute.' }

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

Section 'Preflight'

$fail = $false

foreach ($p in @(@{L='Source'; P=$Source}, @{L='Target'; P=$Target})) {
    if (Test-Path -LiteralPath $p.P) {
        $s = Get-Size $p.P
        Good ("{0} exists: {1} MB, {2} files" -f $p.L, $s.SizeMB, $s.Files)
    } else {
        Bad ("{0} does not exist: {1}" -f $p.L, $p.P); $fail = $true
    }
}

$procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Codex|ChatGPT|node' } |
           Where-Object { $_.Name -notmatch '^node$' -or $_.Path -match 'codex' })
if ($procs.Count -gt 0) {
    Bad ("{0} Codex-related process(es) running. Close the desktop app and all CLI sessions." -f $procs.Count)
    foreach ($x in $procs | Select-Object -First 6) { Info ("PID {0}  {1}" -f $x.Id, $x.Path) }
    if ($Execute) { $fail = $true } else { Warn2 'Dry run continues, but -Execute will refuse.' }
} else {
    Good 'No Codex processes running.'
}

# Credentials: the whole point of the exercise
Write-Host ''
Info 'auth.json fingerprints (these must remain DIFFERENT):'
Write-Host ("      source : {0}" -f (Get-Fingerprint (Join-Path $Source 'auth.json'))) -ForegroundColor DarkGray
Write-Host ("      target : {0}" -f (Get-Fingerprint (Join-Path $Target 'auth.json'))) -ForegroundColor DarkGray

$srcAuth = Join-Path $Source 'auth.json'
$tgtAuth = Join-Path $Target 'auth.json'
if (-not (Test-Path -LiteralPath $tgtAuth)) {
    Bad 'Target has no auth.json. Sign the target account in before migrating.'
    $fail = $true
} else {
    if ((Test-Path -LiteralPath $srcAuth) -and
        ((Get-FileHash $srcAuth).Hash -eq (Get-FileHash $tgtAuth).Hash)) {
        Warn2 'Source and target auth.json are IDENTICAL - both profiles are on the same account.'
        Warn2 'Migration will still work, but check you signed the two accounts in separately.'
    } else {
        Good 'Target auth.json is distinct from the source. It will not be touched.'
    }
}

$drive = (Get-PSDrive -Name $Target.Substring(0,1))
$freeGB = [math]::Round($drive.Free / 1GB, 1)
Info ("Free space on {0}: {1} GB" -f $drive.Name, $freeGB)

if ($fail) { Write-Host ''; Bad 'Preflight failed. Nothing was changed.'; return }

# ---------------------------------------------------------------------------
# Plan
# ---------------------------------------------------------------------------

Section 'Migration plan'

$plan       = [System.Collections.Generic.List[object]]::new()
$totalMB    = 0.0
$totalFiles = 0

foreach ($d in $MoveDirs) {
    $sp = Join-Path $Source $d
    if (-not (Test-Path -LiteralPath $sp)) { continue }
    $s  = Get-Size $sp
    $tp = Join-Path $Target $d
    $plan.Add([pscustomobject]@{
        Kind = 'dir'; Name = $d; SizeMB = $s.SizeMB; Files = $s.Files
        From = $sp; To = $tp; TargetExists = (Test-Path -LiteralPath $tp)
    })
    $totalMB += $s.SizeMB; $totalFiles += $s.Files
}

foreach ($f in ($MoveFiles + $MoveSqlite)) {
    $sp = Join-Path $Source $f
    if (-not (Test-Path -LiteralPath $sp)) { continue }
    $i  = Get-Item -LiteralPath $sp -Force
    $mb = [math]::Round($i.Length / 1MB, 2)
    $tp = Join-Path $Target $f
    $plan.Add([pscustomobject]@{
        Kind = 'file'; Name = $f; SizeMB = $mb; Files = 1
        From = $sp; To = $tp; TargetExists = (Test-Path -LiteralPath $tp)
    })
    $totalMB += $mb; $totalFiles += 1
}

Write-Host ''
Write-Host ('  {0,-32} {1,10} {2,8}  {3}' -f 'ITEM','SIZE MB','FILES','TARGET') -ForegroundColor DarkGray
foreach ($p in ($plan | Sort-Object SizeMB -Descending)) {
    $note = if ($p.TargetExists) { 'exists -> merged/overwritten' } else { 'new' }
    $col  = if ($p.TargetExists) { 'Yellow' } else { 'Gray' }
    Write-Host ('  {0,-32} {1,10} {2,8}  {3}' -f $p.Name, $p.SizeMB, $p.Files, $note) -ForegroundColor $col
}
Write-Host ''
Good ("Total to move: {0} MB across {1} files, {2} items" -f [math]::Round($totalMB,1), $totalFiles, $plan.Count)

Write-Host ''
Write-Host '  NEVER copied (credentials / install identity):' -ForegroundColor White
foreach ($n in $NeverCopy) {
    if (Test-Path -LiteralPath (Join-Path $Source $n)) { Write-Host ("      {0}" -f $n) -ForegroundColor Green }
}

Write-Host ''
Write-Host '  Skipped (regenerable / machine-local):' -ForegroundColor White
$skipMB = 0.0
foreach ($n in $SkipItems) {
    $sp = Join-Path $Source $n
    if (Test-Path -LiteralPath $sp) {
        $s = Get-Size $sp
        $skipMB += $s.SizeMB
        Write-Host ("      {0,-34} {1,8} MB" -f $n, $s.SizeMB) -ForegroundColor DarkGray
    }
}
Info ("Skipping {0} MB of regenerable data." -f [math]::Round($skipMB,1))

# Anything unaccounted for?
$known = $MoveDirs + $MoveFiles + $MoveSqlite + $NeverCopy + $SkipItems
$unknown = Get-ChildItem -LiteralPath $Source -Force -ErrorAction SilentlyContinue |
           Where-Object {
               $known -notcontains $_.Name -and
               $_.Name -notmatch '(-wal|-shm)$' -and
               $_.Name -notmatch '\.tmp-' -and
               $_.Name -notmatch '\.lock$' -and
               $_.Name -notmatch '^sandbox.*\.log$' -and
               $_.Name -notmatch '\.bak$'
           }
if ($unknown) {
    Write-Host ''
    Warn2 'Not classified by this script - review and move by hand if needed:'
    foreach ($u in $unknown) { Write-Host ("      {0}" -f $u.Name) -ForegroundColor Yellow }
}

if (-not $Execute) {
    Write-Host ''
    Write-Rule
    Warn2 'DRY RUN - nothing was changed.'
    Info  'Re-run with -Execute to perform the migration.'
    Info  'Add -PruneSource to also quarantine the moved data out of the source afterwards.'
    Write-Host ''
    return
}

# ---------------------------------------------------------------------------
# Confirm
# ---------------------------------------------------------------------------

Section 'Confirm'
Write-Host ''
Warn2 ("This will write {0} MB into {1}" -f [math]::Round($totalMB,1), $Target)
if ($PruneSource) { Warn2 'and then quarantine those items out of the source.' }
Write-Host ''
Write-Host '  Type MIGRATE to proceed: ' -NoNewline -ForegroundColor Yellow
if ((Read-Host) -ne 'MIGRATE') { Bad 'Cancelled. Nothing changed.'; return }

# ---------------------------------------------------------------------------
# Backup
# ---------------------------------------------------------------------------

$stamp     = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupRoot = Join-Path $env:USERPROFILE '.codex-backups'
$authVault  = Join-Path $backupRoot ("auth-vault__{0}" -f $stamp)

Section 'Backup'

New-Item -ItemType Directory -Force -Path $authVault | Out-Null
Copy-Item -LiteralPath $tgtAuth -Destination (Join-Path $authVault 'target-auth.json') -Force
if (Test-Path -LiteralPath $srcAuth) {
    Copy-Item -LiteralPath $srcAuth -Destination (Join-Path $authVault 'source-auth.json') -Force
}
foreach ($f in 'config.toml','.codex-global-state.json') {
    $tp = Join-Path $Target $f
    if (Test-Path -LiteralPath $tp) {
        Copy-Item -LiteralPath $tp -Destination (Join-Path $authVault ("target-$f")) -Force
    }
}
Good ("Credentials and target config vaulted: {0}" -f $authVault)

if (-not $SkipBackup) {
    $tgtBackup = Join-Path $backupRoot ("{0}__{1}__pre-migrate" -f (Split-Path -Leaf $Target), $stamp)
    Step ("Backing up target -> {0}" -f $tgtBackup)
    New-Item -ItemType Directory -Force -Path $tgtBackup | Out-Null
    Invoke-Mirror -From $Target -To $tgtBackup
    Good 'Target backed up.'
} else {
    Warn2 'Target backup skipped (-SkipBackup).'
}

# ---------------------------------------------------------------------------
# Copy
# ---------------------------------------------------------------------------

Section 'Copy'

$copied = [System.Collections.Generic.List[object]]::new()
$failed = [System.Collections.Generic.List[string]]::new()

foreach ($p in $plan) {
    try {
        if ($p.Kind -eq 'dir') {
            Step ("dir  {0}  ({1} MB)" -f $p.Name, $p.SizeMB)
            New-Item -ItemType Directory -Force -Path $p.To | Out-Null
            Invoke-Mirror -From $p.From -To $p.To
        } else {
            Step ("file {0}" -f $p.Name)
            Copy-Item -LiteralPath $p.From -Destination $p.To -Force
        }
        $copied.Add($p)
    } catch {
        Bad ("{0}: {1}" -f $p.Name, $_.Exception.Message)
        $failed.Add($p.Name)
    }
}

Write-Host ''
Good ("Copied {0} of {1} items." -f $copied.Count, $plan.Count)
if ($failed.Count -gt 0) { Bad ("Failed: {0}" -f ($failed -join ', ')) }

# ---------------------------------------------------------------------------
# Verify
# ---------------------------------------------------------------------------

Section 'Verify'

$vaultAuth   = Join-Path $authVault 'target-auth.json'
$authIntact  = (Get-FileHash $tgtAuth).Hash -eq (Get-FileHash $vaultAuth).Hash
if ($authIntact) {
    Good 'Target auth.json unchanged - the work account login is intact.'
} else {
    Bad 'Target auth.json CHANGED. Restoring from the vault.'
    Copy-Item -LiteralPath $vaultAuth -Destination $tgtAuth -Force
    Good 'Restored.'
}

$ok = $true
foreach ($p in $copied) {
    if ($p.Kind -eq 'dir') {
        $sSrc = Get-Size $p.From
        $sDst = Get-Size $p.To
        if ($sDst.Files -lt $sSrc.Files) {
            Warn2 ("{0}: target has {1} files vs source {2} (journals/locks excluded, some gap is normal)" -f $p.Name, $sDst.Files, $sSrc.Files)
        }
    } elseif (-not (Test-Path -LiteralPath $p.To)) {
        Bad ("{0} missing at target" -f $p.Name); $ok = $false
    }
}

$tSize = Get-Size $Target
Good ("Target now: {0} MB, {1} files" -f $tSize.SizeMB, $tSize.Files)
foreach ($f in 'auth.json','config.toml','history.jsonl') {
    $e = Test-Path -LiteralPath (Join-Path $Target $f)
    if ($e) { Good ("present: {0}" -f $f) } else { Warn2 ("absent: {0}" -f $f) }
}

if ($failed.Count -gt 0 -or -not $ok) {
    Write-Host ''
    Bad 'Copy had problems - NOT pruning the source. Investigate before retrying.'
    Info ("Target backup: {0}" -f $backupRoot)
    return
}

# ---------------------------------------------------------------------------
# Prune source (rename into quarantine, never delete)
# ---------------------------------------------------------------------------

if ($PruneSource) {
    Section 'Prune source'

    $quarantine = Join-Path $Source ("_migrated-to-{0}__{1}" -f (Split-Path -Leaf $Target), $stamp)
    Warn2 'The source keeps its own auth.json and identity files - credentials are never'
    Warn2 'copied or pruned, so BOTH profiles keep whatever login they already had.'
    Warn2 'If both profiles show the same account afterwards, that is a login question,'
    Warn2 'not a migration failure: sign the other account in to the source separately.'
    Warn2 ("Moved items go to: {0}" -f $quarantine)
    Write-Host ''
    Write-Host '  Type PRUNE to proceed: ' -NoNewline -ForegroundColor Yellow
    if ((Read-Host) -ne 'PRUNE') {
        Warn2 'Prune skipped. Source left fully intact.'
    } else {
        New-Item -ItemType Directory -Force -Path $quarantine | Out-Null
        $moved = 0
        foreach ($p in $copied) {
            try {
                Move-Item -LiteralPath $p.From -Destination (Join-Path $quarantine $p.Name) -Force
                $moved++
            } catch {
                Warn2 ("could not move {0}: {1}" -f $p.Name, $_.Exception.Message)
            }
        }
        Good ("Quarantined {0} item(s)." -f $moved)
        Info 'The source is now a clean profile for its own account.'
        Info ("To undo, move items back out of: {0}" -f $quarantine)
        Warn2 'Delete the quarantine folder only once you have confirmed both profiles work.'
    }
}

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

Write-Host ''
Write-Rule
Good 'Migration complete.'
Write-Host ''
Info 'Next steps:'
Write-Host ('    1. Launch the target profile and confirm the account, history and plugins.') -ForegroundColor Gray
Write-Host ('       codex-work        (CLI)   or the desktop shortcut') -ForegroundColor Gray
Write-Host ('    2. Launch the source profile and confirm it is on the other account.') -ForegroundColor Gray
Write-Host ('    3. Keep backups until both are verified:') -ForegroundColor Gray
Write-Host ("       {0}" -f $backupRoot) -ForegroundColor DarkGray
Write-Host ''
