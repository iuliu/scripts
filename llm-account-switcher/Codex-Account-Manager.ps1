<#
.SYNOPSIS
    Manage multiple, fully isolated OpenAI Codex CLI accounts on one Windows user profile.

.DESCRIPTION
    Codex CLI keeps every piece of persistent state under CODEX_HOME (default ~/.codex):
    config.toml, auth.json, history.jsonl, sessions, logs, skills, installed plugins and
    the local state database. Pointing CODEX_HOME at a per-account directory therefore
    isolates the account completely.

    Each account here gets %USERPROFILE%\.codex-<name>. Nothing is shared between accounts.

    A launcher function `codex-<name>` is written into your PowerShell profile inside a
    delimited managed block, so add / rename / remove operations are surgical and never
    touch the rest of your profile.

    Your $PROFILE is copied to a timestamped .bak file before EVERY modification.

.NOTES
    Author : generated for Iuliu
    Run    : powershell -ExecutionPolicy Bypass -File .\Codex-Account-Manager.ps1
    Admin  : not required
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

$Script:AccountPrefix  = '.codex-'
$Script:HomeDir        = $env:USERPROFILE
$Script:BackupRoot     = Join-Path $Script:HomeDir '.codex-backups'
$Script:ProfilePath    = $PROFILE            # CurrentUserCurrentHost
$Script:HelperTag      = '__helper__'
$Script:NameRegex      = '^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$'

# Reserved: the default ~/.codex directory is never managed by this script.
$Script:ReservedNames  = @('backups')

# ---------------------------------------------------------------------------
# UI primitives
# ---------------------------------------------------------------------------

function Write-Rule {
    param([int]$Width = 68, [string]$Char = '-')
    Write-Host ('  ' + ($Char * $Width)) -ForegroundColor DarkGray
}

function Write-Banner {
    param([string]$Title, [string]$Subtitle = '')
    Write-Host ''
    Write-Host '  +--------------------------------------------------------------------+' -ForegroundColor DarkCyan
    Write-Host ('  | {0,-66} |' -f $Title)                                                 -ForegroundColor Cyan
    if ($Subtitle) {
        Write-Host ('  | {0,-66} |' -f $Subtitle)                                          -ForegroundColor DarkGray
    }
    Write-Host '  +--------------------------------------------------------------------+' -ForegroundColor DarkCyan
    Write-Host ''
}

function Write-Info  { param([string]$m) Write-Host "  [i] $m" -ForegroundColor Gray }
function Write-Good  { param([string]$m) Write-Host "  [+] $m" -ForegroundColor Green }
function Write-Warn2 { param([string]$m) Write-Host "  [!] $m" -ForegroundColor Yellow }
function Write-Bad   { param([string]$m) Write-Host "  [x] $m" -ForegroundColor Red }
function Write-Step  { param([string]$m) Write-Host "  --> $m" -ForegroundColor DarkCyan }

function Show-Menu {
    <#
        Numbered TUI menu. Returns the zero-based index of the chosen item,
        or -1 if the user chose to go back / cancel.
        $Items is an array of hashtables: @{ Label = '...'; Hint = '...' }
    #>
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][array]$Items,
        [string]$Subtitle   = '',
        [string]$BackLabel  = 'Back'
    )

    while ($true) {
        Clear-Host
        Write-Banner -Title $Title -Subtitle $Subtitle

        for ($i = 0; $i -lt $Items.Count; $i++) {
            $item  = $Items[$i]
            $label = $item.Label
            Write-Host ('   {0,2}) ' -f ($i + 1)) -NoNewline -ForegroundColor Yellow
            Write-Host $label -ForegroundColor White
            if ($item.ContainsKey('Hint') -and $item.Hint) {
                Write-Host ('       {0}' -f $item.Hint) -ForegroundColor DarkGray
            }
        }

        Write-Host ''
        Write-Host '    0) ' -NoNewline -ForegroundColor Yellow
        Write-Host $BackLabel -ForegroundColor DarkGray
        Write-Host ''
        Write-Rule

        $raw = Read-Host '  Select'
        if ($raw -match '^\s*0\s*$' -or $raw -eq '') { return -1 }
        if ($raw -match '^\s*\d+\s*$') {
            $n = [int]$raw
            if ($n -ge 1 -and $n -le $Items.Count) { return ($n - 1) }
        }
        Write-Bad 'Invalid selection.'
        Start-Sleep -Milliseconds 900
    }
}

