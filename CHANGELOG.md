# gbOS86 changelog

What changed for users, newest first. Settings live in the file **`gbos/gbos.cfg`** on the USB stick's **GBOS** drive.
You can open and edit it on any computer (Windows, Mac, Linux) with a plain text editor such as Notepad or TextEdit.
A line that starts with `#` is switched off. Remove the `#` to switch it on.

---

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
