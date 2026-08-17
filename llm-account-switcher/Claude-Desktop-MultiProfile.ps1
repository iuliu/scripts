<#
.SYNOPSIS
    End-to-end setup for multiple isolated Claude Desktop instances on Windows 11.

.DESCRIPTION
    Claude Desktop is an Electron app, so it honours --user-data-dir. Pointing each
    launcher at its own data directory gives a fully separate profile: account,
    chat history, MCP servers and settings.

    This script:
      * detects whether Claude Desktop is an MSIX (Store/WindowsApps) install or a
        standard per-user install
      * makes a launchable portable copy when the MSIX case requires it
        (Windows blocks running .exe files directly out of C:\Program Files\WindowsApps)
      * creates a desktop shortcut per instance with a generated, colour-coded icon
      * keeps a small registry of instances so it can re-sync them after Claude updates

    Your default install and %APPDATA%\Claude are never modified.

.PARAMETER Action
    Menu (default), New, Resync, List, Remove.

.EXAMPLE
    pwsh -ExecutionPolicy Bypass -File .\Claude-Desktop-MultiProfile.ps1

.EXAMPLE
    pwsh -ExecutionPolicy Bypass -File .\Claude-Desktop-MultiProfile.ps1 -Action Resync

.NOTES
    Admin rights are required only for MSIX installs (to read WindowsApps).
    This is process/profile isolation, not a security boundary - every instance still
    runs as your Windows user with full filesystem access.
#>

[CmdletBinding()]
param(
    [ValidateSet('Menu','New','Resync','List','Remove')]
    [string]$Action = 'Menu',

    [string]$Name,

    [string]$PortableRoot = 'C:\ClaudePortable'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

$Script:StateDir     = Join-Path $env:APPDATA 'ClaudeMultiInstance'
$Script:StateFile    = Join-Path $Script:StateDir 'instances.json'
$Script:IconDir      = Join-Path $Script:StateDir 'icons'
$Script:DesktopDir   = [Environment]::GetFolderPath('Desktop')
$Script:PortableRoot = $PortableRoot

$Script:Palette = @(
    @{ Name='Amber';   Hex='#D97757' },
    @{ Name='Teal';    Hex='#3E8F8F' },
    @{ Name='Indigo';  Hex='#5B6ABF' },
    @{ Name='Plum';    Hex='#8E5A8E' },
    @{ Name='Moss';    Hex='#6B8E4E' },
    @{ Name='Slate';   Hex='#5F6B75' },
    @{ Name='Crimson'; Hex='#B04A4A' }
)

# ---------------------------------------------------------------------------
# UI primitives
# ---------------------------------------------------------------------------

function Write-Rule   { param([int]$W=68) Write-Host ('  ' + ('-' * $W)) -ForegroundColor DarkGray }
function Write-Info   { param([string]$m) Write-Host "  [i] $m" -ForegroundColor Gray }
function Write-Good   { param([string]$m) Write-Host "  [+] $m" -ForegroundColor Green }
function Write-Warn2  { param([string]$m) Write-Host "  [!] $m" -ForegroundColor Yellow }
function Write-Bad    { param([string]$m) Write-Host "  [x] $m" -ForegroundColor Red }
function Write-Step   { param([string]$m) Write-Host "  --> $m" -ForegroundColor DarkCyan }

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
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][array]$Items,
        [string]$Subtitle  = '',
        [string]$BackLabel = 'Back'
    )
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
        Write-Bad 'Invalid selection.'
        Start-Sleep -Milliseconds 800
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

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------------------
# Install detection
# ---------------------------------------------------------------------------