function Confirm-Action {
    param([Parameter(Mandatory)][string]$Message, [switch]$DefaultYes)
    $suffix = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    Write-Host ''
    Write-Host "  $Message $suffix " -NoNewline -ForegroundColor Yellow
    $a = Read-Host
    if ($a -eq '') { return [bool]$DefaultYes }
    return ($a -match '^[Yy]')
}

function Pause-Screen {
    Write-Host ''
    Write-Host '  Press Enter to continue...' -NoNewline -ForegroundColor DarkGray
    [void](Read-Host)
}

# ---------------------------------------------------------------------------
# Account discovery
# ---------------------------------------------------------------------------

function Get-DirSizeMB {
    <# Strict-mode-safe: Measure-Object returns nothing for an empty pipeline. #>
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { return 0 }
    $m = $files | Measure-Object -Property Length -Sum
    if (-not $m -or $null -eq $m.Sum) { return 0 }
    return [math]::Round([int64]$m.Sum / 1MB, 1)
}

function Get-AccountDir {
    param([Parameter(Mandatory)][string]$Name)
    Join-Path $Script:HomeDir ($Script:AccountPrefix + $Name)
}

function Get-Accounts {
    <# Returns objects: Name, Path, SizeMB, HasCreds, LastWrite #>
    if (-not (Test-Path $Script:HomeDir)) { return @() }

    Get-ChildItem -LiteralPath $Script:HomeDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like ($Script:AccountPrefix + '*') } |
        ForEach-Object {
            $name = $_.Name.Substring($Script:AccountPrefix.Length)
            if ($Script:ReservedNames -contains $name) { return }
            if (-not $name) { return }

            $sizeMB = Get-DirSizeMB -Path $_.FullName

            [pscustomobject]@{
                Name      = $name
                Path      = $_.FullName
                SizeMB    = $sizeMB
                HasCreds  = (Test-Path (Join-Path $_.FullName 'auth.json'))
                LastWrite = $_.LastWriteTime
            }
        } | Sort-Object Name
}

function Test-AccountName {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    if ($Name -notmatch $Script:NameRegex) {
        Write-Bad 'Invalid name. Use 1-32 chars: letters, digits, dot, dash, underscore. Must start alphanumeric.'
        return $false
    }
    if ($Script:ReservedNames -contains $Name) {
        Write-Bad "'$Name' is reserved."
        return $false
    }
    return $true
}

function Read-AccountName {
    param([string]$Prompt = 'New account name')

    while ($true) {
        Write-Host ''
        Write-Host "  $Prompt (blank to cancel): " -NoNewline -ForegroundColor Yellow
        $name = (Read-Host).Trim()
        if ($name -eq '') { return $null }
        if (-not (Test-AccountName -Name $name)) { continue }

        $dir = Get-AccountDir -Name $name

        if (Test-ProfileBlock -Tag $name) {
            Write-Bad "An account named '$name' is already managed (launcher function exists)."
            continue
        }

        if (Test-Path -LiteralPath $dir) {
            # Common case: the directory was created by the desktop launcher or by hand.
            $auth   = Test-Path -LiteralPath (Join-Path $dir 'auth.json')
            $sizeMB = Get-DirSizeMB -Path $dir
            Write-Host ''
            Write-Warn2 "Directory already exists: $dir"
            Write-Info  ("{0} MB, signed in: {1}" -f $sizeMB, $(if ($auth) { 'yes' } else { 'no' }))
            Write-Info  'Adopting it means this account reuses that existing profile as-is.'
            if (-not (Confirm-Action -Message "Adopt '$name' and add a launcher for it?" -DefaultYes)) {
                continue
            }
        }

        return $name
    }
}

# ---------------------------------------------------------------------------
# PowerShell profile handling (always backed up first)
# ---------------------------------------------------------------------------

function Backup-Profile {
    <# Copies $PROFILE to a timestamped .bak next to it. Returns the backup path, or $null. #>
    if (-not (Test-Path -LiteralPath $Script:ProfilePath)) { return $null }

    $stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
    $bak    = "$Script:ProfilePath.$stamp.bak"
    Copy-Item -LiteralPath $Script:ProfilePath -Destination $bak -Force
    Write-Step "Profile backed up -> $bak"
    return $bak
}

