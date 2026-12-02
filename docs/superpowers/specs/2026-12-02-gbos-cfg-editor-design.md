# Boot options editor (gbos.cfg) in the Updater app — design

Date: 2026-12-02. Status: draft for the maintainer's approval. Rule for every open choice (maintainer, 2026-12-02): the way least prone to
system errors and easiest to implement.

## Why

Users change gbOS86's boot options (e.g. the new optional ZRAM) by editing `gbos.cfg`, a root shell script on GBOSSYS, from
another computer. Most users can't or won't do that. The Updater app gets a screen, under **Settings > Experimental**, that shows
only the options meant for users, explains each in plain words, and changes them safely.

## Goals

- A "Boot options" section in the Experimental tab: one control per user option (switch, list of choices, or short text), a plain
  label and one or two sentences of help, grouped (Memory, Display, Performance, Input, Latitude 7320).
- **The list comes from gbos.cfg itself.** An option a developer adds to `usb/gbos.cfg` with the tags below appears in the app after
  the next update, with no change to the app or to any other file.
- Device-specific options (Latitude 7320) appear only on that laptop.
- Saving changes only the lines of the options that changed; everything else in the user's gbos.cfg (their own edits, comments,
  untagged options) stays byte for byte.
- After saving: a "Restart to apply" banner with a Restart button (the existing `reboot` request).

## Non-goals

- Debug, FAT, installer, Trusty, Wi-Fi diagnostic and camera-test options (they stay untagged, so they never show).
- A raw text editor for gbos.cfg.
- The live USB: the root service only runs on an installed system. There the section says so and shows nothing editable.

## Anti-goals (a failure even if it "works")

- Any way for a value typed in the app to become shell code in gbos.cfg (it is sourced as root in stage0).
- A save that leaves gbos.cfg half-written after a power loss, so the laptop does not boot.
- The screen offering a value the boot scripts don't understand.

## Constraints found in the code

- `gbos.cfg` is sourced as root: `. $G/gbos.cfg` in `usb/stage0_init.sh:148`. Last assignment wins.
- GBOSSYS (`/postinstall`) is read-only for Android, so only the root service (`usb/sysupdate.sh` `cmd_request`, driven by
  `updater-app/.../Root.java`) can write it.
- Updates never touch the installed `gbos.cfg` (`sysupdate.sh`: "protected path"), and `install.sh` writes it once at install
  time. **The laptop's own gbos.cfg therefore lacks options added later** (a laptop installed before ZRAM has no ZRAM line and
  no ZRAM comment). The tag catalog must reach the laptop by another file.
- `Root.ALLOWED` (`[A-Za-z0-9._+,@=~/ -]+`) has no `%`, which `ZRAM=75%` needs.

## Approaches considered

1. **A separate options file** (`gbos/cfg-options.txt`) read by both the app and the root service. Rejected: adding an option to
   gbos.cfg would need a second edit elsewhere, which is what the maintainer asked to avoid.
2. **A list built into the app (Java), and allowed values in `sysupdate.sh`.** Rejected: two lists that drift apart, and a new
   option needs an app change.
3. **Chosen: tags inside `usb/gbos.cfg`.** Structured comment lines (ignored by the shell) next to each user option. The tagged
   template ships to GBOSSYS as `gbos/gbos.cfg.default`, which updates may replace. The app draws the screen from those tags, and
   the root service checks every value against the same tags before writing. Single source of truth: the gbos.cfg the developers
   already edit.
   (Reading the existing free-text comments was also rejected: they are written for developers, and old installs have stale ones.)

## The tags

A block of `#@` lines right above (or below) the option's existing comments in `usb/gbos.cfg`. The shell ignores them; the
human comments stay as they are.

```sh
#@option ZRAM
#@group Memory
#@label Compressed memory (zram)
#@help More apps stay open before Android closes them. Costs some CPU. Nothing is written to the disk.
#@type choice
#@values 0=Off | 1=Half of the RAM | 25%=A quarter of the RAM | 75%=Three quarters of the RAM
#@default 0
```

- `#@option KEY` starts a block. `KEY` matches `[A-Z][A-Z0-9_]{0,40}`.
- `#@group`, `#@label`, `#@help`: plain text. `#@help` may repeat; the lines are joined.
- `#@type`: `switch` (needs `#@on VALUE` and `#@off VALUE`, e.g. `1` / `0`), `choice` (needs `#@values`), or `text` (needs
  `#@pattern`, a regex, plus optional `#@max N` length, default 64, and `#@hint` placeholder text).
