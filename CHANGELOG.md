# gbOS86 changelog

What changed for users, newest first. Settings live in the file **`gbos/gbos.cfg`** on the USB stick's **GBOS** drive.
You can open and edit it on any computer (Windows, Mac, Linux) with a plain text editor such as Notepad or TextEdit.
A line that starts with `#` is switched off. Remove the `#` to switch it on.

---

## Google build 17068098, FoldLink, a startup menu, and fixes (tested on a Latitude 7320)

**Google build 17068098** (Googlebook OS CL3B.260622.301.R2, security patch 2026-12-01) is now the build gbOS86 is
made from. Laptops with the Updater get it through Google's small update package (see the entry above). A Latitude 7320
went from 16833189 to 17068098 that way on 2026-12-07: all 5 gbOS86 patches applied and Android started normally.

**FoldLink 5.0.1** (GPL-3.0) is installed with the other bundled apps: it shows and controls your phone on the laptop
over Wireless ADB or USB-C.

**Startup menu:** on dual-boot laptops, `Setup-Boot-Menu.bat` (on the stick's GBOS drive) installs a rEFInd menu to
choose between Windows and gbOS86 at power-on; `Restart-to-gbOS86.bat` restarts Windows straight into gbOS86.

**Other changes:**
- `./build.sh` checks each of Google's partitions it takes from the recovery image against the sizes and checksums
  recorded for this build (`lapis/parts.sha256`), so a new Google build no longer waits for a checksum of the whole 7.8 GB image.
- The gbOS86 partition's "not cleanly closed" flag is now cleared before shutdown, which is what made Windows offer to
  "repair" it after a gbOS86 session.
- gbOS86 ships its own build of the encryption library (BoringSSL) in place of Google's copies.
- Older Intel graphics (Gen 7.5/8, Haswell/Broadwell) can draw with Mesa's hasvk Vulkan driver instead of the CPU
  (`GPU_VULKAN=hasvk`, picked automatically when the driver is on the stick).
- `NATIVE_BRIDGE` (how phone-only ARM apps run) can also be changed in the Updater's Boot options. `berberis` still
  works as a value and means the same as `ndk`.
- A persistent USB stick written with Rufus/Etcher grows its data partition to the whole stick at the first start
  (`DATA_GROW=0` turns it off).

---

## Updater: new Google builds from Google's small update package (not working on a laptop yet)

**What it is:** when a gbOS86 update brings a new Google build, the Updater app used to download Google's whole
recovery image (about 7.7 GB). It can now build the new system from Google's own small update package from the build
you already have (about 115 MB), when the project has published a signed list of those packages. If that fails, it
still takes the full image.

gbOS86 blocks Google's update servers so Google's own system updates never try to install (`BLOCK_OTA=1`, the
default). Those servers also hold the small packages, so the Updater lifts the block only while it downloads one, and
puts it back right after. A restart restores the block anyway. Settings stay as they are.

On a Latitude 7320 the first try stopped at the block (fixed here); the download itself has not run on a laptop yet.
If both ways fail, the Updater's error now says why each one failed.

---

## Update (menu 1) grows an 8 GiB system partition to 12 GiB

**Who needs it:** gbOS86 installed on the laptop's disk before December 2026 has an 8 GiB system partition
(GBOSSYS). The Updater app needs 12 GiB to install a new Google build, so on those laptops it stops with "not enough
space". New installs already get 12 GiB.

**What it does:** boot a stick made today and choose **1) Update**. When the system partition is smaller than 12 GiB it
explains this and asks you to type `GROW`. Android's data partition then gives 12 GiB from its end (your apps, accounts
and settings stay), a new 12 GiB system partition is made there, every file is copied and checked, and the old one is
removed. It takes about 5 to 15 minutes; keep the charger plugged in (it refuses to start on battery). If the power goes
out, booting the stick again finishes the job. On a laptop that also has Windows, the old 8 GiB become unallocated space
right after Windows' C: drive, and Windows Disk Management can add them to C:. Anything other than `GROW` updates as
before without growing; `GROW_GBOSSYS=0` in `gbos/gbos.cfg` never asks. The data partition needs 16 GiB free.