function Ensure-ProfileFile {
    if (-not (Test-Path -LiteralPath $Script:ProfilePath)) {
        $dir = Split-Path -Parent $Script:ProfilePath
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        New-Item -ItemType File -Force -Path $Script:ProfilePath | Out-Null
        Write-Step "Created PowerShell profile: $Script:ProfilePath"
    }
}

function Get-ProfileText {
    if (-not (Test-Path -LiteralPath $Script:ProfilePath)) { return '' }
    return (Get-Content -LiteralPath $Script:ProfilePath -Raw -ErrorAction SilentlyContinue)
}

function Set-ProfileText {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    Set-Content -LiteralPath $Script:ProfilePath -Value $Text -Encoding UTF8 -NoNewline
}

function Get-BlockPattern {
    param([Parameter(Mandatory)][string]$Tag)
    $s = [regex]::Escape("#region CodexAccount:$Tag")
    $e = [regex]::Escape("#endregion CodexAccount:$Tag")
    return "(?ms)\r?\n?$s.*?$e\r?\n?"
}

function Test-ProfileBlock {
    param([Parameter(Mandatory)][string]$Tag)
    $text = Get-ProfileText
    if (-not $text) { return $false }
    return [bool]([regex]::IsMatch($text, (Get-BlockPattern -Tag $Tag)))
}

function Remove-ProfileBlock {
    param([Parameter(Mandatory)][string]$Tag, [switch]$SkipBackup)

    if (-not (Test-ProfileBlock -Tag $Tag)) { return $false }
    if (-not $SkipBackup) { [void](Backup-Profile) }

    $text = Get-ProfileText
    $new  = [regex]::Replace($text, (Get-BlockPattern -Tag $Tag), "`r`n")
    Set-ProfileText -Text $new
    Write-Step "Removed profile block: CodexAccount:$Tag"
    return $true
}

function Add-ProfileBlock {
    param(
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][string]$Body,
        [switch]$SkipBackup
    )

    Ensure-ProfileFile
    if (-not $SkipBackup) { [void](Backup-Profile) }

    # Idempotent: drop any existing block with the same tag first.
    if (Test-ProfileBlock -Tag $Tag) {
        [void](Remove-ProfileBlock -Tag $Tag -SkipBackup)
    }

    $block = @"

#region CodexAccount:$Tag
$Body
#endregion CodexAccount:$Tag
"@

    $text = Get-ProfileText
    if ($text -and -not $text.EndsWith("`n")) { $text += "`r`n" }
    Set-ProfileText -Text ($text + $block + "`r`n")
    Write-Step "Wrote profile block: CodexAccount:$Tag"
}

function New-LauncherBody {
    param([Parameter(Mandatory)][string]$Name)

    $dir = Get-AccountDir -Name $Name
    @"
function codex-$Name {
    `$env:CODEX_HOME = '$dir'
    `$env:CODEX_ACCOUNT_NAME = '$Name'
    & codex @args
}
"@
}

function Ensure-HelperFunction {
    <# Adds codex-which / codex-accounts only if the managed helper block is missing. #>
    param([switch]$SkipBackup)

    if (Test-ProfileBlock -Tag $Script:HelperTag) {
        Write-Info 'Helper function block already present - left untouched.'
        return $false
    }

    $body = @'
function codex-which {
    if ($env:CODEX_HOME) {
        $n = if ($env:CODEX_ACCOUNT_NAME) { $env:CODEX_ACCOUNT_NAME } else { '(unknown)' }
        Write-Host "Active Codex account : $n"            -ForegroundColor Green
        Write-Host "CODEX_HOME           : $env:CODEX_HOME" -ForegroundColor Gray
    }
    else {
        Write-Host "No Codex account active in this session." -ForegroundColor Yellow
        Write-Host "A bare 'codex' would use the default ~/.codex directory." -ForegroundColor DarkGray
        Write-Host "Run one of: " -NoNewline -ForegroundColor DarkGray
        (Get-Command codex-* -CommandType Function -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne 'codex-which' -and $_.Name -ne 'codex-accounts' } |
            Select-Object -ExpandProperty Name) -join ', '
    }
}