function Get-ClaudeInstall {
    <#
        Returns: Type ('Standard' | 'MSIX' | 'None'), ExePath, Version, InstallRoot, Stable
        'Stable' = the exe path survives auto-updates (a versionless stub / portable copy).
    #>

    # --- Standard per-user (Squirrel-style) install ---------------------------
    $localRoot = Join-Path $env:LOCALAPPDATA 'AnthropicClaude'
    if (Test-Path -LiteralPath $localRoot) {

        # Versionless stub in the root - preferred, stable across updates.
        $stub = Get-ChildItem -LiteralPath $localRoot -Filter 'claude.exe' -File -ErrorAction SilentlyContinue |
                Select-Object -First 1
        if ($stub) {
            $appDir = Get-ChildItem -LiteralPath $localRoot -Directory -Filter 'app-*' -ErrorAction SilentlyContinue |
                      Sort-Object Name -Descending | Select-Object -First 1
            return [pscustomobject]@{
                Type        = 'Standard'
                ExePath     = $stub.FullName
                Version     = if ($appDir) { $appDir.Name -replace '^app-','' } else { 'unknown' }
                InstallRoot = $localRoot
                Stable      = $true
            }
        }

        # Otherwise the newest app-<version> folder.
        $appDir = Get-ChildItem -LiteralPath $localRoot -Directory -Filter 'app-*' -ErrorAction SilentlyContinue |
                  Sort-Object Name -Descending | Select-Object -First 1
        if ($appDir) {
            $exe = Get-ChildItem -LiteralPath $appDir.FullName -Filter 'claude.exe' -File -ErrorAction SilentlyContinue |
                   Select-Object -First 1
            if ($exe) {
                return [pscustomobject]@{
                    Type        = 'Standard'
                    ExePath     = $exe.FullName
                    Version     = $appDir.Name -replace '^app-',''
                    InstallRoot = $localRoot
                    Stable      = $false   # path changes on every update -> Resync needed
                }
            }
        }
    }

    # --- MSIX / Store install -------------------------------------------------
    $pkg = Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue |
           Where-Object { $_.InstallLocation } | Select-Object -First 1
    if ($pkg) {
        return [pscustomobject]@{
            Type        = 'MSIX'
            ExePath     = $null            # unreachable until copied out
            Version     = $pkg.Version
            InstallRoot = $pkg.InstallLocation
            Stable      = $false
        }
    }

    return [pscustomobject]@{
        Type = 'None'; ExePath = $null; Version = $null; InstallRoot = $null; Stable = $false
    }
}

function Find-PackageExe {
    param([Parameter(Mandatory)][string]$Root)

    foreach ($candidate in @((Join-Path $Root 'app'), $Root)) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        $exe = Get-ChildItem -LiteralPath $candidate -Filter '*laude*.exe' -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -notmatch 'crashpad|updater|squirrel|setup' } |
               Select-Object -First 1
        if ($exe) { return @{ SourceDir = $candidate; ExeName = $exe.Name } }
    }
    return $null
}

function Sync-PortableCopy {
    <# Mirrors the MSIX app payload into $PortableRoot. Returns the portable exe path. #>
    param([Parameter(Mandatory)]$Install)

    if (-not (Test-IsAdmin)) {
        throw "Administrator rights are required to read '$($Install.InstallRoot)'. Re-run this script as Administrator."
    }

    $found = Find-PackageExe -Root $Install.InstallRoot
    if (-not $found) { throw "Could not locate the Claude executable under $($Install.InstallRoot)" }

    Write-Step "Mirroring $($found.SourceDir)"
    Write-Step "      ->  $Script:PortableRoot"

    & robocopy $found.SourceDir $Script:PortableRoot /MIR /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    $code = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    if ($code -ge 8) { throw "robocopy failed with exit code $code" }

    $exe = Join-Path $Script:PortableRoot $found.ExeName
    if (-not (Test-Path -LiteralPath $exe)) { throw "Portable copy made but $exe is missing." }

    Write-Good "Portable copy ready: $exe  (version $($Install.Version))"
    return $exe
}

