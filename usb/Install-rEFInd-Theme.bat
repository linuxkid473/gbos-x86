@echo off
:: Install-rEFInd-Theme.bat
:: Installs a rEFInd theme for the gbOS86 + Windows startup menu (after Setup-Boot-Menu.bat). Run as Administrator.
::
:: Put the theme folder in a "themes" folder next to this file (themes\<Name>\theme.conf). The script:
::  1. copies themes\<Name>\ to \EFI\refind\themes\<Name>\ on the EFI partition,
::  2. puts "include themes/<Name>/theme.conf" at the top of \EFI\refind\refind.conf (replacing another theme's
::     include), so the settings below it in refind.conf still win,
::  3. switches the Windows and gbOS86 menu icons to the theme's (os_win11/os_win/os_win8, os_gbos86/os_android/os_chrome) if they
::     still point at rEFInd's default icons.
:: menuentry blocks inside the theme.conf are commented out: themes often ship the author's own entries.
:: Undo: delete the include line in refind.conf.

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo  ERROR: Administrator privileges required.
    echo  Right-click this file and choose 'Run as administrator'.
    echo.
    pause
    exit /b 1
)

set "GBOS_DIR=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=[IO.File]::ReadAllText('%~f0'); iex $s.Substring($s.IndexOf('#'+'PS-START'))"
set RC=%errorlevel%
echo.
pause
exit /b %RC%

#PS-START
$ErrorActionPreference = 'Stop'

# Comment out menuentry { ... } blocks (brace depth), keep everything else.
function Remove-MenuEntries([string]$text) {
    $out = New-Object Collections.Generic.List[string]; $depth = 0; $in = $false
    foreach ($l in ($text -split "`r?`n")) {
        if (-not $in -and $l -match '^\s*menuentry\b') { $in = $true; $depth = 0 }
        if ($in) {
            $depth += ([regex]::Matches($l, '\{')).Count - ([regex]::Matches($l, '\}')).Count
            $out.Add('#' + $l)
            if ($depth -le 0 -and $l -match '\}') { $in = $false }
        } else { $out.Add($l) }
    }
    $out -join "`r`n"
}

$themes = @(Get-ChildItem -LiteralPath (Join-Path $env:GBOS_DIR 'themes') -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'theme.conf') })
if ($themes.Count -ne 1) {
    Write-Host "FAILED: put exactly one theme folder (with theme.conf) in $($env:GBOS_DIR)themes\"; exit 1
}
$theme = $themes[0]; $name = $theme.Name
if ($name -notmatch '^[A-Za-z0-9._-]+$') { Write-Host "FAILED: rename the theme folder '$name' to letters, digits, . _ - only."; exit 1 }
Write-Host ''
Write-Host "Installing the rEFInd theme $name..."

$letter = [char[]](90..68) | Where-Object { -not (Test-Path "${_}:\") } | Select-Object -First 1
if (-not $letter) { Write-Host 'FAILED: no free drive letter to open the EFI partition.'; exit 1 }
& mountvol.exe "${letter}:" /S
if ($LASTEXITCODE -ne 0) { Write-Host 'FAILED: could not open the EFI partition (mountvol /S).'; exit 1 }
try {
    $rf = "${letter}:\EFI\refind"
    $conf = "$rf\refind.conf"
    if (-not (Test-Path -LiteralPath $conf)) { Write-Host 'FAILED: rEFInd is not installed; run Setup-Boot-Menu.bat first.'; exit 1 }

    # 1. Copy the theme (fresh copy; its theme.conf without the author's menu entries).
    $dst = "$rf\themes\$name"
    if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
    New-Item -ItemType Directory -Force -Path "$rf\themes" | Out-Null
    Copy-Item -LiteralPath $theme.FullName -Destination "$rf\themes\" -Recurse -Force
    Remove-Item -LiteralPath "$dst\.git" -Recurse -Force -ErrorAction SilentlyContinue
    $tc = Remove-MenuEntries ([IO.File]::ReadAllText("$dst\theme.conf"))
    [IO.File]::WriteAllText("$dst\theme.conf", $tc, (New-Object Text.UTF8Encoding($false)))
    Write-Host "Copied to \EFI\refind\themes\$name\"

    # 2. One include line, at the top.
    $copy = "$conf.before-theme"
    if (-not (Test-Path -LiteralPath $copy)) { Copy-Item -LiteralPath $conf -Destination $copy }
    $lines = @([IO.File]::ReadAllLines($conf) | Where-Object { $_ -notmatch '^\s*include\s+themes/' })
    $lines = @("include themes/$name/theme.conf", '') + $lines

    # 3. Theme icons for our two entries, if they still use rEFInd's default icons.
    # Icon folder: icons (most themes) or icons128 (themes that ship several sizes).
    $iconDir = @('icons', 'icons128') | Where-Object { Test-Path -LiteralPath "$dst\$_" } | Select-Object -First 1
    $icons = "$dst\$iconDir"
    $win = @('os_win11.png', 'os_win.png', 'os_win8.png', 'os_windows.png') | Where-Object { Test-Path -LiteralPath "$icons\$_" } | Select-Object -First 1
    $gb  = @('os_gbos86.png', 'os_android.png', 'os_chrome.png') | Where-Object { Test-Path -LiteralPath "$icons\$_" } | Select-Object -First 1
    $lines = $lines | ForEach-Object {
        if ($win -and $_ -match '^\s*icon\s+\\EFI\\refind\\(icons|themes\\[^\\]+\\icons[^\\]*)\\os_win[^\\]*\.png\s*$') { "    icon   \EFI\refind\themes\$name\$iconDir\$win" }
        elseif ($gb -and $_ -match '^\s*icon\s+\\EFI\\refind\\(icons|themes\\[^\\]+\\icons[^\\]*)\\os_(chrome|android|gbos86)\.png\s*$') { "    icon   \EFI\refind\themes\$name\$iconDir\$gb" }
        else { $_ }
    }
    [IO.File]::WriteAllLines($conf, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
    Write-Host "refind.conf now includes themes/$name/theme.conf (previous version: refind.conf.before-theme)"
} finally {
    & mountvol.exe "${letter}:" /D | Out-Null
}

Write-Host ''
Write-Host "Done. Restart to see the $name theme."
exit 0