---
## ThinkPad X1 Extreme Gen 2: no more black screen, touchpad works

**What was wrong:** about 45 seconds into the boot, the touchpad driver crashed and the laptop stopped on a black screen.
gbOS86 now keeps this laptop's touchpad and TrackPoint in their simpler PS/2 mode, which works: pointing, tapping and
two-finger scrolling. Tested live from the stick.

**On other laptops:** if a Synaptics touchpad stops working or the boot hangs right after the touchpad is detected, add
`psmouse.synaptics_intertouch=0` to the `MODOPTS="..."` line in `gbos/gbos.cfg`.

## Open thermal HAL is now the default (not tested on hardware yet)

**What it is:** Google's temperature service for Android is written for Google's own laptop. On other laptops it
keeps failing to read sensors it does not have, thousands of times per start. gbOS86 now uses a small open
replacement that reads whatever temperature sensors your laptop really has and stays quiet when there are none. It only
reports temperatures; it does not slow anything down.

**On by default** in images built with `./build.sh`: it downloads the prebuilt open service (0.9 MB, release
`thermal-r1`, checked against a pinned checksum) after the usual download question and puts it in the image. The build
menu asks "Include it? [Y/n]"; `--no-open-source-alpha` (or `GBOS_OPEN_SOURCE_ALPHA=0`) leaves it out. To go back to
Google's version on a laptop that already has it, set `THERMAL_HAL=0` in `gbos/gbos.cfg`. A stick or install that does
not have the file keeps Google's version (and says so in the log). Nobody has tried it on a laptop yet, so if the screen
or sound misbehaves, set it to `0`.

## Fingerprint and keyboard backlight

- **Fingerprint after a restart:** after the first password of a boot, the next lock screen asked for the password
  again before the fingerprint worked. Google Play services was getting ready for an automatic Google system update,
  which gbOS86 never installs (it has its own updates); gbOS86 now cancels that, so it is like a phone: the password
  once after a start, then the fingerprint (tested on the Dell Latitude 7320). `FINGERPRINT=0` in `gbos.cfg` turns
  this off together with the fingerprint reader.
- **Keyboard backlight:** Google's system looked for a Chromebook's keyboard light, so it could not control the
  laptop's own. gbOS86 now points it at the laptop's keyboard backlight when there is one (tested on the Dell Latitude
  7320). On laptops without one nothing changes.

## Battery charge limit

**What it is:** gbOS86 can stop charging the battery at a level you choose (60%, 80% or 90%), so a laptop that is
always plugged in keeps a healthier battery. Charging starts again 5% below that level.

**How to switch it on:** in the **gbOS86 Updater** app, **Settings > Experimental > Boot options > Battery charge limit**,
or in `gbos.cfg` remove the `#` from `#CHARGE_LIMIT=80` (any number from 50 to 100). It applies at the next start.

Good to know:

- It works on laptops whose firmware supports a charge limit (Dell, ThinkPad, ASUS and others). On other laptops nothing changes.
- The laptop's firmware keeps the limit, so Windows and the BIOS see it too. To charge to full again, choose **100% (no limit)**.

## Side buttons on the Dell Latitude 7320 Detachable

- **Volume buttons:** they now work with the keyboard cover detached too. The laptop sends them through the cover
  keyboard's own device, which Google's system turns off in tablet mode; gbOS86 now gives them a device of their own
  ("gbOS86 volume buttons"). One click is one step; holding a button keeps changing the volume. To turn this off:
  `VOLUME_KEYS=0` in `gbos.cfg`.
- **Power button:** one press now turns the screen off (tested on the laptop). Before, the first press only locked the screen (Google's laptop
  behaviour) and a second press was needed. To get Google's behaviour back: **Boot options > Power button > Lock first**,
  or `POWER_BUTTON=lock` in `gbos.cfg`. On other laptops nothing changes unless you choose **Turn the screen off**.