function Resolve-LaunchExe {
    <# Returns the exe path a shortcut should point at, creating the portable copy if needed. #>
    param([Parameter(Mandatory)]$Install, [switch]$ForceResync)

    switch ($Install.Type) {
        'Standard' {
            if (-not $Install.Stable) {
                Write-Warn2 'This install exposes only a versioned exe path (app-<version>).'
                Write-Warn2 'Shortcuts will need a Resync after each Claude Desktop update.'
            }
            return $Install.ExePath
        }
        'MSIX' {
            $existing = Get-ChildItem -LiteralPath $Script:PortableRoot -Filter '*laude*.exe' -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -notmatch 'crashpad|updater|squirrel|setup' } |
                        Select-Object -First 1
            if ($existing -and -not $ForceResync) {
                Write-Info "Using existing portable copy: $($existing.FullName)"
                return $existing.FullName
            }
            return (Sync-PortableCopy -Install $Install)
        }
        default { throw 'Claude Desktop was not found on this machine.' }
    }
}

# ---------------------------------------------------------------------------
# Instance registry
# ---------------------------------------------------------------------------

function Ensure-StateDir {
    foreach ($d in @($Script:StateDir, $Script:IconDir)) {
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    }
}

function Get-Instances {
    if (-not (Test-Path -LiteralPath $Script:StateFile)) { return @() }
    try {
        $data = Get-Content -LiteralPath $Script:StateFile -Raw | ConvertFrom-Json
        if ($null -eq $data) { return @() }
        return @($data)
    } catch {
        Write-Warn2 "Instance registry unreadable ($Script:StateFile). Treating as empty."
        return @()
    }
}

function Save-Instances {
    param([Parameter(Mandatory)][AllowEmptyCollection()][array]$Instances)
    Ensure-StateDir
    if ($Instances.Count -eq 0) {
        '[]' | Set-Content -LiteralPath $Script:StateFile -Encoding UTF8
    } else {
        ,$Instances | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Script:StateFile -Encoding UTF8
    }
}

# ---------------------------------------------------------------------------
# Icon generation (PNG-in-ICO, Vista+)
# ---------------------------------------------------------------------------

function New-InstanceIcon {
    <# Draws a rounded tile with the instance initial in the chosen colour. Returns .ico path or $null. #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Hex
    )

    Ensure-StateDir
    $icoPath = Join-Path $Script:IconDir ("{0}.ico" -f ($Name -replace '[^A-Za-z0-9._-]','_'))

    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop

        $size   = 256
        $bmp    = New-Object System.Drawing.Bitmap($size, $size)
        $g      = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode     = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $g.Clear([System.Drawing.Color]::Transparent)

        $color = [System.Drawing.ColorTranslator]::FromHtml($Hex)
        $brush = New-Object System.Drawing.SolidBrush($color)

        # Rounded square
        $r    = 44
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc(8, 8, $r, $r, 180, 90)
        $path.AddArc($size - 8 - $r, 8, $r, $r, 270, 90)
        $path.AddArc($size - 8 - $r, $size - 8 - $r, $r, $r, 0, 90)
        $path.AddArc(8, $size - 8 - $r, $r, $r, 90, 90)
        $path.CloseFigure()
        $g.FillPath($brush, $path)

        # Initial
        $letter = ($Name.Substring(0,1)).ToUpper()
        $font   = New-Object System.Drawing.Font('Segoe UI', 140, [System.Drawing.FontStyle]::Bold,
                                                 [System.Drawing.GraphicsUnit]::Pixel)
        $fmt    = New-Object System.Drawing.StringFormat
        $fmt.Alignment     = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $white  = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $g.DrawString($letter, $font, $white, (New-Object System.Drawing.RectangleF(0, 0, $size, $size)), $fmt)

        # Bitmap -> PNG bytes
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $png = $ms.ToArray()
        $ms.Dispose()

        foreach ($o in @($white, $font, $fmt, $path, $brush, $g, $bmp)) {
            if ($o -and $o.PSObject.Methods.Name -contains 'Dispose') { $o.Dispose() }
        }

        # ICO container: 6-byte ICONDIR + 16-byte ICONDIRENTRY + PNG payload
        $fs = [System.IO.File]::Create($icoPath)
        $bw = New-Object System.IO.BinaryWriter($fs)
        $bw.Write([uint16]0)            # reserved
        $bw.Write([uint16]1)            # type: icon
        $bw.Write([uint16]1)            # image count
        $bw.Write([byte]0)              # width  0 => 256
        $bw.Write([byte]0)              # height 0 => 256
        $bw.Write([byte]0)              # palette
        $bw.Write([byte]0)              # reserved
        $bw.Write([uint16]1)            # colour planes
        $bw.Write([uint16]32)           # bits per pixel
        $bw.Write([uint32]$png.Length)  # size of image data
        $bw.Write([uint32]22)           # offset of image data
        $bw.Write($png)
        $bw.Flush(); $bw.Dispose(); $fs.Dispose()

        return $icoPath
    }
    catch {
        Write-Warn2 "Could not generate a custom icon ($($_.Exception.Message)). Falling back to the Claude icon."
        return $null
    }
}

