@echo off
:: Setup-Boot-Menu.bat
:: Sets up the startup menu of a gbOS86 + Windows dual boot. Run it as Administrator in Windows.
::
:: Windows Boot Manager (the blue menu) cannot start the gbOS86 kernel (Status 0xc000007b), so the menu is rEFInd:
::  1. copies the refind folder next to this file to \EFI\refind\ on the EFI partition (an existing refind.conf
::     is kept, so your own changes survive),
::  2. UEFI boot entries: "rEFInd" first in the startup order, and "Googlebook OS (gbOS86)" -> \EFI\gbos86\BOOTX64.EFI
::     for F12 (created if missing),
::  3. removes the gbOS86 items earlier versions put in the Windows blue menu (they never worked), so Windows
::     starts straight away when picked in rEFInd.
:: Running it again is harmless (e.g. after a Windows update put Windows Boot Manager first again).
:: Undo: run "bcdedit /set {fwbootmgr} displayorder {bootmgr} /addfirst" as Administrator (Windows first again).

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
$gbLabel = 'Googlebook OS (gbOS86)'
$kernel  = '\EFI\gbos86\BOOTX64.EFI'
$rfLabel = 'rEFInd'
$refind  = '\EFI\refind\refind_x64.efi'
$bootmgr = '{9dea862c-5cdd-4e70-acc1-f32b344d4795}'
$fwmgr   = '{a5a30fa2-3d06-4e9f-b5f4-a01df9d1fcba}'

# bcdedit output is localized; only the GUIDs, our label and paths are matched. Blocks are separated by blank lines.
function Get-Entries($type) {
    $lines = & bcdedit.exe /enum $type /v
    if ($LASTEXITCODE -ne 0) { Write-Host "bcdedit /enum $type failed:"; $lines | Write-Host; exit 1 }
    ($lines -join "`n") -split "`n\s*`n" | ForEach-Object {
        [pscustomobject]@{ Id = [regex]::Match($_, '\{[0-9a-fA-F-]{36}\}').Value; Text = $_ }
    } | Where-Object { $_.Id }
}

# UEFI variables (Boot####, BootOrder) through kernel32; needs SeSystemEnvironmentPrivilege (admin).
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class GbUefi {
  const string G = "{8BE4DF61-93CA-11D2-AA0D-00E098032B8C}";
  [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern uint GetFirmwareEnvironmentVariableExW(string n, string g, byte[] b, uint s, out uint a);
  [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern bool SetFirmwareEnvironmentVariableExW(string n, string g, byte[] b, uint s, uint a);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr h, uint acc, out IntPtr t);
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool LookupPrivilegeValueW(string s, string n, out long l);
  [StructLayout(LayoutKind.Sequential, Pack=4)] struct TP { public int Count; public long Luid; public int Attr; }
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr t, bool d, ref TP n, int l, IntPtr p, IntPtr r);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  public static bool Enable() {
    IntPtr t; if (!OpenProcessToken(GetCurrentProcess(), 0x28, out t)) return false;
    TP p = new TP(); p.Count = 1; p.Attr = 2;
    if (!LookupPrivilegeValueW(null, "SeSystemEnvironmentPrivilege", out p.Luid)) return false;
    return AdjustTokenPrivileges(t, false, ref p, 0, IntPtr.Zero, IntPtr.Zero) && Marshal.GetLastWin32Error() == 0;
  }
  public static byte[] Get(string n) {
    byte[] b = new byte[65536]; uint a;
    uint r = GetFirmwareEnvironmentVariableExW(n, G, b, (uint)b.Length, out a);
    if (r == 0) return null; byte[] o = new byte[r]; Array.Copy(b, o, r); return o;
  }
  public static void Set(string n, byte[] d) {
    if (!SetFirmwareEnvironmentVariableExW(n, G, d, (uint)d.Length, 7))
      throw new Exception("writing UEFI variable " + n + " failed, error " + Marshal.GetLastWin32Error());
  }
}
"@