function codex-accounts {
    Get-ChildItem "$env:USERPROFILE\.codex-*" -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '.codex-backups' } |
        ForEach-Object {
            [pscustomobject]@{
                Account   = $_.Name -replace '^\.codex-',''
                Path      = $_.FullName
                LoggedIn  = Test-Path (Join-Path $_.FullName 'auth.json')
                LastUsed  = $_.LastWriteTime
            }
        } | Sort-Object Account | Format-Table -AutoSize
}
'@
    Add-ProfileBlock -Tag $Script:HelperTag -Body $body -SkipBackup:$SkipBackup
    Write-Good 'Added helper functions: codex-which, codex-accounts'
    return $true
}

# ---------------------------------------------------------------------------
# Backup / restore of account directories (robocopy - handles deep transcript paths)
# ---------------------------------------------------------------------------

function Invoke-Mirror {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [switch]$Purge
    )

    $rcArgs = @($Source, $Destination, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    if ($Purge) { $rcArgs += '/PURGE' }

    & robocopy @rcArgs | Out-Null
    $code = $LASTEXITCODE
    # robocopy: 0-7 success (8+ = failure). Reset so callers don't see a bogus non-zero.
    $global:LASTEXITCODE = 0
    if ($code -ge 8) { throw "robocopy failed (exit $code) copying '$Source' -> '$Destination'" }
}

function Ensure-BackupRoot {
    if (-not (Test-Path -LiteralPath $Script:BackupRoot)) {
        New-Item -ItemType Directory -Force -Path $Script:BackupRoot | Out-Null
    }
}

function Backup-Account {
    <# Copies the account dir into .codex-backups\<name>__<yyyyMMdd-HHmmss>\ . Returns the path. #>
    param([Parameter(Mandatory)][string]$Name, [string]$Reason = 'manual')

    $src = Get-AccountDir -Name $Name
    if (-not (Test-Path -LiteralPath $src)) { throw "Account directory not found: $src" }

    Ensure-BackupRoot
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dst   = Join-Path $Script:BackupRoot ("{0}__{1}" -f $Name, $stamp)

    Write-Step "Backing up '$Name' -> $dst"
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Invoke-Mirror -Source $src -Destination $dst

    # Drop a small manifest so a restore knows where it came from.
    [pscustomobject]@{
        Account    = $Name
        SourcePath = $src
        BackedUpAt = (Get-Date).ToString('o')
        Reason     = $Reason
        Machine    = $env:COMPUTERNAME
        User       = $env:USERNAME
    } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dst '_backup-manifest.json') -Encoding UTF8

    Write-Good "Backup complete: $dst"
    return $dst
}

function Get-Backups {
    <# Returns objects: Name, Stamp, When, Path, SizeMB #>
    if (-not (Test-Path -LiteralPath $Script:BackupRoot)) { return @() }

    Get-ChildItem -LiteralPath $Script:BackupRoot -Directory -Force -ErrorAction SilentlyContinue |
        ForEach-Object {
            $dir   = $_
            $parts = $dir.Name -split '__', 2
            if ($parts.Count -ne 2) { return }

            $when = $null
            try {
                $when = [datetime]::ParseExact($parts[1], 'yyyyMMdd-HHmmss', $null)
            } catch {
                $when = $dir.CreationTime
            }

            $sizeMB = Get-DirSizeMB -Path $_.FullName

            [pscustomobject]@{
                Name   = $parts[0]
                Stamp  = $parts[1]
                When   = $when
                Path   = $_.FullName
                SizeMB = $sizeMB
            }
        } | Sort-Object When -Descending
}

# ---------------------------------------------------------------------------
# Operations
# ---------------------------------------------------------------------------

