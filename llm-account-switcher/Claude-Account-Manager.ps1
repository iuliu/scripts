<#
.SYNOPSIS
    Manage multiple, fully isolated Claude Code CLI accounts on one Windows user profile.

.DESCRIPTION
    Each account gets its own CLAUDE_CONFIG_DIR (%USERPROFILE%\.claude-<name>), holding its
    own credentials, settings, agents, skills, MCP config, transcripts and history.
    Nothing is shared between accounts.

    A launcher function `claude-<name>` is written into your PowerShell profile inside a
    delimited managed block, so add / rename / remove operations are surgical and never
    touch the rest of your profile.

    Your $PROFILE is copied to a timestamped .bak file before EVERY modification.

.NOTES
    Author : generated for Iuliu
    Run    : powershell -ExecutionPolicy Bypass -File .\Claude-Account-Manager.ps1
    Admin  : not required
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

$Script:AccountPrefix  = '.claude-'
$Script:HomeDir        = $env:USERPROFILE
$Script:BackupRoot     = Join-Path $Script:HomeDir '.claude-backups'
$Script:ProfilePath    = $PROFILE            # CurrentUserCurrentHost
$Script:HelperTag      = '__helper__'
$Script:NameRegex      = '^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$'

# Reserved: the default ~/.claude directory is never managed by this script.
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

            $sizeMB = 0
            try {
                $bytes = (Get-ChildItem -LiteralPath $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                          Measure-Object -Property Length -Sum).Sum
                if ($bytes) { $sizeMB = [math]::Round($bytes / 1MB, 1) }
            } catch { }

            [pscustomobject]@{
                Name      = $name
                Path      = $_.FullName
                SizeMB    = $sizeMB
                HasCreds  = (Test-Path (Join-Path $_.FullName '.credentials.json'))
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

        if (Test-Path (Get-AccountDir -Name $name)) {
            Write-Bad "An account named '$name' already exists at $(Get-AccountDir -Name $name)"
            continue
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
    $s = [regex]::Escape("#region ClaudeAccount:$Tag")
    $e = [regex]::Escape("#endregion ClaudeAccount:$Tag")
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
    Write-Step "Removed profile block: ClaudeAccount:$Tag"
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

#region ClaudeAccount:$Tag
$Body
#endregion ClaudeAccount:$Tag
"@

    $text = Get-ProfileText
    if ($text -and -not $text.EndsWith("`n")) { $text += "`r`n" }
    Set-ProfileText -Text ($text + $block + "`r`n")
    Write-Step "Wrote profile block: ClaudeAccount:$Tag"
}

function New-LauncherBody {
    param([Parameter(Mandatory)][string]$Name)

    $dir = Get-AccountDir -Name $Name
    @"
function claude-$Name {
    `$env:CLAUDE_CONFIG_DIR = '$dir'
    `$env:CLAUDE_ACCOUNT_NAME = '$Name'
    & claude @args
}
"@
}

function Ensure-HelperFunction {
    <# Adds claude-which / claude-accounts only if the managed helper block is missing. #>
    param([switch]$SkipBackup)

    if (Test-ProfileBlock -Tag $Script:HelperTag) {
        Write-Info 'Helper function block already present - left untouched.'
        return $false
    }

    $body = @'
function claude-which {
    if ($env:CLAUDE_CONFIG_DIR) {
        $n = if ($env:CLAUDE_ACCOUNT_NAME) { $env:CLAUDE_ACCOUNT_NAME } else { '(unknown)' }
        Write-Host "Active Claude account : $n"        -ForegroundColor Green
        Write-Host "CLAUDE_CONFIG_DIR     : $env:CLAUDE_CONFIG_DIR" -ForegroundColor Gray
    }
    else {
        Write-Host "No Claude account active in this session." -ForegroundColor Yellow
        Write-Host "A bare 'claude' would use the default ~/.claude directory." -ForegroundColor DarkGray
        Write-Host "Run one of: " -NoNewline -ForegroundColor DarkGray
        (Get-Command claude-* -CommandType Function -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne 'claude-which' -and $_.Name -ne 'claude-accounts' } |
            Select-Object -ExpandProperty Name) -join ', '
    }
}

function claude-accounts {
    Get-ChildItem "$env:USERPROFILE\.claude-*" -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '.claude-backups' } |
        ForEach-Object {
            [pscustomobject]@{
                Account   = $_.Name -replace '^\.claude-',''
                Path      = $_.FullName
                LoggedIn  = Test-Path (Join-Path $_.FullName '.credentials.json')
                LastUsed  = $_.LastWriteTime
            }
        } | Sort-Object Account | Format-Table -AutoSize
}
'@

    Add-ProfileBlock -Tag $Script:HelperTag -Body $body -SkipBackup:$SkipBackup
    Write-Good 'Added helper functions: claude-which, claude-accounts'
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
    <# Copies the account dir into .claude-backups\<name>__<yyyyMMdd-HHmmss>\ . Returns the path. #>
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
            $parts = $_.Name -split '__', 2
            if ($parts.Count -ne 2) { return }

            $when = $null
            try {
                $when = [datetime]::ParseExact($parts[1], 'yyyyMMdd-HHmmss', $null)
            } catch {
                $when = $_.CreationTime
            }

            $sizeMB = 0
            try {
                $b = (Get-ChildItem -LiteralPath $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                      Measure-Object -Property Length -Sum).Sum
                if ($b) { $sizeMB = [math]::Round($b / 1MB, 1) }
            } catch { }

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
    Write-Banner -Title 'Add a Claude Code account' `
                 -Subtitle 'Creates an isolated CLAUDE_CONFIG_DIR + launcher function'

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
    Write-Host "    * create directory  : $dir"                    -ForegroundColor Gray
    Write-Host "    * add function      : claude-$name"            -ForegroundColor Gray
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
    Write-Host "    2. Launch it:            claude-$name"                              -ForegroundColor Gray
    Write-Host '    3. Inside the session:   /login'                                    -ForegroundColor Gray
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
    Write-Host "    3. remove function claude-$oldName from profile"  -ForegroundColor Gray
    Write-Host "    4. add    function claude-$newName to profile"    -ForegroundColor Gray
    Write-Rule
    Write-Warn2 'Close any running Claude Code session using this account first.'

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
    Write-Host "claude-$newName" -ForegroundColor White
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
    Write-Host "    3. ensure function claude-$targetName exists"    -ForegroundColor Gray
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
    Write-Warn2 'If the backup predates a token refresh you may need to run /login again.'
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
    Write-Host "    3. remove  function claude-$($acct.Name) from profile" -ForegroundColor Gray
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
            $fn  = "claude-$($a.Name)"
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
    Write-Banner -Title 'Health check' -Subtitle 'Verifies isolation actually holds on your Claude Code version'

    $claude = Get-Command claude -ErrorAction SilentlyContinue
    if ($claude) { Write-Good "claude found: $($claude.Source)" }
    else         { Write-Bad  'claude not found on PATH.' }

    Write-Host ''
    $homeJson = Join-Path $Script:HomeDir '.claude.json'
    if (Test-Path -LiteralPath $homeJson) {
        $lw = (Get-Item -LiteralPath $homeJson).LastWriteTime
        Write-Warn2 "Shared home config exists: $homeJson (last written $lw)"
        Write-Host  '      After running a session under an account launcher, re-check this timestamp.' -ForegroundColor DarkGray
        Write-Host  '      If it updated, that version writes OAuth/MCP state OUTSIDE CLAUDE_CONFIG_DIR' -ForegroundColor DarkGray
        Write-Host  '      and the accounts are NOT fully isolated - fall back to a USERPROFILE wrapper.' -ForegroundColor DarkGray
    } else {
        Write-Good 'No shared ~/.claude.json present.'
    }

    Write-Host ''
    foreach ($a in @(Get-Accounts)) {
        $inner = Join-Path $a.Path '.claude.json'
        $creds = Join-Path $a.Path '.credentials.json'
        Write-Host "  $($a.Name)" -ForegroundColor White
        Write-Host ('     .claude.json      : {0}' -f $(if (Test-Path $inner) { 'present (good)' } else { 'absent' })) -ForegroundColor Gray
        Write-Host ('     .credentials.json : {0}' -f $(if (Test-Path $creds) { 'present (logged in)' } else { 'absent' })) -ForegroundColor Gray
        Write-Host ('     launcher block    : {0}' -f $(if (Test-ProfileBlock -Tag $a.Name) { 'ok' } else { 'MISSING' })) -ForegroundColor Gray
    }

    Write-Host ''
    Write-Host ('  helper block (claude-which) : {0}' -f $(if (Test-ProfileBlock -Tag $Script:HelperTag) { 'ok' } else { 'missing' })) -ForegroundColor Gray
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
            @{ Label = 'Add account';     Hint = 'new isolated CLAUDE_CONFIG_DIR + launcher function' }
            @{ Label = 'Migrate account'; Hint = 'rename an account (backed up first)' }
            @{ Label = 'Restore account'; Hint = 'restore from a dated backup' }
            @{ Label = 'Remove account';  Hint = 'back up, then delete directory + launcher' }
            @{ Label = 'List';            Hint = 'accounts and backups' }
            @{ Label = 'Health check';    Hint = 'verify isolation is real on this version' }
        )

        $idx = Show-Menu -Title 'Claude Code - Account Manager' -Subtitle $sub -Items $items -BackLabel 'Exit'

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
