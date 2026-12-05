# gbOS86 changelog

What changed for users, newest first. Settings live in the file **`gbos/gbos.cfg`** on the USB stick's **GBOS** drive.
You can open and edit it on any computer (Windows, Mac, Linux) with a plain text editor such as Notepad or TextEdit.
A line that starts with `#` is switched off. Remove the `#` to switch it on.

---

## Optional open thermal HAL (not tested on hardware yet)

**What it is:** Google's temperature service for Android is written for Google's own laptop. On other laptops it
keeps failing to read sensors it does not have, thousands of times per start. This is a small open replacement that
reads whatever temperature sensors your laptop really has and stays quiet when there are none. It only reports
temperatures; it does not slow anything down.

**Default: off.** When you build an image, `./build.sh` now has an option called **Open-Source Reimplementation of some
Google modules (Alpha)**. The menu asks "Include it? [y/N]" (the default is no). You can also pass `--open-source-alpha`
(or set `GBOS_OPEN_SOURCE_ALPHA=1`) to say yes without being asked. It downloads the prebuilt open thermal service (0.9 MB, from this project's
GitHub release `thermal-r1`, checked against a pinned checksum) after the usual download question, puts it in that
image and switches it on for that image only. Developers can build it themselves instead with `GBOS_THERMAL_BUILD=1`. To switch it on or off in an image you already have, set `THERMAL_HAL=1` or `0` in `gbos/gbos.cfg`.
Nobody has tried it on a laptop yet, so if the screen or sound misbehaves, set it back to `0`.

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