function Invoke-AddAccount {
    Clear-Host
    Write-Banner -Title 'Add a Codex CLI account' `
                 -Subtitle 'Creates an isolated CODEX_HOME + launcher function'

    $existing = @(Get-Accounts)
    if ($existing.Count) {
        Write-Info ('Existing accounts: ' + (($existing | Select-Object -ExpandProperty Name) -join ', '))
    } else {
        Write-Info 'No managed accounts yet.'
    }

    $name = Read-AccountName -Prompt 'New account name (e.g. work, personal)'
    if (-not $name) { Write-Warn2 'Cancelled.'; Pause-Screen; return }

    $dir = Get-AccountDir -Name $name

    Write-Host ''
    Write-Rule
    Write-Host '  Plan:' -ForegroundColor White
    $verb = if (Test-Path -LiteralPath $dir) { 'reuse existing dir' } else { 'create directory  ' }
    Write-Host ("    * {0} : {1}" -f $verb, $dir)                 -ForegroundColor Gray
    Write-Host "    * add function      : codex-$name"            -ForegroundColor Gray
    Write-Host "    * profile file      : $Script:ProfilePath"     -ForegroundColor Gray
    Write-Host '    * profile is backed up before it is modified'  -ForegroundColor DarkGray
    Write-Rule

    if (-not (Confirm-Action -Message 'Proceed?' -DefaultYes)) {
        Write-Warn2 'Cancelled.'; Pause-Screen; return
    }

    Write-Host ''
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-Step "Created $dir"

    Ensure-ProfileFile
    [void](Backup-Profile)
    Add-ProfileBlock -Tag $name -Body (New-LauncherBody -Name $name) -SkipBackup
    [void](Ensure-HelperFunction -SkipBackup)

    Write-Host ''
    Write-Good "Account '$name' created."
    Write-Host ''
    Write-Host '  Next steps:' -ForegroundColor White
    Write-Host '    1. Reload your profile:  . $PROFILE       (or open a new terminal)' -ForegroundColor Gray
    Write-Host "    2. Launch it:            codex-$name"                              -ForegroundColor Gray
    Write-Host '    3. Sign in:              codex login'                                    -ForegroundColor Gray
    Write-Host ''
    Write-Warn2 'Log in to one account at a time - the OAuth callback returns to whichever process is waiting.'
    Pause-Screen
}

function Invoke-MigrateAccount {
    Clear-Host
    Write-Banner -Title 'Migrate (rename) an account' `
                 -Subtitle 'Backs up first, then moves the directory and rewrites the launcher'

    $accounts = @(Get-Accounts)
    if (-not $accounts.Count) {
        Write-Warn2 'No managed accounts found.'; Pause-Screen; return
    }

    $items = $accounts | ForEach-Object {
        @{
            Label = ('{0,-20} {1,8} MB   {2}' -f $_.Name, $_.SizeMB, $(if ($_.HasCreds) { 'logged in' } else { 'not logged in' }))
            Hint  = $_.Path
        }
    }

    $idx = Show-Menu -Title 'Select an account to migrate' `
                     -Subtitle 'A backup is taken before anything is changed' `
                     -Items $items -BackLabel 'Cancel'
    if ($idx -lt 0) { return }

    $src     = $accounts[$idx]
    $oldName = $src.Name

    Clear-Host
    Write-Banner -Title "Migrate: $oldName"
    Write-Info "Source directory: $($src.Path)"

    $newName = Read-AccountName -Prompt "New name for '$oldName'"
    if (-not $newName) { Write-Warn2 'Cancelled.'; Pause-Screen; return }

    $newDir = Get-AccountDir -Name $newName

    Write-Host ''
    Write-Rule
    Write-Host '  Plan:' -ForegroundColor White
    Write-Host "    1. back up '$oldName'"                            -ForegroundColor Gray
    Write-Host "    2. move  $($src.Path)"                            -ForegroundColor Gray
    Write-Host "         ->  $newDir"                                 -ForegroundColor Gray
    Write-Host "    3. remove function codex-$oldName from profile"  -ForegroundColor Gray
    Write-Host "    4. add    function codex-$newName to profile"    -ForegroundColor Gray
    Write-Rule
    Write-Warn2 'Close any running Codex session using this account first.'

    if (-not (Confirm-Action -Message "Migrate '$oldName' -> '$newName'?")) {
        Write-Warn2 'Cancelled.'; Pause-Screen; return
    }

    Write-Host ''
    $backupPath = Backup-Account -Name $oldName -Reason "pre-migrate to '$newName'"

    try {
        Write-Step "Moving directory..."
        Move-Item -LiteralPath $src.Path -Destination $newDir -ErrorAction Stop
        Write-Good "Directory moved."
    }
    catch {
        Write-Bad "Move failed: $($_.Exception.Message)"
        Write-Warn2 "Your data is intact. Original still at $($src.Path). Backup at $backupPath"
        Pause-Screen
        return
    }

    [void](Backup-Profile)
    [void](Remove-ProfileBlock -Tag $oldName -SkipBackup)
    Add-ProfileBlock -Tag $newName -Body (New-LauncherBody -Name $newName) -SkipBackup
    [void](Ensure-HelperFunction -SkipBackup)

    Write-Host ''
    Write-Good "Migrated '$oldName' -> '$newName'."
    Write-Info  "Backup retained at: $backupPath"
    Write-Host ''
    Write-Host '  Reload your profile ( . $PROFILE ) then use: ' -NoNewline -ForegroundColor Gray
    Write-Host "codex-$newName" -ForegroundColor White
    Pause-Screen
}

