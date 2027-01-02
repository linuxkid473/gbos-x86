<p align="center"><img src="docs/banner.png" alt="gbOS86: GooglebookOS for Non-Google PCs" width="820"></p>

<p align="center"><b>Run Google's Googlebook OS on the laptop you already own.</b></p>

<p align="center">
<a href="#get-the-usb-maker">Download</a> &nbsp;·&nbsp;
<a href="#will-it-run-on-my-laptop">Will it run on mine?</a> &nbsp;·&nbsp;
<a href="https://gbos86.com">gbos86.com</a> &nbsp;·&nbsp;
<a href="https://discord.gg/h9AD9fSnDT">Discord</a> &nbsp;·&nbsp;
<a href="docs/reference.md">Reference</a>
</p>

Welcome. gbOS86 puts Googlebook OS, Google's Android desktop, on ordinary Intel and AMD laptops. You get the desktop, the Play Store
and your apps, with Wi-Fi, Bluetooth, sound and touchpad drivers picked for your machine at every start. You can try it from a
USB stick without touching your disk, and install it once you're happy.

<p align="center"><img src="docs/demo.gif" alt="gbOS86 in use on a Dell Latitude 5300" height="420">&nbsp;&nbsp;<img src="docs/screenshot-dell-latitude-5300.jpg" alt="The Googlebook OS desktop on a Dell Latitude 5300" height="420"></p>
<p align="center">Filmed on a Dell Latitude 5300. <a href="https://gbos86.com/static/demo.mp4">Watch the full 43 seconds</a>.</p>

## Get the USB maker

One program that checks your computer, builds the image and writes it to a USB stick.

| Your computer | Download |
|---|---|
| **Windows** | [gbos86-builder-windows.zip](https://github.com/linuxkid473/gbos-x86/releases/download/usb-maker/gbos86-builder-windows.zip) |
| **Mac** (Apple Silicon) | [gbos86-builder-mac.zip](https://github.com/linuxkid473/gbos-x86/releases/download/usb-maker/gbos86-builder-mac.zip) |
| **Mac** (Intel) | [gbos86-builder-mac-intel.zip](https://github.com/linuxkid473/gbos-x86/releases/download/usb-maker/gbos86-builder-mac-intel.zip) |
| **Linux** (x86-64) | [gbos86-builder-linux.tar.gz](https://github.com/linuxkid473/gbos-x86/releases/download/usb-maker/gbos86-builder-linux.tar.gz) |

Nothing else to install: no Docker, WSL, Python or git.

> **It's brand new.** Writing a stick hasn't been tried yet, and nobody has used it on a real Windows or Linux computer. If something
> goes wrong, [tell us](https://github.com/linuxkid473/gbos-x86/issues), or use the [command line](#prefer-the-command-line).

**Before you start** you need:

- About 25 GB of free disk space.
- A USB stick of 16 GB or more. Everything on it will be erased.
- Time to download 7.7 GB from Google, plus a few hundred MB.

<details>
<summary><b>Your computer says it can't open the program</b></summary>

The program isn't signed with a paid developer certificate, so your system asks first.

- **Mac:** open it once, then go to System Settings → Privacy & Security and click **Open Anyway**.
- **Windows:** on the blue SmartScreen box, click **More info**, then **Run anyway**.
- **Linux:** `tar -xzf gbos86-builder-linux.tar.gz && ./gbos86-builder`

</details>

## Three steps

**1. Make the stick.** Open the USB maker and follow it. Pick *Install gbOS86 on a laptop*, or *Run gbOS86 from the stick* if you
want to leave the laptop's disk alone.

<p align="center"><img src="docs/usb-maker.png" alt="The USB maker asking what the stick should do" width="620"></p>

**2. Start the laptop from it.** Plug the stick in and press the boot menu key as the laptop starts (often F12, F9 or Esc). Then
pick a button by touch, or with the keyboard.

<details>
<summary><b>Secure Boot</b> (new): leave it on, or turn it off</summary>

Turning Secure Boot off in the firmware settings is still the simplest. To leave it on, the first start shows `bad shim signature`
and then a blue screen: press a key, choose **Enroll key from disk**, pick `gbos86.cer` on the EFI volume, and reboot. Once is enough.
Dual-boot installs still need it off. It has only been tested in a virtual machine: [what it does and doesn't protect](docs/secure-boot.md).

</details>

**3. Look around.** In the gbOS86 menu, choose **Live from USB**. Check your Wi-Fi, sound and touchpad. When you're ready,
start from the stick again and choose **Install**.

Then open Settings → System → Date & time and choose your own time zone. gbOS86 starts on GMT, and on GMT
[YouTube stops after about 45 seconds](docs/reference.md#youtube-stops-after-about-45-seconds).

### Keeping your files safe

- Trying it live doesn't write to your laptop's disk.
- You can install next to Windows or Linux in free space, or give gbOS86 the whole disk. Erasing the whole disk only happens after
  you type the disk's serial number on the laptop.
- Back up first anyway. This is a community project.
- If your laptop's storage is set to **RAID** or **Intel RST**, the installer can't see the disk until it is set to AHCI.
  [Read this first](docs/reference.md#install-to-the-internal-disk-nvme-emmc-or-sata): Windows may not start after that change
  unless you prepare it.
- gbOS86 runs with SELinux permissive and software stand-ins for Google's security chip. Don't use it as a secure device.

## Will it run on my laptop?

You need a 64-bit processor with **AVX2**: Intel Core 4th generation or newer, or AMD Ryzen. Most Celeron, Pentium and Atom
chips don't have it.

Business and mainstream laptops from 2017 to 2022 tend to work with little setup. Newer and more unusual ones may be missing
sound, camera or Wi-Fi. Look yours up in the [hardware list](https://gbos86.com/hardware). If it isn't there, try it live and tell
us how it went: your report is how the list grows.

| Works | Not there yet |
|---|---|
| Desktop, setup and Google sign-in | Google's on-device AI features |
| Play Store and your apps | Google's own system updater (the gbOS86 Updater app replaces it) |
| Wi-Fi, Bluetooth, sound, touchpad on supported hardware | Some fingerprint readers and cameras |
| Install to NVMe, eMMC or SATA | NVIDIA graphics |
| Updates without the stick | Full speed on older chips, which emulate some instructions |

## Prefer the command line?

On macOS or Linux, with Docker and Python 3:

```sh
git clone https://github.com/linuxkid473/gbos-x86 && cd gbos-x86 && ./build.sh
```

It asks which image you want, then tells you where it put it. [All the options](docs/reference.md#building-the-image-from-the-command-line).

## Stuck?

Ask on [Discord](https://discord.gg/h9AD9fSnDT) or the [forum](https://gbos86.com/forum). No question is too basic. For a bug,
use **Report a problem** in the USB maker: it packs your laptop's hardware report from the stick so you can attach it to an
[issue](https://github.com/linuxkid473/gbos-x86/issues).

Want to help? Testing one laptop and writing down what worked is a real contribution. For code, start with
[HANDOFF.md](HANDOFF.md), the log of every bug and fix, and [how it works](docs/reference.md#how-it-works).

---

<sub>gbOS86 is an independent project, not affiliated with or endorsed by Google. The repository holds no Google OS images: the
image is built on your computer from Google's public recovery download. It does include modified copies of a few of Google's
libraries (`usb/patched/`, `usb/libkm_compat.so`) because the build needs them; Google's terms apply to them.</sub>