# ---------------------------------------------------------------------------
# Shortcut creation
# ---------------------------------------------------------------------------

function New-InstanceShortcut {
    param(
        [Parameter(Mandatory)][string]$ShortcutPath,
        [Parameter(Mandatory)][string]$ExePath,
        [Parameter(Mandatory)][string]$DataDir,
        [string]$IconPath,
        [string]$Description = 'Isolated Claude Desktop instance'
    )

    $shell = New-Object -ComObject WScript.Shell
    $sc    = $shell.CreateShortcut($ShortcutPath)
    $sc.TargetPath       = $ExePath
    $sc.Arguments        = ('--user-data-dir="{0}"' -f $DataDir)
    $sc.WorkingDirectory = (Split-Path -Parent $ExePath)
    $sc.Description      = $Description
    if ($IconPath -and (Test-Path -LiteralPath $IconPath)) { $sc.IconLocation = "$IconPath,0" }
    else { $sc.IconLocation = "$ExePath,0" }
    $sc.Save()

    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

function Show-InstallSummary {
    param([Parameter(Mandatory)]$Install)

    Write-Host '  DETECTED INSTALL' -ForegroundColor White
    Write-Rule
    switch ($Install.Type) {
        'Standard' {
            Write-Good 'Standard per-user install (no portable copy needed).'
            Write-Info  "Exe     : $($Install.ExePath)"
            Write-Info  "Version : $($Install.Version)"
            if (-not $Install.Stable) {
                Write-Warn2 'Versioned exe path - run Resync after each Claude update.'
            } else {
                Write-Good 'Versionless launcher stub - shortcuts survive updates.'
            }
        }
        'MSIX' {
            Write-Warn2 'MSIX / Store install detected.'
            Write-Info  "Package : $($Install.InstallRoot)"
            Write-Info  "Version : $($Install.Version)"
            Write-Info  'Windows blocks launching exes from WindowsApps, so a portable copy is required.'
            Write-Info  "Portable target: $Script:PortableRoot"
            if (-not (Test-IsAdmin)) {
                Write-Bad 'NOT running as Administrator - required to read WindowsApps.'
            }
        }
        default {
            Write-Bad 'Claude Desktop not found. Install it first, then re-run this script.'
        }
    }
    Write-Host ''
}

function Invoke-NewInstance {
    param([string]$PresetName)

    Clear-Host
    Write-Banner -Title 'New isolated Claude Desktop instance' `
                 -Subtitle 'Separate account, chat history, MCP servers and settings'

    $install = Get-ClaudeInstall
    Show-InstallSummary -Install $install
    if ($install.Type -eq 'None') { Pause-Screen; return }

    $existing = @(Get-Instances)
    if ($existing.Count) {
        Write-Info ('Existing managed instances: ' + (($existing | ForEach-Object { $_.Name }) -join ', '))
    }

    # --- name --------------------------------------------------------------
    $name = $PresetName
    while ($true) {
        if (-not $name) {
            Write-Host ''
            Write-Host '  Instance name (e.g. Work, Personal) - blank to cancel: ' -NoNewline -ForegroundColor Yellow
            $name = (Read-Host).Trim()
        }
        if (-not $name) { Write-Warn2 'Cancelled.'; Pause-Screen; return }
        if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]{0,23}$') {
            Write-Bad 'Use 1-24 chars: letters, digits, space, dot, dash, underscore.'
            $name = $null; continue
        }
        if ($existing | Where-Object { $_.Name -ieq $name }) {
            Write-Bad "An instance named '$name' is already registered."
            $name = $null; continue
        }
        break
    }

    $slug    = ($name -replace '[^A-Za-z0-9._-]','-')
    $dataDir = Join-Path $env:APPDATA ("Claude-$slug")
    $lnkPath = Join-Path $Script:DesktopDir ("Claude $name.lnk")

    if (Test-Path -LiteralPath $dataDir) {
        Write-Warn2 "Data directory already exists and will be reused: $dataDir"
    }

    # --- colour ------------------------------------------------------------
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

    # --- plan --------------------------------------------------------------
    Write-Host ''
    Write-Rule
    Write-Host '  Plan:' -ForegroundColor White
    Write-Host "    data dir : $dataDir"        -ForegroundColor Gray
    Write-Host "    shortcut : $lnkPath"        -ForegroundColor Gray
    Write-Host "    icon     : $($colour.Name) tile with '$(($name.Substring(0,1)).ToUpper())'" -ForegroundColor Gray
    if ($install.Type -eq 'MSIX') {
        Write-Host "    portable : $Script:PortableRoot (created/refreshed)" -ForegroundColor Gray
    }
    Write-Rule

    if (-not (Confirm-Action -Message 'Proceed?' -DefaultYes)) { Write-Warn2 'Cancelled.'; Pause-Screen; return }

    Write-Host ''
    try {
        $exe = Resolve-LaunchExe -Install $install
    } catch {
        Write-Bad $_.Exception.Message
        Pause-Screen; return
    }

    New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
    Write-Step "Data directory ready: $dataDir"

    $ico = New-InstanceIcon -Name $name -Hex $colour.Hex
    if ($ico) { Write-Step "Icon generated: $ico" }

    New-InstanceShortcut -ShortcutPath $lnkPath -ExePath $exe -DataDir $dataDir `
                         -IconPath $ico -Description "Claude Desktop - $name profile"
    Write-Step "Shortcut created: $lnkPath"

    $all = @($existing) + @([pscustomobject]@{
        Name        = $name
        DataDir     = $dataDir
        Shortcut    = $lnkPath
        Icon        = $ico
        Colour      = $colour.Name
        ExePath     = $exe
        InstallType = $install.Type
        Created     = (Get-Date).ToString('o')
    })
    Save-Instances -Instances $all

    Write-Host ''
    Write-Good "Instance '$name' is ready."
    Write-Host ''
    Write-Host '  FIRST LOGIN - do this exactly:' -ForegroundColor White
    Write-Rule
    Write-Host '    1. Close ALL Claude windows. Check the tray (^ near the clock) and' -ForegroundColor Gray
    Write-Host '       end any leftover claude.exe in Task Manager.'                    -ForegroundColor Gray
    Write-Host "    2. Open ONLY the new 'Claude $name' shortcut and sign in."           -ForegroundColor Gray
    Write-Host '    3. Then open your normal Claude - it keeps its own account.'         -ForegroundColor Gray
    Write-Rule
    Write-Warn2 'Login opens the browser and returns via a claude:// deep link, which goes to'
    Write-Warn2 'whichever instance is open. If several are open, both end up on one account.'
    Write-Host ''
    Write-Info  'Each instance is a full Electron process - budget ~400-800 MB RAM each.'
    Pause-Screen
}

function Invoke-Resync {
    Clear-Host
    Write-Banner -Title 'Re-sync after a Claude Desktop update' `
                 -Subtitle 'Refreshes the portable copy and repoints every shortcut'

    $install = Get-ClaudeInstall
    Show-InstallSummary -Install $install
    if ($install.Type -eq 'None') { Pause-Screen; return }

    $instances = @(Get-Instances)
    if (-not $instances.Count) {
        Write-Warn2 'No managed instances registered - nothing to re-sync.'
        Pause-Screen; return
    }

    Write-Info ("Will update {0} shortcut(s): {1}" -f $instances.Count, (($instances | ForEach-Object { $_.Name }) -join ', '))
    if (-not (Confirm-Action -Message 'Proceed?' -DefaultYes)) { Write-Warn2 'Cancelled.'; Pause-Screen; return }

    Write-Host ''
    try {
        $exe = Resolve-LaunchExe -Install $install -ForceResync
    } catch {
        Write-Bad $_.Exception.Message
        Pause-Screen; return
    }

    $updated = @()
    foreach ($inst in $instances) {
        if (-not (Test-Path -LiteralPath $inst.DataDir)) {
            New-Item -ItemType Directory -Force -Path $inst.DataDir | Out-Null
            Write-Warn2 "Recreated missing data dir for '$($inst.Name)'."
        }

        $icon = $inst.Icon
        if (-not ($icon -and (Test-Path -LiteralPath $icon))) {
            $pal  = $Script:Palette | Where-Object { $_.Name -eq $inst.Colour } | Select-Object -First 1
            if (-not $pal) { $pal = $Script:Palette[0] }
            $icon = New-InstanceIcon -Name $inst.Name -Hex $pal.Hex
        }

        New-InstanceShortcut -ShortcutPath $inst.Shortcut -ExePath $exe -DataDir $inst.DataDir `
                             -IconPath $icon -Description "Claude Desktop - $($inst.Name) profile"
        Write-Step "Repointed '$($inst.Name)' -> $exe"

        $inst.ExePath     = $exe
        $inst.Icon        = $icon
        $inst.InstallType = $install.Type
        $updated += $inst
    }

    Save-Instances -Instances $updated
    Write-Host ''
    Write-Good "Re-sync complete ($($updated.Count) instance(s), Claude version $($install.Version))."
    Write-Info  'Sessions and logins are untouched - only the executable path changed.'
    Pause-Screen
}

