# MacBook Air 2018 (Apple T2)

gbOS86 runs on a **MacBook Air 2018** (`MacBookAir8,1`: Core i5-8210Y, 8 GB, T2 chip), from a stick or installed next to macOS. It is the
only Mac tried so far. Other Intel Macs with a T2 chip use the same drivers, but nobody has reported one.

A Mac needs four things that other laptops do not:

1. a kernel with the T2 drivers ([The kernel](#the-kernel));
2. its startup security turned down once;
3. rEFInd as the startup menu, because Apple's own menu passes no options to the kernel;
4. Wi-Fi firmware copied from its own macOS. Apple owns it, so gbOS86 cannot ship it. Never commit or share these files.

## What works

| Part | State |
|---|---|
| Screen (2560×1600), Intel graphics, brightness | Works |
| Keyboard, trackpad, media keys | Works |
| Battery level | Works |
| Wi-Fi, 2.4 and 5 GHz | Works with the firmware from macOS |
| Bluetooth | Works |
| Speakers and volume | Works |
| Sleep | Works, and wakes in about 2 seconds ([Sleep](#sleep)) |
| Webcam | Works in the camera app; the pointer lags slightly meanwhile. Video calls not tried |
| Headphone jack, microphone | Not tried |
| Touch ID | No Linux driver |

Also not tried: erasing macOS with a full clean install, and starting a Mac with Secure Boot through the stick's own startup files
([secure-boot.md](secure-boot.md)). Those pass no options to the kernel.

## The kernel

It must be built with `kernel/t2linux/`, which `kernel/build_kernel.sh` does by itself. To see whether a kernel has the T2 drivers:

```bash
python3 tools/extract_ikconfig.py usb/out/BOOTX64.EFI | grep CONFIG_T2BCE_CORE
```

This prints `CONFIG_T2BCE_CORE=m`, or nothing if they are missing. The Mac then stops before the first line of text appears.

> **Before you install an update on a Mac** (Updater app or another stick), check that its kernel has the T2 drivers. Otherwise gbOS86 no
> longer starts on it. macOS is not affected, and *Update* from the stick you installed with puts a working kernel back. (If the update also
> brought a newer Googlebook OS, the installer warns you before it goes back.)

## Set it up

### 1. Prepare the stick

Make the stick as for any other laptop (*Install gbOS86 on a laptop*). Then put rEFInd in front of the kernel on its `GBOS` volume. On a Mac:

```bash
cd /Volumes/GBOS
mkdir -p EFI/gbos86
cp EFI/BOOT/BOOTX64.EFI EFI/gbos86/BOOTX64.EFI     # the kernel
cp refind/refind_x64.efi EFI/BOOT/BOOTX64.EFI
cp -R refind/icons EFI/BOOT/
```

and save this as `EFI/BOOT/refind.conf`:

```ini
timeout 3
use_nvram false
scanfor manual
default_selection 1
showtools reboot, shutdown

menuentry "gbOS86" {
    icon    \EFI\BOOT\icons\os_chrome.png
    loader  \EFI\gbos86\BOOTX64.EFI
    options "quiet loglevel=3 iommu=pt"
}

menuentry "gbOS86 (show kernel messages, slow)" {
    icon    \EFI\BOOT\icons\os_linux.png
    loader  \EFI\gbos86\BOOTX64.EFI
    options "earlycon=efifb loglevel=7 iommu=pt"
}
```

`iommu=pt` is what [t2linux](https://wiki.t2linux.org/guides/postinstall/) tells every T2 owner to use. gbOS86 has not been tested without it.

### 2. Allow the stick to start

Once per Mac: start it holding **⌘R**, open **Utilities → Startup Security Utility**, and choose **No Security** and
**Allow booting from external or removable media**.

### 3. Copy the Wi-Fi firmware

macOS keeps it in `/usr/share/firmware/wifi/` (the MacBook Air 2018 uses `C-4355__s-C1`), under names Linux does not know. The
`firmware.sh` script from the [t2linux Wi-Fi guide](https://wiki.t2linux.org/guides/wifi-bluetooth/) renames the files. Put its result in
`gbos/firmware/brcm/` on the `GBOS` volume. For this Mac:

```text
brcmfmac4355c1-pcie.apple,hawaii.bin
brcmfmac4355c1-pcie.apple,hawaii.clm_blob
brcmfmac4355c1-pcie.apple,hawaii.txcap_blob
brcmfmac4355c1-pcie.apple,hawaii-YSBC-m-2.3.txt
brcmfmac4355c1-pcie.apple,hawaii-YSBC-m-2.5.txt
brcmfmac4355c1-pcie.apple,hawaii-YSBC-u-4.1.txt
brcmfmac4355c1-pcie.apple,hawaii-YSBC-u-4.3.txt
```

- The stick's file system has no links, and the script makes some: copy with `cp -RL`.
- Keep the files on the stick. Every update replaces the whole `firmware` folder on the Mac, and one from the Updater app does not have
  them: Wi-Fi is then gone until you run *Update* from this stick.

### 4. Make room next to macOS

Back up first. Shrink macOS's part from inside macOS, never from Linux:

```bash
diskutil apfs resizeContainer disk0s2 limits        # the smallest size possible; changes nothing
sudo diskutil apfs resizeContainer disk0s2 <size>g  # the new size of macOS's part
```

gbOS86 needs at least 21 GB of free space; 40 GB or more leaves room for apps. If macOS cannot shrink far enough, its local backups are
often the reason: `sudo tmutil thinlocalsnapshots / 10000000000 4` removes them.

### 5. Install

1. Start the Mac with the stick in, holding **Option (⌥)**, and choose **EFI Boot**. If there are two, the right one opens rEFInd's menu.
2. Start **gbOS86**, then choose **Install or update** (press **2**, or the arrow keys and Enter) and the disk `/dev/nvme0n1`.
3. Check the list: two partitions of macOS and the free space. Choose **1 (Dual-Boot)**. *Full clean install* erases macOS.
4. When it is done, power off and remove the stick.

The installer does not touch the Mac's own list of startup entries.

### 6. Put rEFInd on the internal disk

In macOS, with the stick in:

```bash
sudo mkdir -p /tmp/macefi
sudo diskutil mount -mountPoint /tmp/macefi disk0s1
ls /tmp/macefi/EFI/gbos86/BOOTX64.EFI               # the kernel the installer put there
sudo mkdir -p /tmp/macefi/EFI/BOOT
sudo cp -R /Volumes/GBOS/EFI/BOOT/. /tmp/macefi/EFI/BOOT/
sudo diskutil unmount disk0s1
```

The Mac still starts macOS by itself. For gbOS86, hold **⌥** and choose **EFI Boot**.

## Sleep

This Mac has only real sleep (ACPI S3), no "modern standby". Three things were wrong with it:

- Every wake took 10 seconds: the kernel switched the Thunderbolt controller off for sleep, and its firmware methods then waited for a
  chip that no longer answers. Patch 9101 leaves it on; waking now takes 2.3 seconds.
- The screen stayed dark: Google's settings ignore the power button device that reports the wake-up. `hook.sh` takes it off that list. But
  Android's own alarms wake the Mac too, many times an hour, and must not light the screen: patch 9102 tells them from a person.
- Twice in 57 sleeps the laptop crashed or reset itself with the lid closed. Before S3 the last devices need 1.7 seconds to switch off.
  Android's clock tick at the full minute came in that time and cancelled the sleep. That cost the Thunderbolt USB controller, once also
  the Wi-Fi card, and the laptop did not survive the next sleep. With patch 9105 a timer, the lid or the power button no longer cancels a
  sleep that late; 9103 and 9104 save the Wi-Fi card and its driver if something else does. Since then: 115 of 115 sleeps, with the clock
  tick at the critical moment in eleven.

So if the lid is opened again in just those 1.7 seconds, the Mac sleeps all the same. Any key wakes it.

If a Mac does not wake up properly, set `T2_SLEEP=screen_off` in `gbos/gbos.cfg`. It then only turns the screen off, which uses more
battery. `stage0-dmesg.txt` says which one is on (`hook: apple t2 sleep: ...`), and `SLEEP_DIAG=1` logs every sleep.
In an hour with the lid closed the battery went from 69 % to 68 %. A whole night has not been measured yet.

**Another T2 Mac, or a new kernel?** Test its sleep with `SLEEP_TEST=45` in `gbos/gbos.cfg`: start, sign in, and close the lid for 20 minutes.
The Mac then sleeps and wakes 45 times by itself, every third time across a full minute. `sleep-test.txt` in the boot's log folder must say
`ended after 45 sleeps`, and `kmsg.log` should have some `Too late to cancel S3` lines and no `HC died`. If macOS is running when you open the
lid, the Mac has reset itself.

## What was changed for it

| Where | What |
|---|---|
| `kernel/t2linux/apply.sh`, `patches/` | 17 patches of [t2linux](https://github.com/t2linux/linux-t2-patches) for 6.18 (GPL-2.0, commit `cd1458d7`): T2 bridge, keyboard, trackpad, sound, fan and sensors, Wi-Fi. Left out: parts this Mac does not have (Touch Bar, second GPU) |
| same | CVE-2026-161710: Apple's firmware writes 8 bytes where the kernel's EFI code has room for 4. This is why other gbOS86 kernels stop before the first line of text |
| same, `9101-*` to `9105-*` | our five sleep patches (GPL-2.0). `kernel/isa_emu_test/run_t2_s3_qemu.py` tests them in virtual machines |
| `kernel/t2linux/patch_t2audio_pcm.py` | the T2 takes only 24-bit sound in one layout, and Google's audio HAL fills it differently (very loud, distorted). The driver now offers 16 and 32 bits and converts |
| `kernel/configure_whl.py` | the T2 drivers, Apple's battery interface (`ACPI_SBS`), and `BRCMFMAC_PCIE=y`: it was set to `m`, which Kconfig ignores for this option, so no PCIe Broadcom card had a driver |
| `usb/stage0_init.sh`, `kernel/stage0_modules.txt` | keyboard and trackpad drivers in the initramfs, so the keyboard works in the start menu and the installer |
| `usb/hwdetect.sh` | loads the T2 and Broadcom helper modules by hand (busybox `modprobe` and this kernel do not do it), and sets `brcmfmac.feature_disable=0x82000` on T2 Macs only: without it, Wi-Fi does not connect with Android's `wpa_supplicant` |
| `usb/hook.sh`, `usb/sleepdiag.sh` | sleep, on T2 Macs only; the sleep test, on any laptop |
| `usb/hook.sh` | the trackpad. While the camera runs, the T2 hands its reports over two or three at a time. Android takes that for a jump to another finger and dropped most of the movement. A settings file (IDC) switches that filter off, for a T2 Mac's own trackpad only |
| `usb/audio/` | the names of Apple's speaker and microphone jacks |
| `usb/install.sh` | no `efibootmgr` on a Mac, and a closing text that fits one |

Three of the patches reach every laptop: `7001-*` makes the Intel graphics driver ignore a startup picture that is larger than the screen (on
this Mac the firmware's picture is 2880×1800 and the screen 2560×1600), `4001-*` lets a HID device describe a report field of up to 16384 bits
(before: 256), and `9102-*` reads the wake registers after every S3 sleep and logs a line. `BRCMFMAC_USB` stays off although it has the same
mistake as `BRCMFMAC_PCIE` had: for a USB device nothing loads the helper module that the driver waits for.

Tests without a Mac: `tools/test_t2_kernel.sh`, `test_t2_hwdetect.sh`, `test_t2_sleep.sh`, `test_sleepdiag.sh`, `test_touchpad_idc.sh`, `test_install_nvram.sh`,
`test_audio_config.sh`, `test_wait_devices.sh`.