- `#@values`: `value=Label` pairs separated by ` | `. A value may be empty (`=Native (1920x1080)`).
- `#@default VALUE`: what the boot scripts do **when the key is absent**. This can differ from the template's own active line,
  e.g. `DENSITY=auto` is set in the template but absent means Google's 260.
- `#@device PRODUCT NAME`: show only when `/sys/class/dmi/id/product_name` equals this exactly (`Latitude 7320 Detachable`).
  Omitted = every laptop.
- Only `#@` lines count; a block ends at the next `#@option` or at the end of the file.
- Malformed blocks are skipped (and listed in the root service's answer as `cfg_skipped=KEY reason`). One bad block never hides
  the others.

## Value safety (root side, always, whatever the tags say)

- Every value must match the hard charset `[A-Za-z0-9._+,/ %:-]` (max 100), so no `"`, `$`, backtick, `\`, `;`, `&`, `|`,
  `<`, `>`, `(`, `)`, `*`, `?`, `!`, `#`, `'`, `~`, `@`, `=` or newline. This is the backstop against a bad tag.
- `switch` and `choice`: the value must be one of the listed values. `text`: the whole value must match `#@pattern` (use only
  regex syntax that means the same in POSIX ERE (`grep -E`) and Java: classes, `?*+{m,n}`, `|`, `()`) and `#@max`.
- Only keys tagged in the shipped `gbos.cfg.default` can be written (untagged or unknown keys are refused).
- Values are written as `KEY="value"` when they contain a space, else `KEY=value`.

## Writing gbos.cfg (root service)

1. Copy `gbos.cfg` to `gbos.cfg.bak` (overwrite the previous one).
2. Build the new file in `gbos.cfg.part` on the same volume:
   - for each changed key: replace the **last** active line `^KEY=` in place (the one the shell uses; earlier ones are left
     alone). If there is no active line, append it at the end of the file, under one comment line
     `# Set by the gbOS86 Updater app (Settings > Experimental > Boot options)` written once.
   - every other line is copied unchanged.
3. `sync` the file, `mv -f` it over `gbos.cfg`, `sync`. FAT has no atomic rename guarantee, but `.bak` plus a write-then-rename
   is the best available. A leftover `gbos.cfg.part` is simply overwritten by the next save.
4. Answer with the new current values (same format as `cfg-read`).

There is no "reset to default": every choice is a real value, and the option's `#@default` is just which one is selected when the
key is absent.

## Root service requests (`usb/sysupdate.sh` `cmd_request`, `docs/system-update.md`)

- `cfg-read` → the answer body is: `dmi_product=<name>`, then the raw `#@` lines of the template (as they are), then one
  `cur KEY=value` line per tagged key that has an active line in `gbos.cfg` (quotes stripped). The app never reads `/postinstall`.
  (`Root.call` keeps 300 answer lines: raise that limit for this request, or the tags of ~13 options may already be close.)
- `cfg-write` → the app writes the changes, one `KEY=value` per line, to `files/cfg-changes.txt` in its private folder, and sends
  the request with no extra fields. The root side reads that file only if it is a regular file owned by the app (same check as
  `report-desc.txt`), at most 4 KiB, and applies all changes or none (every line is checked before anything is written). This
  reuses an existing, tested pattern and avoids widening `Root.ALLOWED`.
- `reboot` (exists).

## Getting the tagged template onto the laptop

`gbos/gbos.cfg.default` = a copy of `usb/gbos.cfg`, on GBOSSYS, kept current by all three paths:

- **update sets**: `tools/make_system_update.sh` adds `gbos.cfg.default` from `usb/gbos.cfg` (it is not a protected path).
- **stick install and stick update (menu 1/2)**: `usb/install.sh` copies the stick's `gbos.cfg` to `gbos.cfg.default` on GBOSSYS
  next to writing `gbos.cfg`.
- **`tools/deploy_stick.sh`**: nothing needed (the stick's own `gbos.cfg` is the template there).

The root service reads tags from `gbos.cfg.default`; when it is missing (a laptop not yet updated) it falls back to the tags in
`gbos.cfg`; when neither has any, the screen says "Update gbOS86 to use this" and shows nothing.

## The screen (Settings > Experimental)

```
┌ BOOT OPTIONS ───────────────────────────────────────────┐
│ Boot options                                            │
│ Saved in gbos.cfg. Each change applies on the next start.│
│                                                         │
│ MEMORY                                                  │
│ Compressed memory (zram)                    [ Off    ▾] │
│ More apps stay open before Android closes them. ...     │
│ Compression type                            [ lz4    ▾] │
│ ...                                                     │
│ DISPLAY                                                 │
│ Device name                     [ Surface Laptop 7    ] │
│ ...                                                     │
│ LATITUDE 7320              (only on that laptop)        │
│ ...                                                     │
│                  [ Save ]  [ Undo changes ]             │
└─────────────────────────────────────────────────────────┘
 After a save:  ⚠ Restart to apply   [ Restart now ]
```

- Built with the existing `ui/M3` helpers, inside the current Experimental tab (below the warning card, replacing the
  "No experimental features right now" text).
- Loads with `cfg-read` on a background thread; shows a progress line, then the controls.
- A value in gbos.cfg that is not in a choice list (e.g. `ZRAM=60%` typed by hand) shows as an extra entry "Custom: 60%" and is
  kept unless the user picks another.
- Save is enabled only when something changed. A text value that fails its pattern is marked in red and blocks Save (the app
  checks the pattern too, so the user sees why before the root service refuses).
- Errors from the root service are shown under the Save button in plain words.
- A laptop whose root service is older than this feature answers `unknown action 'cfg-read'`: the section then says "Update gbOS86
  to use this" (same as when no tags are found).

## The first set of tagged options (agreed 2026-12-02)

Every laptop: `ZRAM`, `ZRAM_ALGO`, `RESOLUTION`, `DENSITY`, `DEVICE_MODEL`, `CPU_PERFORMANCE`, `TOUCHPAD_FLICK`,
`IGNORE_INPUT_DEVICES`.
Latitude 7320 only (`#@device Latitude 7320 Detachable`): `TABLET_MODE`, `TABLET_KEYBOARD`, `TABLET_EXT_KEYBOARD`,
`ADAPTIVE_BRIGHTNESS`, `FINGERPRINT`.
The labels, help text, value lists and `#@default`s come from what `hook.sh` / `tablet_mode.sh` actually do (check each default in
the code, not only the comment).

## Left to the builder

- The tag parser on the root side: one awk function in `sysupdate.sh`, used by both requests.
- Value lists for `RESOLUTION` and `DENSITY` are fixed choices, no free text (from the comments: native / 2400x1350 / 2880x1620;
  auto / Google's 260 / a few dpi steps).
- Tests: a shell test for the parser and writer (replace, comment earlier duplicates, append, refuse bad charset/unknown key/value
  outside the list, `.bak` written, unrelated lines unchanged), in the style of the existing `updater-app/test`; `sh -n` on the
  changed scripts.
- `CHANGELOG.md` entry; `docs/system-update.md` (new requests); a short "How to make an option show in the app" note in
  `usb/gbos.cfg`'s header and the README.

## Restoring after the stick's menu 1 (agreed 2026-12-02)

The maintainer: menu 1 may keep replacing the laptop's `gbos.cfg` with the stick's, but there must be a way to restore the saved
values. Approaches: (1) menu 1 keeps the laptop's file and the app offers its values back; (2) the app keeps its own record of every
save and restores from that (misses hand edits, and needs a second file written on every save); (3) menu 1 merges the values itself
(more logic in the installer, and no way to say no). Chosen: (1), the least code on the boot path.

- `install.sh` `write_installed_cfg` builds the new file as `gbos.cfg.part`. When the laptop has a `gbos.cfg` that differs from it, it
  is copied to `gbos.cfg.before-update` first; then `.part` is renamed over `gbos.cfg`. A second Update with the same stick finds the two
  equal and keeps the copy. A Reinstall formats GBOSSYS, so nothing is offered after it.
- `cfg-read` adds `saved KEY=value` for each tagged option the copy sets to a value the tags allow, `saved_bad KEY` otherwise. Untagged
  lines in the copy are never restored.
- The app shows a "Restore your boot options?" card above the options when any saved value differs from the one used now, listing
  each (label, saved value, current value) and the ones no longer allowed. **Restore** sends `cfg-restore`, **Keep current** sends
  `cfg-restore-dismiss`; neither carries input from the app.
- `sysupdate.sh cfg-restore [--dismiss]` re-reads the copy, writes the allowed values through `cfg-write` (same checks, `.bak`, same
  rename), then renames the copy to `gbos.cfg.before-update.done`, so the offer goes away. Nothing is renamed when the write fails.