function Invoke-ListInstances {
    Clear-Host
    Write-Banner -Title 'Managed Claude Desktop instances'

    $install = Get-ClaudeInstall
    Show-InstallSummary -Install $install

    $instances = @(Get-Instances)
    Write-Host '  INSTANCES' -ForegroundColor White
    Write-Rule
    if (-not $instances.Count) {
        Write-Host '   (none)' -ForegroundColor DarkGray
    } else {
        foreach ($i in $instances) {
            $lnkOk  = Test-Path -LiteralPath $i.Shortcut
            $dataOk = Test-Path -LiteralPath $i.DataDir
            $stale  = ($install.ExePath -and $i.ExePath -ne $install.ExePath -and $install.Type -eq 'Standard')

            Write-Host ("   {0}" -f $i.Name) -ForegroundColor White
            Write-Host ("     data     : {0} {1}" -f $i.DataDir,  $(if ($dataOk) { '' } else { '(MISSING)' })) -ForegroundColor Gray
            Write-Host ("     shortcut : {0} {1}" -f $i.Shortcut, $(if ($lnkOk)  { '' } else { '(MISSING)' })) -ForegroundColor Gray
            Write-Host ("     exe      : {0}" -f $i.ExePath) -ForegroundColor $(if ($stale) { 'Yellow' } else { 'Gray' })
            if ($stale) { Write-Host '                (stale - run Resync)' -ForegroundColor Yellow }
        }
    }

    Write-Host ''
    Write-Info "Registry : $Script:StateFile"
    Write-Info "Default (unmanaged) profile stays at: $(Join-Path $env:APPDATA 'Claude')"
    Pause-Screen
}

