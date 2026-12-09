@echo off
:: Restart-to-gbOS86.bat
:: Restarts the laptop straight into Googlebook OS (gbOS86), once (UEFI BootNext); the next normal restart goes back to
:: the usual order. Needs the UEFI entry "Googlebook OS (gbOS86)" (the one F12 lists; Setup-Boot-Menu.bat
:: creates it). Run as Administrator, or make a shortcut with Properties > Advanced > Run as administrator.

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo  ERROR: Administrator privileges required.
    echo  Right-click this file and choose 'Run as administrator'.
    echo.
    pause
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=[IO.File]::ReadAllText('%~f0'); iex $s.Substring($s.IndexOf('#'+'PS-START'))"
if %errorlevel% neq 0 (
    echo.
    pause
    exit /b 1
)
shutdown /r /t 0
exit /b 0

#PS-START
$label = 'Googlebook OS (gbOS86)'
$fwmgr = '{a5a30fa2-3d06-4e9f-b5f4-a01df9d1fcba}'
$lines = & bcdedit.exe /enum FIRMWARE /v
if ($LASTEXITCODE -ne 0) { Write-Host 'bcdedit /enum FIRMWARE failed:'; $lines | Write-Host; exit 1 }
$blocks = @(($lines -join "`n") -split "`n\s*`n" | Where-Object { $_.Contains($label) })
# Prefer the entry that starts the kernel directly; Windows may mirror an old blue-menu entry under the same name.
$gb = @(@($blocks | Where-Object { $_ -match '(?i)BOOTX64\.EFI' }) + $blocks |
        ForEach-Object { [regex]::Match($_, '\{[0-9a-fA-F-]{36}\}').Value } | Where-Object { $_ -and $_ -ne $fwmgr })
if (-not $gb) {
    Write-Host "FAILED: no UEFI entry named $label. Run Setup-Boot-Menu.bat as Administrator first."
    exit 1
}
& bcdedit.exe /set $fwmgr bootsequence $gb[0]
if ($LASTEXITCODE -ne 0) { Write-Host 'FAILED: bcdedit /set {fwbootmgr} bootsequence'; exit 1 }
Write-Host "Restarting into $label..."
exit 0
