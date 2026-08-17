<#
.SYNOPSIS
    Create desktop launchers that run the packaged (MSIX) Codex app with a per-profile
    CODEX_HOME and Electron user-data directory, so multiple accounts run side by side.

.DESCRIPTION
    Replaces the portable-copy approach in Codex-Desktop-MultiProfile.ps1, which does not
    work for MSIX installs. Verified behaviour on OpenAI.Codex (Store package):

      * The app is a full-trust packaged Electron app (EntryPoint Windows.FullTrustApplication).
      * Invoke-CommandInDesktopPackage launches its executable with arguments, unelevated,
        from inside package identity - bypassing the WindowsApps ACL.
      * The launched process inherits CODEX_HOME from the calling process.
      * Electron's single-instance lock is keyed to --user-data-dir, so a distinct
        user-data directory yields a genuinely separate window.

    Each launcher is a small .ps1 that resolves the package path AT LAUNCH TIME, so
    Codex updates (which change the versioned install folder) need no re-sync.

.PARAMETER Action
    Menu (default), New, List, Remove.

.PARAMETER Name
    Profile name for -Action New.

.PARAMETER CodexHome
    CODEX_HOME for the profile. Defaults to %USERPROFILE%\.codex-<name>.

.EXAMPLE
    .\Codex-Desktop-Launchers.ps1

.EXAMPLE
    .\Codex-Desktop-Launchers.ps1 -Action New -Name work

.NOTES
    No admin rights required. Leave one account on the stock Start-menu tile; create
    launchers only for the additional accounts.
#>