function Invoke-RemoveInstance {
    Clear-Host
    Write-Banner -Title 'Remove an instance'

    $instances = @(Get-Instances)
    if (-not $instances.Count) { Write-Warn2 'No managed instances.'; Pause-Screen; return }

    $items = $instances | ForEach-Object {
        @{ Label = ('{0,-20} {1}' -f $_.Name, $_.Colour); Hint = $_.DataDir }
    }
    $idx = Show-Menu -Title 'Select an instance to remove' -Items $items -BackLabel 'Cancel'
    if ($idx -lt 0) { return }

    $inst = $instances[$idx]

    Clear-Host
    Write-Banner -Title "Remove: $($inst.Name)"
    Write-Rule
    Write-Host '  Will delete:' -ForegroundColor White
    Write-Host "    shortcut : $($inst.Shortcut)" -ForegroundColor Gray
    Write-Host "    icon     : $($inst.Icon)"     -ForegroundColor Gray
    Write-Rule
    Write-Warn2 "Its profile data at $($inst.DataDir) contains the login and chat history."

    $keepData = -not (Confirm-Action -Message 'Also delete the profile data directory?')
    if (-not $keepData) {
        Write-Host ''
        Write-Host "  Type the instance name to confirm data deletion: " -NoNewline -ForegroundColor Yellow
        if ((Read-Host).Trim() -ne $inst.Name) {
            Write-Warn2 'Name did not match - data will be KEPT.'
            $keepData = $true
        }
    }

    if (-not (Confirm-Action -Message 'Proceed with removal?')) { Write-Warn2 'Cancelled.'; Pause-Screen; return }

    Write-Host ''
    foreach ($p in @($inst.Shortcut, $inst.Icon)) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            Remove-Item -LiteralPath $p -Force
            Write-Step "Deleted $p"
        }
    }

    if ($keepData) {
        Write-Info "Profile data KEPT at $($inst.DataDir)"
    } elseif (Test-Path -LiteralPath $inst.DataDir) {
        Remove-Item -LiteralPath $inst.DataDir -Recurse -Force
        Write-Step "Deleted $($inst.DataDir)"
    }

    Save-Instances -Instances @($instances | Where-Object { $_.Name -ne $inst.Name })
    Write-Host ''
    Write-Good "Removed '$($inst.Name)'."
    Pause-Screen
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

function Start-Manager {
    while ($true) {
        $install = Get-ClaudeInstall
        $count   = @(Get-Instances).Count
        $sub     = "{0} instance(s)   |   install: {1} {2}" -f $count, $install.Type, $install.Version

        $items = @(
            @{ Label = 'New instance';   Hint = 'isolated profile + desktop shortcut with its own icon' }
            @{ Label = 'Re-sync';        Hint = 'run after a Claude Desktop update' }
            @{ Label = 'List';           Hint = 'show detected install and managed instances' }
            @{ Label = 'Remove';         Hint = 'delete a shortcut, optionally its profile data' }
        )

        switch (Show-Menu -Title 'Claude Desktop - Multi-Profile Setup' -Subtitle $sub -Items $items -BackLabel 'Exit') {
            0  { Invoke-NewInstance }
            1  { Invoke-Resync }
            2  { Invoke-ListInstances }
            3  { Invoke-RemoveInstance }
            -1 { Clear-Host; return }
        }
    }
}

switch ($Action) {
    'New'    { Invoke-NewInstance -PresetName $Name }
    'Resync' { Invoke-Resync }
    'List'   { Invoke-ListInstances }
    'Remove' { Invoke-RemoveInstance }
    default  { Start-Manager }
}