# EFI_LOAD_OPTION description (UTF-16 after the 4-byte attributes and 2-byte path length).
function Get-OptionLabel([byte[]]$b) {
    if (-not $b -or $b.Length -lt 8) { return '' }
    $end = 6; while ($end + 1 -lt $b.Length -and ($b[$end] -ne 0 -or $b[$end + 1] -ne 0)) { $end += 2 }
    [Text.Encoding]::Unicode.GetString($b, 6, $end - 6)
}

# Does a load option's device path contain this file path (any case)?
function Test-OptionPath([byte[]]$b, $path) {
    $b -and $b.Length -gt 6 -and [Text.Encoding]::Unicode.GetString($b, 6, $b.Length - 6).IndexOf($path, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

# EFI_LOAD_OPTION: active, HD(partition) / File(path) / End.
function New-LoadOption($partNumber, $startLba, $sizeLba, [Guid]$partGuid, $desc, $path) {
    $hd = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($hd)
    $w.Write([byte]4); $w.Write([byte]1); $w.Write([uint16]42)
    $w.Write([uint32]$partNumber); $w.Write([uint64]$startLba); $w.Write([uint64]$sizeLba)
    $w.Write($partGuid.ToByteArray()); $w.Write([byte]2); $w.Write([byte]2)
    $p = [Text.Encoding]::Unicode.GetBytes($path + [char]0)
    $w.Write([byte]4); $w.Write([byte]4); $w.Write([uint16](4 + $p.Length)); $w.Write($p)
    $w.Write([byte]0x7f); $w.Write([byte]0xff); $w.Write([uint16]4); $w.Flush()
    $dp = $hd.ToArray()
    $o = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($o)
    $w.Write([uint32]1); $w.Write([uint16]$dp.Length)
    $w.Write([Text.Encoding]::Unicode.GetBytes($desc + [char]0)); $w.Write($dp); $w.Flush()
    $o.ToArray()
}


# Boot#### named $label whose path contains $path; created on the system EFI partition if missing. Returns its number.
function Set-BootEntry($label, $path, $esp, $sector) {
    for ($n = 0; $n -le 0xff; $n++) {
        $o = [GbUefi]::Get(('Boot{0:X4}' -f $n))
        if ((Get-OptionLabel $o) -eq $label -and (Test-OptionPath $o $path)) { return $n }
    }
    for ($n = 0; $n -le 0xffff; $n++) { if (-not [GbUefi]::Get(('Boot{0:X4}' -f $n))) { break } }
    $opt = New-LoadOption $esp.PartitionNumber ($esp.Offset / $sector) ($esp.Size / $sector) ([Guid]$esp.Guid) $label $path
    [GbUefi]::Set(('Boot{0:X4}' -f $n), $opt)
    Write-Host ('Created UEFI boot entry Boot{0:X4} "{1}" -> {2}' -f $n, $label, $path)
    return $n
}

if ($env:GBOS_BOOTMENU_TEST) { return }

Write-Host ''
Write-Host 'Setting up the rEFInd startup menu (Windows + gbOS86)...'

# 1. Copy rEFInd to the EFI partition Windows started from (mountvol /S).
$src = Join-Path $env:GBOS_DIR 'refind'
if (-not (Test-Path -LiteralPath (Join-Path $src 'refind_x64.efi'))) {
    Write-Host "FAILED: the refind folder (with refind_x64.efi) must be next to this file in $env:GBOS_DIR"; exit 1
}
$letter = [char[]](90..68) | Where-Object { -not (Test-Path "${_}:\") } | Select-Object -First 1
if (-not $letter) { Write-Host 'FAILED: no free drive letter to open the EFI partition.'; exit 1 }
& mountvol.exe "${letter}:" /S
if ($LASTEXITCODE -ne 0) { Write-Host 'FAILED: could not open the EFI partition (mountvol /S).'; exit 1 }
try {
    foreach ($f in $kernel, '\EFI\Microsoft\Boot\bootmgfw.efi') {
        if (-not (Test-Path -LiteralPath "${letter}:$f")) { Write-Host "FAILED: $f is not on the EFI partition Windows started from."; exit 1 }
    }
    $dst = "${letter}:\EFI\refind"
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Get-ChildItem -LiteralPath $src | Where-Object { $_.Name -ne 'refind.conf' } |
        ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $dst -Recurse -Force }
    if (Test-Path -LiteralPath "$dst\refind.conf") { Write-Host 'Kept the existing \EFI\refind\refind.conf' }
    else { Copy-Item -LiteralPath (Join-Path $src 'refind.conf') -Destination $dst; Write-Host 'Copied rEFInd to \EFI\refind\' }
    # Left over from an earlier attempt at the blue menu.
    Remove-Item -LiteralPath "${letter}:\EFI\gbos86\gbos86ldr.efi" -Force -ErrorAction SilentlyContinue
} finally {
    & mountvol.exe "${letter}:" /D | Out-Null
}

# 2. UEFI boot entries: rEFInd first, gbOS86 present (F12).
if (-not [GbUefi]::Enable()) { Write-Host 'FAILED: could not get the privilege to change UEFI boot entries.'; exit 1 }
$espType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$esps = @(Get-Partition | Where-Object { $_.GptType -eq $espType })
$sysDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':'))).DiskNumber
$esp = @($esps | Where-Object { $_.IsSystem }) + @($esps | Where-Object { $_.DiskNumber -eq $sysDisk }) + $esps | Select-Object -First 1
if (-not $esp) { Write-Host 'FAILED: no EFI system partition found.'; exit 1 }
$sector = (Get-Disk -Number $esp.DiskNumber).LogicalSectorSize
$gbNum = Set-BootEntry $gbLabel $kernel $esp $sector
$rfNum = Set-BootEntry $rfLabel $refind $esp $sector
$orderBytes = [GbUefi]::Get('BootOrder')
$order = New-Object Collections.Generic.List[uint16]
$order.Add([uint16]$rfNum)
if ($orderBytes) {
    for ($i = 0; $i + 1 -lt $orderBytes.Length; $i += 2) {
        $v = [BitConverter]::ToUInt16($orderBytes, $i); if (-not $order.Contains($v)) { $order.Add($v) }
    }
}
if (-not $order.Contains([uint16]$gbNum)) { $order.Add([uint16]$gbNum) }
$b = New-Object byte[] ($order.Count * 2)
for ($i = 0; $i -lt $order.Count; $i++) { [BitConverter]::GetBytes($order[$i]).CopyTo($b, $i * 2) }
[GbUefi]::Set('BootOrder', $b)
Write-Host ('Startup order: rEFInd (Boot{0:X4}) first' -f $rfNum)

# 3. Take gbOS86 out of the Windows blue menu (it fails there): copied {bootmgr} entries and firmware entries.
foreach ($e in Get-Entries 'BOOTMGR') {
    if ($e.Id -ne $bootmgr -and $e.Text.Contains($gbLabel)) {
        & bcdedit.exe /delete $e.Id | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host "Removed the old Windows menu entry $($e.Id)" }
    }
}
# Anything else in the blue menu that is not a Windows loader goes too (it showed gbOS86 under its own GUID once
# the named entries were gone). With only Windows left, Windows starts without showing the blue menu.
$winIds = @(Get-Entries 'OSLOADER' | ForEach-Object { $_.Id })
$mgrText = (Get-Entries 'BOOTMGR' | Where-Object { $_.Id -eq $bootmgr } | Select-Object -First 1).Text
$shown = @()
if ($mgrText) {
    $m = [regex]::Match($mgrText, '(?s)\ndisplayorder\s+(.*?)(\n\S|$)')
    if ($m.Success) { $shown = @([regex]::Matches($m.Groups[1].Value, '\{[0-9a-fA-F-]{36}\}') | ForEach-Object { $_.Value }) }
}
# Safety: never touch the menu if no Windows loader was found (it would remove Windows itself).
if (-not $winIds) { $shown = @() }
foreach ($g in $shown) {
    if ($winIds -notcontains $g) {
        & bcdedit.exe /displayorder $g /remove | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host "Removed $g from the Windows blue menu" }
    }
}

Write-Host ''
Write-Host 'Done. At power-on rEFInd now shows Windows and Googlebook OS (gbOS86); Windows starts after 5 seconds.'
Write-Host 'Change the menu in \EFI\refind\refind.conf on the EFI partition (kept when this file runs again).'
Write-Host 'Undo (Windows first again): bcdedit /set {fwbootmgr} displayorder {bootmgr} /addfirst'
exit 0