function Invoke-RestoreAccount {
    Clear-Host
    Write-Banner -Title 'Restore an account from backup'

    $backups = @(Get-Backups)
    if (-not $backups.Count) {
        Write-Warn2 "No backups found in $Script:BackupRoot"; Pause-Screen; return
    }

    $items = $backups | ForEach-Object {
        @{
            Label = ('{0,-20}  {1}   {2,7} MB' -f $_.Name, $_.When.ToString('yyyy-MM-dd HH:mm:ss'), $_.SizeMB)
            Hint  = $_.Path
        }
    }

    $idx = Show-Menu -Title 'Select a backup to restore' `
                     -Subtitle 'account name  |  backup date  |  size' `
                     -Items $items -BackLabel 'Cancel'
    if ($idx -lt 0) { return }

    $bk = $backups[$idx]

    Clear-Host
    Write-Banner -Title "Restore: $($bk.Name)" -Subtitle ("backed up {0}" -f $bk.When.ToString('yyyy-MM-dd HH:mm:ss'))

    # Allow restoring under a different name to avoid clobbering.
    $targetName = $bk.Name
    $targetDir  = Get-AccountDir -Name $targetName
    $overwrite  = $false

    if (Test-Path -LiteralPath $targetDir) {
        $overwrite = $true
        Write-Host ''
        Write-Bad  "WARNING: an account named '$targetName' already exists."
        Write-Warn2 "Restoring will OVERWRITE: $targetDir"
        Write-Warn2 'Its current credentials, transcripts, settings and MCP config will be replaced.'
        Write-Host ''
        Write-Host '   1) Overwrite the existing account (a safety backup is taken first)' -ForegroundColor White
        Write-Host '   2) Restore under a different name'                                  -ForegroundColor White
        Write-Host '   0) Cancel'                                                          -ForegroundColor DarkGray
        Write-Host ''
        $choice = Read-Host '  Select'

        switch ($choice.Trim()) {
            '1' { }
            '2' {
                $alt = Read-AccountName -Prompt 'Restore as'
                if (-not $alt) { Write-Warn2 'Cancelled.'; Pause-Screen; return }
                $targetName = $alt
                $targetDir  = Get-AccountDir -Name $targetName
                $overwrite  = $false
            }
            default { Write-Warn2 'Cancelled.'; Pause-Screen; return }
        }
    }

    Write-Host ''
    Write-Rule
    Write-Host '  Plan:' -ForegroundColor White
    if ($overwrite) {
        Write-Host "    1. safety-backup the existing '$targetName'" -ForegroundColor Gray
        Write-Host "    2. replace $targetDir from backup"           -ForegroundColor Gray
    } else {
        Write-Host "    1. create $targetDir from backup"            -ForegroundColor Gray
    }
    Write-Host "    3. ensure function codex-$targetName exists"    -ForegroundColor Gray
    Write-Rule

    if (-not (Confirm-Action -Message 'Proceed with restore?')) {
        Write-Warn2 'Cancelled.'; Pause-Screen; return
    }

    Write-Host ''
    if ($overwrite) {
        [void](Backup-Account -Name $targetName -Reason 'pre-restore safety copy')
        Write-Step "Clearing $targetDir"
        Remove-Item -LiteralPath $targetDir -Recurse -Force
    }

    New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
    Write-Step 'Copying files back...'
    Invoke-Mirror -Source $bk.Path -Destination $targetDir

    # Don't leave the backup manifest inside a live account directory.
    $manifest = Join-Path $targetDir '_backup-manifest.json'
    if (Test-Path -LiteralPath $manifest) { Remove-Item -LiteralPath $manifest -Force }

    Ensure-ProfileFile
    [void](Backup-Profile)
    Add-ProfileBlock -Tag $targetName -Body (New-LauncherBody -Name $targetName) -SkipBackup
    [void](Ensure-HelperFunction -SkipBackup)

    Write-Host ''
    Write-Good "Restored to '$targetName'."
    Write-Info  'Reload your profile ( . $PROFILE ) before using it.'
    Write-Warn2 'If the backup predates a token refresh you may need to run: codex login'
    Pause-Screen
}