## Boot options in the Updater app

**What it is:** if gbOS86 is installed on your laptop, you can now change the most useful settings of `gbos.cfg`
without a second computer: open the **gbOS86 Updater** app, then **Settings > Experimental > Boot options**.

You get plain switches and lists for:

- **Memory:** compressed memory (zram) and its compression type
- **Display:** display scaling and making everything smaller
- **Device:** the device name
- **Performance:** full CPU speed all the time
- **Battery:** a charge limit
- **Input:** quick touchpad flicks, input devices to ignore, the power button
- **Latitude 7320 only:** tablet mode, the keyboard when the cover is detached, an external keyboard in tablet mode,
  adaptive brightness, the fingerprint reader

### How to use it

1. Change what you want, then tap **Save**.
2. Tap **Restart now** (or restart later). The new settings apply when the laptop starts.

Good to know:

- It works only on gbOS86 **installed** on the laptop, not when you run it live from the stick.
- The app writes only the options in this list, and only values it offers. Your other lines in `gbos.cfg` stay as they are.
  The previous file is kept as `gbos/gbos.cfg.bak`.
- A setting you typed by hand that is not in the app's list (for example `ZRAM=60%`) shows as **Custom** and is kept
  unless you change it.
- **Updating with the USB stick (menu 1) replaces the laptop's `gbos.cfg` with the stick's.** It keeps the laptop's
  previous file as `gbos/gbos.cfg.before-update`. The next time you open Boot options, the app lists your previous
  values and asks **Restore your boot options?** Tap **Restore** (then restart), or **Keep current** to use the stick's.
- Editing `gbos.cfg` by hand still works as before.

---

## Optional zram (compressed memory)

**What it is:** gbOS86 can keep some of the memory in RAM compressed. More apps then stay open in the
background before Android closes them. It uses a little more CPU and writes nothing to your disk or stick.

**Default: off.** Nothing changes unless you switch it on.

### Switch it on

1. Plug the gbOS86 USB stick into any computer and open the **GBOS** drive.
2. Open `gbos/gbos.cfg` in a text editor.
3. Find these lines:
   ```
   #ZRAM=1
   #ZRAM_ALGO=lz4
   ```
   Remove the `#` in front of `ZRAM=1` so it reads `ZRAM=1`. Save the file.
   (If your file does not have these lines, add `ZRAM=1` on a new line at the end.)
4. Safely eject the stick.
5. Then:
   - **You run gbOS86 from the stick (live):** just boot the stick. zram is on.
   - **gbOS86 is installed on your laptop:** boot the stick and pick **1 (Update)** in the menu. This copies
     your settings to the installed system. Then start the laptop normally.

   Your stick must have this version of gbOS86 or newer. An older stick does not know the setting.

### Choose how much

| In `gbos.cfg`  | Size of zram                            |
|----------------|-----------------------------------------|
| `ZRAM=1`       | half of your RAM (recommended)          |
| `ZRAM=75%`     | that share of your RAM (1% to 200%)     |
| `ZRAM=4G`      | 4 GB (any number of GB, e.g. `ZRAM=6G`) |
| `ZRAM=2048M`   | 2048 MB (at least 64 MB)                |

Optional: `ZRAM_ALGO=zstd` packs more into the same space and is a bit slower. `lz4` (default) is the fastest.

### Switch it off

Put the `#` back (`#ZRAM=1`) or write `ZRAM=0`. Then do the same as step 5 above.

### Check that it works

After a boot, open `gbos/logs/boot-N/stage0-dmesg.txt` on the stick (`N` is the newest boot number) and look for:

```
hook: ZRAM: swap on /dev/zram0, 7800 MiB, lz4
```

If you see `hook: ZRAM: invalid ZRAM=...`, the value is mistyped. zram then stays off and the system boots
normally.