[CmdletBinding()]
param(
    [ValidateSet('Menu','New','List','Remove')][string]$Action = 'Menu',
    [string]$Name,
    [string]$CodexHome,

    # Remove only ever deletes the shortcut, launcher and icon. Profile data is kept
    # unless this switch is passed explicitly - a reflexive "yes" can no longer
    # destroy a CODEX_HOME.
    [switch]$DeleteData
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:StateDir    = Join-Path $env:APPDATA 'CodexMultiProfile'
$Script:StateFile   = Join-Path $Script:StateDir 'launchers.json'
$Script:IconDir     = Join-Path $Script:StateDir 'icons'
$Script:LauncherDir = Join-Path $Script:StateDir 'launchers'
$Script:DesktopDir  = [Environment]::GetFolderPath('Desktop')

$Script:Palette = @(
    @{ Name='Teal';    Hex='#10A37F' }
    @{ Name='Indigo';  Hex='#5B6ABF' }
    @{ Name='Amber';   Hex='#D9873F' }
    @{ Name='Plum';    Hex='#8E5A8E' }
    @{ Name='Moss';    Hex='#6B8E4E' }
    @{ Name='Slate';   Hex='#5F6B75' }
    @{ Name='Crimson'; Hex='#B04A4A' }
)

# ---------------------------------------------------------------------------
# UI
# ---------------------------------------------------------------------------

function Write-Rule  { param([int]$W=68) Write-Host ('  ' + ('-' * $W)) -ForegroundColor DarkGray }
function Info  { param([string]$m) Write-Host "  [i] $m" -ForegroundColor Gray }
function Good  { param([string]$m) Write-Host "  [+] $m" -ForegroundColor Green }
function Warn2 { param([string]$m) Write-Host "  [!] $m" -ForegroundColor Yellow }
function Bad   { param([string]$m) Write-Host "  [x] $m" -ForegroundColor Red }
function Step  { param([string]$m) Write-Host "  --> $m" -ForegroundColor DarkCyan }

function Write-Banner {
    param([string]$Title, [string]$Subtitle = '')
    Write-Host ''
    Write-Host '  +--------------------------------------------------------------------+' -ForegroundColor DarkCyan
    Write-Host ('  | {0,-66} |' -f $Title) -ForegroundColor Cyan
    if ($Subtitle) { Write-Host ('  | {0,-66} |' -f $Subtitle) -ForegroundColor DarkGray }
    Write-Host '  +--------------------------------------------------------------------+' -ForegroundColor DarkCyan
    Write-Host ''
}

function Show-Menu {
    param([string]$Title, [array]$Items, [string]$Subtitle = '', [string]$BackLabel = 'Back')
    while ($true) {
        Clear-Host
        Write-Banner -Title $Title -Subtitle $Subtitle
        for ($i = 0; $i -lt $Items.Count; $i++) {
            Write-Host ('   {0,2}) ' -f ($i+1)) -NoNewline -ForegroundColor Yellow
            Write-Host $Items[$i].Label -ForegroundColor White
            if ($Items[$i].ContainsKey('Hint') -and $Items[$i].Hint) {
                Write-Host ('       {0}' -f $Items[$i].Hint) -ForegroundColor DarkGray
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
            if ($n -ge 1 -and $n -le $Items.Count) { return $n - 1 }
        }
        Bad 'Invalid selection.'
        Start-Sleep -Milliseconds 800
    }
}

function Confirm-Action {
    param([string]$Message, [switch]$DefaultYes)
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

function Ensure-Dirs {
    foreach ($d in @($Script:StateDir, $Script:IconDir, $Script:LauncherDir)) {
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    }
}

# ---------------------------------------------------------------------------
# Package discovery
# ---------------------------------------------------------------------------

function Get-CodexPackage {
    $pkg = Get-AppxPackage -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'Codex|OpenAI|ChatGPT' } | Select-Object -First 1
    if (-not $pkg) { return $null }

    $appId  = 'App'
    $relExe = 'app\ChatGPT.exe'
    try {
        $a = @((Get-AppxPackageManifest -Package $pkg.PackageFullName).Package.Applications.Application)[0]
        if ($a.Id)         { $appId  = $a.Id }
        if ($a.Executable) { $relExe = $a.Executable -replace '/','\' }
    } catch { }

    $exe = Join-Path $pkg.InstallLocation $relExe
    if (-not (Test-Path -LiteralPath $exe)) {
        $f = Get-ChildItem -LiteralPath $pkg.InstallLocation -Filter 'ChatGPT.exe' -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |
             Select-Object -First 1
        if ($f) { $exe = $f.FullName; $relExe = $f.FullName.Replace($pkg.InstallLocation, '').TrimStart('\') }
    }

    [pscustomobject]@{
        Name    = $pkg.Name
        PFN     = $pkg.PackageFamilyName
        Version = $pkg.Version
        Root    = $pkg.InstallLocation
        AppId   = $appId
        RelExe  = $relExe
        ExePath = $exe
    }
}

# ---------------------------------------------------------------------------
# Registry
# ---------------------------------------------------------------------------

function Get-Launchers {
    if (-not (Test-Path -LiteralPath $Script:StateFile)) { return @() }
    try {
        $d = Get-Content -LiteralPath $Script:StateFile -Raw | ConvertFrom-Json
        if ($null -eq $d) { return @() }
        return @($d)
    } catch { Warn2 'Launcher registry unreadable; treating as empty.'; return @() }
}

function Save-Launchers {
    param([AllowEmptyCollection()][array]$Items)
    Ensure-Dirs
    if ($Items.Count -eq 0) { '[]' | Set-Content -LiteralPath $Script:StateFile -Encoding UTF8 }
    else { ,$Items | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Script:StateFile -Encoding UTF8 }
}

# ---------------------------------------------------------------------------
# Icon (PNG-in-ICO)
# ---------------------------------------------------------------------------

function New-ProfileIcon {
    param([string]$Name, [string]$Hex)

    Ensure-Dirs
    $ico = Join-Path $Script:IconDir ("{0}.ico" -f ($Name -replace '[^A-Za-z0-9._-]','_'))
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $size = 256
        $bmp  = New-Object System.Drawing.Bitmap($size, $size)
        $g    = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode     = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $g.Clear([System.Drawing.Color]::Transparent)

        $brush = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml($Hex))
        $g.FillEllipse($brush, 8, 8, $size - 16, $size - 16)

        $font = New-Object System.Drawing.Font('Segoe UI', 132, [System.Drawing.FontStyle]::Bold,
                                               [System.Drawing.GraphicsUnit]::Pixel)
        $fmt  = New-Object System.Drawing.StringFormat
        $fmt.Alignment     = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $white = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $g.DrawString(($Name.Substring(0,1)).ToUpper(), $font, $white,
                      (New-Object System.Drawing.RectangleF(0,0,$size,$size)), $fmt)

        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $png = $ms.ToArray(); $ms.Dispose()
        foreach ($o in @($white,$font,$fmt,$brush,$g,$bmp)) {
            if ($o -and $o.PSObject.Methods.Name -contains 'Dispose') { $o.Dispose() }
        }

        $fs = [System.IO.File]::Create($ico)
        $bw = New-Object System.IO.BinaryWriter($fs)
        $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]1)
        $bw.Write([byte]0);   $bw.Write([byte]0);   $bw.Write([byte]0); $bw.Write([byte]0)
        $bw.Write([uint16]1); $bw.Write([uint16]32)
        $bw.Write([uint32]$png.Length); $bw.Write([uint32]22); $bw.Write($png)
        $bw.Flush(); $bw.Dispose(); $fs.Dispose()
        return $ico
    } catch {
        Warn2 ("Icon generation failed: {0}" -f $_.Exception.Message)
        return $null
    }
}

# ---------------------------------------------------------------------------
# Launcher script + shortcut
# ---------------------------------------------------------------------------

function New-LauncherScript {
    <#
        Resolves the package at launch time, so a Codex update needs no re-sync.
        Sets CODEX_HOME in this process; the launched app inherits it.
    #>
    param([string]$Name, [string]$Slug, [string]$CodexHome, [string]$UserDataDir)

    Ensure-Dirs
    $path = Join-Path $Script:LauncherDir ("codex-$Slug.ps1")

    $body = @"
# Codex desktop launcher - profile "$Name"
# Generated by Codex-Desktop-Launchers.ps1. Safe to delete with the profile.
#
# CODEX_HOME      isolates auth.json / config.toml / sessions / history
# --user-data-dir isolates the Electron profile, which is also what permits a
#                 second simultaneous instance (Electron's single-instance lock
#                 is keyed to this directory).
#
# IMPORTANT: Invoke-CommandInDesktopPackage does NOT propagate the calling
# process's environment into the package. Setting `$env:CODEX_HOME here would be
# silently ignored. The variable must be set INSIDE the package context, which is
# why the app is started via cmd.exe rather than directly.

`$ErrorActionPreference = 'Stop'

`$codexHome = '$CodexHome'
`$userData  = '$UserDataDir'

foreach (`$d in @(`$codexHome, `$userData)) {
    if (-not (Test-Path -LiteralPath `$d)) { New-Item -ItemType Directory -Force -Path `$d | Out-Null }
}

# Resolve the package fresh every launch - the install path is version-stamped.
`$pkg = Get-AppxPackage -ErrorAction SilentlyContinue |
        Where-Object { `$_.Name -match 'Codex|OpenAI|ChatGPT' } | Select-Object -First 1
if (-not `$pkg) { throw 'Codex package not found.' }

`$appId  = 'App'
`$relExe = ''
try {
    `$a = @((Get-AppxPackageManifest -Package `$pkg.PackageFullName).Package.Applications.Application)[0]
    if (`$a.Id)         { `$appId  = `$a.Id }
    if (`$a.Executable) { `$relExe = `$a.Executable -replace '/','\' }
} catch { }
if (-not `$relExe) { `$relExe = 'app\ChatGPT.exe' }

`$exe = Join-Path `$pkg.InstallLocation `$relExe
if (-not (Test-Path -LiteralPath `$exe)) {
    `$f = Get-ChildItem -LiteralPath `$pkg.InstallLocation -Filter 'ChatGPT.exe' -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |
          Select-Object -First 1
    if (`$f) { `$exe = `$f.FullName } else { throw "Codex executable not found under `$(`$pkg.InstallLocation)" }
}

# cmd.exe sets CODEX_HOME inside the package context, then starts the app.
`$inner = '/c set "CODEX_HOME={0}" && set "CODEX_ACCOUNT_NAME={1}" && start "" "{2}" --user-data-dir="{3}"' -f ``
         `$codexHome, '$Name', `$exe, `$userData

Invoke-CommandInDesktopPackage ``
    -PackageFamilyName `$pkg.PackageFamilyName ``
    -AppId `$appId ``
    -Command "`$env:SystemRoot\System32\cmd.exe" ``
    -Args `$inner
"@

    Set-Content -LiteralPath $path -Value $body -Encoding UTF8
    return $path
}

function New-ProfileShortcut {
    param([string]$ShortcutPath, [string]$LauncherPath, [string]$IconPath, [string]$FallbackIconExe, [string]$Description)

    # Prefer Windows PowerShell: always present, and Appx cmdlets work there natively.
    $host_exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $host_exe)) { $host_exe = (Get-Command powershell.exe).Source }

    $shell = New-Object -ComObject WScript.Shell
    $sc    = $shell.CreateShortcut($ShortcutPath)
    $sc.TargetPath       = $host_exe
    $sc.Arguments        = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $LauncherPath)
    $sc.WorkingDirectory = (Split-Path -Parent $LauncherPath)
    $sc.Description      = $Description
    $sc.WindowStyle      = 7
    if ($IconPath -and (Test-Path -LiteralPath $IconPath))                  { $sc.IconLocation = "$IconPath,0" }
    elseif ($FallbackIconExe -and (Test-Path -LiteralPath $FallbackIconExe)) { $sc.IconLocation = "$FallbackIconExe,0" }
    $sc.Save()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

function Invoke-New {
    param([string]$PresetName, [string]$PresetHome)

    Clear-Host
    Write-Banner -Title 'New Codex desktop launcher' -Subtitle 'Per-profile CODEX_HOME + Electron user-data dir'

    $pkg = Get-CodexPackage
    if (-not $pkg) { Bad 'No Codex MSIX package found.'; Pause-Screen; return }

    Good ("Package: {0} {1}" -f $pkg.Name, $pkg.Version)
    Info  ("AppId  : {0}" -f $pkg.AppId)
    Info  ("Exe    : {0}" -f $pkg.ExePath)

    if (-not (Get-Command Invoke-CommandInDesktopPackage -ErrorAction SilentlyContinue)) {
        Bad 'Invoke-CommandInDesktopPackage is unavailable. Cannot create working launchers.'
        Pause-Screen; return
    }

    $existing = @(Get-Launchers)
    if ($existing.Count) { Info ('Existing: ' + (($existing | ForEach-Object { $_.Name }) -join ', ')) }

    $name = $PresetName
    while ($true) {
        if (-not $name) {
            Write-Host ''
            Write-Host '  Profile name (e.g. work) - blank to cancel: ' -NoNewline -ForegroundColor Yellow
            $name = (Read-Host).Trim()
        }
        if (-not $name) { Warn2 'Cancelled.'; Pause-Screen; return }
        if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]{0,23}$') {
            Bad 'Use 1-24 chars: letters, digits, space, dot, dash, underscore.'; $name = $null; continue
        }
        if ($existing | Where-Object { $_.Name -ieq $name }) {
            Bad "A launcher named '$name' already exists."; $name = $null; continue
        }
        break
    }

    $slug     = ($name -replace '[^A-Za-z0-9._-]','-')
    $profileHome = if ($PresetHome) { $PresetHome } else { Join-Path $env:USERPROFILE ".codex-$slug" }
    $userData = Join-Path $env:LOCALAPPDATA ("CodexUserData-$slug")
    $lnk      = Join-Path $Script:DesktopDir ("Codex $name.lnk")

    Write-Host ''
    if (Test-Path -LiteralPath $profileHome) {
        $auth = Test-Path -LiteralPath (Join-Path $profileHome 'auth.json')
        Good ("CODEX_HOME exists: {0} (auth.json: {1})" -f $profileHome, $(if ($auth) { 'yes' } else { 'NO - sign in after launch' }))
    } else {
        Warn2 ("CODEX_HOME will be created empty: {0}" -f $profileHome)
        Warn2 'The app will start signed out; sign in once and it persists.'
    }

    Write-Host ''
    Write-Host '  Icon colour:' -ForegroundColor White
    for ($i = 0; $i -lt $Script:Palette.Count; $i++) {
        Write-Host ('   {0}) {1}' -f ($i+1), $Script:Palette[$i].Name) -ForegroundColor Gray
    }
    Write-Host ''
    $craw = Read-Host '  Select (Enter = 1)'
    $ci = 0
    if ($craw -match '^\d+$' -and [int]$craw -ge 1 -and [int]$craw -le $Script:Palette.Count) { $ci = [int]$craw - 1 }
    $colour = $Script:Palette[$ci]

    Write-Host ''
    Write-Rule
    Write-Host '  Plan:' -ForegroundColor White
    Write-Host "    CODEX_HOME    : $profileHome"     -ForegroundColor Gray
    Write-Host "    Electron data : $userData" -ForegroundColor Gray
    Write-Host "    launcher      : $Script:LauncherDir\codex-$slug.ps1" -ForegroundColor Gray
    Write-Host "    shortcut      : $lnk"      -ForegroundColor Gray
    Write-Rule

    if (-not (Confirm-Action -Message 'Proceed?' -DefaultYes)) { Warn2 'Cancelled.'; Pause-Screen; return }

    Write-Host ''
    New-Item -ItemType Directory -Force -Path $profileHome     | Out-Null
    New-Item -ItemType Directory -Force -Path $userData | Out-Null
    Step "directories ready"

    $ico = New-ProfileIcon -Name $name -Hex $colour.Hex
    if ($ico) { Step "icon: $ico" }

    $ps1 = New-LauncherScript -Name $name -Slug $slug -CodexHome $profileHome -UserDataDir $userData
    Step "launcher: $ps1"

    New-ProfileShortcut -ShortcutPath $lnk -LauncherPath $ps1 -IconPath $ico `
                        -FallbackIconExe $pkg.ExePath -Description "Codex desktop - $name"
    Step "shortcut: $lnk"

    Save-Launchers -Items (@($existing) + @([pscustomobject]@{
        Name        = $name
        Slug        = $slug
        CodexHome   = $profileHome
        UserDataDir = $userData
        Launcher    = $ps1
        Shortcut    = $lnk
        Icon        = $ico
        Colour      = $colour.Name
        PFN         = $pkg.PFN
        Created     = (Get-Date).ToString('o')
    }))

    Write-Host ''
    Good "Launcher '$name' created."
    Write-Host ''
    Info 'No re-sync needed after Codex updates - the package path resolves at launch time.'
    Info 'Leave your other account on the stock Start-menu tile; the two coexist.'
    Pause-Screen
}

function Invoke-List {
    Clear-Host
    Write-Banner -Title 'Codex desktop launchers'

    $pkg = Get-CodexPackage
    if ($pkg) {
        Good ("Package: {0} {1}" -f $pkg.Name, $pkg.Version)
        Info  ("Exe    : {0}" -f $pkg.ExePath)
    } else { Bad 'No Codex package found.' }

    Write-Host ''
    $items = @(Get-Launchers)
    if (-not $items.Count) {
        Info '(no managed launchers)'
    } else {
        foreach ($i in $items) {
            $auth = Test-Path -LiteralPath (Join-Path $i.CodexHome 'auth.json')
            Write-Host ("   {0}" -f $i.Name) -ForegroundColor White
            Write-Host ("     CODEX_HOME    : {0} {1}" -f $i.CodexHome, $(if ($auth) { '(signed in)' } else { '(no auth.json)' })) -ForegroundColor Gray
            Write-Host ("     Electron data : {0} {1}" -f $i.UserDataDir, $(if (Test-Path -LiteralPath $i.UserDataDir) { '' } else { '(MISSING)' })) -ForegroundColor Gray
            Write-Host ("     launcher      : {0} {1}" -f $i.Launcher, $(if (Test-Path -LiteralPath $i.Launcher) { '' } else { '(MISSING)' })) -ForegroundColor Gray
            Write-Host ("     shortcut      : {0} {1}" -f $i.Shortcut, $(if (Test-Path -LiteralPath $i.Shortcut) { '' } else { '(MISSING)' })) -ForegroundColor Gray
        }
    }

    Write-Host ''
    Info ("Stock tile uses the default profile and {0}" -f (Join-Path $env:USERPROFILE '.codex'))
    Info ("Registry: {0}" -f $Script:StateFile)
    Pause-Screen
}

function Invoke-Remove {
    Clear-Host
    Write-Banner -Title 'Remove a launcher'

    $items = @(Get-Launchers)
    if (-not $items.Count) { Warn2 'No managed launchers.'; Pause-Screen; return }

    $menu = $items | ForEach-Object { @{ Label = ('{0,-20} {1}' -f $_.Name, $_.Colour); Hint = $_.CodexHome } }
    $idx  = Show-Menu -Title 'Select a launcher to remove' -Items $menu -BackLabel 'Cancel'
    if ($idx -lt 0) { return }

    $i = $items[$idx]

    Clear-Host
    Write-Banner -Title "Remove: $($i.Name)"
    Write-Rule
    Write-Host '  Will delete:' -ForegroundColor White
    Write-Host "    shortcut : $($i.Shortcut)" -ForegroundColor Gray
    Write-Host "    launcher : $($i.Launcher)" -ForegroundColor Gray
    Write-Host "    icon     : $($i.Icon)"     -ForegroundColor Gray
    Write-Rule
    Write-Host ''
    if ($DeleteData) {
        Warn2 ("-DeleteData was passed. This will ALSO delete:")
        Write-Host ("    {0}" -f $i.CodexHome)   -ForegroundColor Yellow
        Write-Host ("    {0}" -f $i.UserDataDir) -ForegroundColor Yellow
        Warn2 'That directory holds the account login, sessions and history.'
        Warn2 'It is very likely shared with a CLI account of the same name.'
        Write-Host ''
        Write-Host ("  Type DELETE {0} to confirm: " -f $i.Name) -NoNewline -ForegroundColor Red
        if ((Read-Host).Trim() -ne ("DELETE {0}" -f $i.Name)) {
            Warn2 'Confirmation did not match. Profile data will be KEPT.'
            $script:doDelete = $false
        } else {
            $script:doDelete = $true
        }
    } else {
        $script:doDelete = $false
        Good ("Profile data will be KEPT: {0}" -f $i.CodexHome)
        Info  'Pass -DeleteData if you really want the CODEX_HOME removed too.'
    }

    if (-not (Confirm-Action -Message 'Remove the launcher?' -DefaultYes)) {
        Warn2 'Cancelled.'; Pause-Screen; return
    }

    Write-Host ''
    foreach ($f in @($i.Shortcut, $i.Launcher, $i.Icon)) {
        if ($f -and (Test-Path -LiteralPath $f)) { Remove-Item -LiteralPath $f -Force; Step "deleted $f" }
    }

    if ($script:doDelete) {
        foreach ($d in @($i.CodexHome, $i.UserDataDir)) {
            if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force; Step "deleted $d" }
        }
    } else {
        Info ("kept: {0}" -f $i.CodexHome)
        Info ("kept: {0}" -f $i.UserDataDir)
    }

    Save-Launchers -Items @($items | Where-Object { $_.Name -ne $i.Name })
    Write-Host ''
    Good "Removed '$($i.Name)'."
    Pause-Screen
}

# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------

function Start-Manager {
    while ($true) {
        $pkg = Get-CodexPackage
        $sub = if ($pkg) { "package {0}   |   {1} launcher(s)" -f $pkg.Version, @(Get-Launchers).Count }
               else       { 'no Codex package detected' }

        $menu = @(
            @{ Label = 'New launcher'; Hint = 'isolated CODEX_HOME + Electron data + shortcut' }
            @{ Label = 'List';         Hint = 'show package and managed launchers' }
            @{ Label = 'Remove';       Hint = 'delete a launcher (data kept unless -DeleteData)' }
        )

        switch (Show-Menu -Title 'Codex Desktop - MSIX Launchers' -Subtitle $sub -Items $menu -BackLabel 'Exit') {
            0  { Invoke-New }
            1  { Invoke-List }
            2  { Invoke-Remove }
            -1 { Clear-Host; return }
        }
    }
}

switch ($Action) {
    'New'    { Invoke-New -PresetName $Name -PresetHome $CodexHome }
    'List'   { Invoke-List }
    'Remove' { Invoke-Remove }
    default  { Start-Manager }
}