function Invoke-RemoveAccount {
    Clear-Host
    Write-Banner -Title 'Remove an account' -Subtitle 'Always backed up before deletion'

    $accounts = @(Get-Accounts)
    if (-not $accounts.Count) {
        Write-Warn2 'No managed accounts found.'; Pause-Screen; return
    }

    $items = $accounts | ForEach-Object {
        @{
            Label = ('{0,-20} {1,8} MB   {2}' -f $_.Name, $_.SizeMB, $(if ($_.HasCreds) { 'logged in' } else { 'not logged in' }))
            Hint  = $_.Path
        }
    }

    $idx = Show-Menu -Title 'Select an account to remove' -Items $items -BackLabel 'Cancel'
    if ($idx -lt 0) { return }

    $acct = $accounts[$idx]

    Clear-Host
    Write-Banner -Title "Remove: $($acct.Name)"
    Write-Rule
    Write-Host '  Plan:' -ForegroundColor White
    Write-Host "    1. back up '$($acct.Name)' to $Script:BackupRoot"     -ForegroundColor Gray
    Write-Host "    2. delete  $($acct.Path)"                            -ForegroundColor Gray
    Write-Host "    3. remove  function codex-$($acct.Name) from profile" -ForegroundColor Gray
    Write-Rule
    Write-Warn2 'The backup is kept - use Restore to bring it back.'

    Write-Host ''
    Write-Host "  Type the account name to confirm deletion: " -NoNewline -ForegroundColor Yellow
    $typed = (Read-Host).Trim()
    if ($typed -ne $acct.Name) {
        Write-Warn2 'Name did not match. Cancelled.'; Pause-Screen; return
    }

    Write-Host ''
    $backupPath = Backup-Account -Name $acct.Name -Reason 'pre-remove'

    Write-Step "Deleting $($acct.Path)"
    Remove-Item -LiteralPath $acct.Path -Recurse -Force

    [void](Backup-Profile)
    [void](Remove-ProfileBlock -Tag $acct.Name -SkipBackup)

    Write-Host ''
    Write-Good "Removed '$($acct.Name)'."
    Write-Info  "Backup retained at: $backupPath"
    Write-Info  'Reload your profile ( . $PROFILE ) to drop the launcher function.'
    Pause-Screen
}

function Invoke-ListAccounts {
    Clear-Host
    Write-Banner -Title 'Accounts and backups'

    $accounts = @(Get-Accounts)
    Write-Host '  ACCOUNTS' -ForegroundColor White
    Write-Rule
    if (-not $accounts.Count) {
        Write-Host '   (none)' -ForegroundColor DarkGray
    } else {
        Write-Host ('   {0,-18} {1,-12} {2,8}  {3,-20} {4}' -f 'NAME','LOGGED IN','SIZE MB','LAST USED','LAUNCHER') -ForegroundColor DarkGray
        foreach ($a in $accounts) {
            $fn  = "codex-$($a.Name)"
            $has = if (Test-ProfileBlock -Tag $a.Name) { $fn } else { "$fn  (MISSING!)" }
            $col = if (Test-ProfileBlock -Tag $a.Name) { 'Gray' } else { 'Yellow' }
            Write-Host ('   {0,-18} {1,-12} {2,8}  {3,-20} {4}' -f `
                $a.Name,
                $(if ($a.HasCreds) { 'yes' } else { 'no' }),
                $a.SizeMB,
                $a.LastWrite.ToString('yyyy-MM-dd HH:mm'),
                $has) -ForegroundColor $col
        }
    }

    Write-Host ''
    Write-Host '  BACKUPS' -ForegroundColor White
    Write-Rule
    $backups = @(Get-Backups)
    if (-not $backups.Count) {
        Write-Host '   (none)' -ForegroundColor DarkGray
    } else {
        Write-Host ('   {0,-18} {1,-22} {2,8}' -f 'ACCOUNT','BACKED UP','SIZE MB') -ForegroundColor DarkGray
        foreach ($b in $backups) {
            Write-Host ('   {0,-18} {1,-22} {2,8}' -f $b.Name, $b.When.ToString('yyyy-MM-dd HH:mm:ss'), $b.SizeMB) -ForegroundColor Gray
        }
    }

    Write-Host ''
    Write-Info "Profile : $Script:ProfilePath"
    Write-Info "Backups : $Script:BackupRoot"
    Pause-Screen
}

function Invoke-HealthCheck {
    Clear-Host
    Write-Banner -Title 'Health check' -Subtitle 'Verifies CODEX_HOME isolation is intact'

    $codex = Get-Command codex -ErrorAction SilentlyContinue
    if ($codex) { Write-Good "codex found: $($codex.Source)" }
    else        { Write-Bad  'codex not found on PATH.' }

    Write-Host ''
    $defaultHome = Join-Path $Script:HomeDir '.codex'
    if (Test-Path -LiteralPath $defaultHome) {
        $lw = (Get-Item -LiteralPath $defaultHome).LastWriteTime
        Write-Info "Default (unmanaged) CODEX_HOME exists: $defaultHome"
        Write-Host "      last written $lw - a bare 'codex' uses this one." -ForegroundColor DarkGray
    } else {
        Write-Info 'No default ~/.codex directory - every account is managed.'
    }

    Write-Host ''
    if ($env:CODEX_HOME) {
        Write-Warn2 "CODEX_HOME is set in THIS shell: $env:CODEX_HOME"
        Write-Host  '      A machine-wide CODEX_HOME would override the launcher functions.' -ForegroundColor DarkGray
    }
    foreach ($scope in @('User','Machine')) {
        $v = [Environment]::GetEnvironmentVariable('CODEX_HOME', $scope)
        if ($v) {
            Write-Bad "CODEX_HOME is set persistently at $scope scope: $v"
            Write-Host '      Remove it - it defeats per-account switching.' -ForegroundColor DarkGray
        }
    }

    Write-Host ''
    foreach ($a in @(Get-Accounts)) {
        $auth = Join-Path $a.Path 'auth.json'
        $conf = Join-Path $a.Path 'config.toml'
        Write-Host "  $($a.Name)" -ForegroundColor White
        Write-Host ('     auth.json      : {0}' -f $(if (Test-Path $auth) { 'present (logged in)' } else { 'absent - run codex login' })) -ForegroundColor Gray
        Write-Host ('     config.toml    : {0}' -f $(if (Test-Path $conf) { 'present' } else { 'absent (defaults in use)' })) -ForegroundColor Gray
        Write-Host ('     launcher block : {0}' -f $(if (Test-ProfileBlock -Tag $a.Name) { 'ok' } else { 'MISSING' })) -ForegroundColor Gray
    }

    Write-Host ''
    Write-Host ('  helper block (codex-which) : {0}' -f $(if (Test-ProfileBlock -Tag $Script:HelperTag) { 'ok' } else { 'missing' })) -ForegroundColor Gray
    Write-Host ''
    Write-Warn2 'A project-level .codex/config.toml in a trusted repo still layers on top of the'
    Write-Warn2 'account config. Isolation covers credentials and state, not project overrides.'
    Pause-Screen
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

function Start-Manager {
    while ($true) {
        $accts = @(Get-Accounts)
        $sub   = "{0} account(s)   |   profile: {1}" -f $accts.Count, (Split-Path -Leaf $Script:ProfilePath)

        $items = @(
            @{ Label = 'Add account';     Hint = 'new isolated CODEX_HOME + launcher function' }
            @{ Label = 'Migrate account'; Hint = 'rename an account (backed up first)' }
            @{ Label = 'Restore account'; Hint = 'restore from a dated backup' }
            @{ Label = 'Remove account';  Hint = 'back up, then delete directory + launcher' }
            @{ Label = 'List';            Hint = 'accounts and backups' }
            @{ Label = 'Health check';    Hint = 'verify CODEX_HOME isolation is intact' }
        )

        $idx = Show-Menu -Title 'OpenAI Codex - Account Manager' -Subtitle $sub -Items $items -BackLabel 'Exit'

        switch ($idx) {
            0  { Invoke-AddAccount }
            1  { Invoke-MigrateAccount }
            2  { Invoke-RestoreAccount }
            3  { Invoke-RemoveAccount }
            4  { Invoke-ListAccounts }
            5  { Invoke-HealthCheck }
            -1 {
                Clear-Host
                Write-Host ''
                Write-Info 'Remember to reload your profile:  . $PROFILE'
                Write-Host ''
                return
            }
        }
    }
}

Start-Manager

