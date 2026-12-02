# Boot options editor (gbos.cfg) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A "Boot options" section in the Updater app's Settings > Experimental tab that shows the user options tagged in gbos.cfg
and changes them through the root service.

**Architecture:** `#@` tag comments in `usb/gbos.cfg` describe each user option. The tagged file ships to GBOSSYS as
`gbos/gbos.cfg.default`. `usb/sysupdate.sh` gets two commands: `cfg-read` returns the tags and the current values, and `cfg-write`
checks every change against the tags and rewrites the laptop's `gbos.cfg` safely. Both are wired into `cmd_request`. The app parses
the same tags (`core/CfgOptions.java`) and draws the controls (`BootOptions.java`).

**Tech Stack:** POSIX sh + awk under busybox (root side), plain Java 8 / Android views with the existing `ui/M3` helpers (app).

**Spec:** `docs/superpowers/specs/2026-12-02-gbos-cfg-editor-design.md`

## Global Constraints

- Rule for every open choice (maintainer): the way least prone to system errors and easiest to implement.
- Value charset, checked on both sides, always: `^[A-Za-z0-9._+,/ %:-]*$`, length ≤ 100. (The spec's set without `@ = ~`: `~`
  expands at the start of an assignment, and the others are not needed.)
- Only keys tagged in the tag source can be written. A write applies all its changes or none.
- A value is written as `KEY="value"` when it contains a space, `KEY=value` otherwise, and `KEY=` when it is empty.
- Every other line of `gbos.cfg` stays byte for byte the same. Before writing, the file is copied to `gbos.cfg.bak`.
- The tag source is `$G/gbos.cfg.default` when it has a `#@option` line, else `$G/gbos.cfg` when that has one, else none.
- Shell runs under busybox (`SU_BB`); the tests use `kernel/out/busybox` exactly like `tools/test_system_update.sh`.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Tag grammar (both parsers implement exactly this)

- Only lines starting `#@` count. A block runs from `#@option KEY` to the next `#@option` or the end of the file.
- Tags: `#@option KEY` (`[A-Z][A-Z0-9_]{0,40}`), `#@group`, `#@label`, `#@help` (repeatable, joined with one space),
  `#@type switch|choice|text`, `#@on V`, `#@off V`, `#@values v=Label | v=Label` (split on ` | `, then on the first `=`; a value
  may be empty), `#@pattern ERE`, `#@max N` (default 64, max 100), `#@hint`, `#@default V`, `#@device DMI product name`.
  The text after the tag name and one space is the argument; trailing spaces are trimmed. Unknown tags are ignored.
- A block is **skipped** (reason given) when: the key is bad, `label` or `type` is missing, `switch` lacks `on` or `off`, `choice`
  has no values, `text` has no `pattern`, a listed value, `on`, `off` or `default` fails the charset, or `default` is not
  allowed for the option. A key that appears twice: the second block is skipped.
- A value is allowed when it passes the charset and: switch: it equals `on` or `off`; choice: it is one of the values; text: it
  is empty, or (length ≤ `max` and the whole value matches `pattern`). Use `grep -Eqx -e "$pat"` in shell and
  `Pattern.matches(pat, v)` in Java.
- Current value: the last line matching `^KEY=`, the text after the first `=`, minus one pair of surrounding `"` or `'`.

## Review Focus

1. A gbos.cfg edited by hand: duplicate active lines, CRLF line endings, no newline at the end, `KEY="a b"` quoted values. The
   writer replaces only the last active line and keeps CRLF files readable by `sh` (test in Task 1).
2. Hand-set values outside the tags (`ZRAM=60%`): the screen shows "Custom: 60%" and Save leaves them alone unless changed (Task 4).
3. A laptop still on an older update: no `gbos.cfg.default`, an old service (`unknown action 'cfg-read'`), or the live USB
   (`Root.NoService`). Each shows one plain sentence instead of controls (Task 4).
4. Two quick Saves, or Save while the volume is read-only (FAT error): the second gets the service's error text and gbos.cfg stays
   unchanged (`su_rw_check` before any write; test of the refusal in Task 1).
5. A bad tag committed to usb/gbos.cfg: that one option disappears and the rest still work, and the repo test fails so it never
   ships (Task 2's "no skipped blocks" check).

---

### Task 1: `cfg-read` and `cfg-write` in sysupdate.sh

**Files:**
- Modify: `usb/sysupdate.sh` (new functions before `# --- main`, usage block at the top, `su_stick_rw` case list, main `case`)
- Create: `tools/test_cfg_editor.sh`

**Interfaces:**
- Produces: `sh sysupdate.sh cfg-read [--gbos G]` prints, in this order:
  `source=gbos.cfg.default|gbos.cfg|none`, `dmi_product=<text>` (from `${SYSUPDATE_DMI:-/sys/class/dmi/id/product_name}`), every
  `#@` line of the tag source verbatim, then `cur KEY=value` for each `#@option` key that has an active line in `$G/gbos.cfg`.
- Produces: `sh sysupdate.sh cfg-write CHANGES [--gbos G]`: CHANGES holds `KEY=value` lines (blank lines ignored; at most 4096
  bytes and 40 lines). On success it prints `cfg-read`'s output and exits 0. On refusal it prints one `refused KEY: reason` line
  per bad change (or `refused: reason` for the whole file) and exits 1 with gbos.cfg untouched.
- Produces (internal, reused by both commands): `su_cfg_catalog SRCFILE OUTFILE` (awk). It writes one tab-separated line per valid
  block: `KEY type on off default pattern max values`, where values are the value parts joined with a tab-free separator `\037`.
  Skipped blocks go to stderr as `skipped KEY: reason`.

- [ ] **Step 1: Write the failing tests** in `tools/test_cfg_editor.sh`, in the style of `tools/test_system_update.sh` (busybox
  lookup, `SYSUPDATE_TEST=1`, `check NAME CMD`, prints `CFG_EDITOR_TEST_PASS`). Use a fixture G with a `gbos.cfg.default` holding
  three blocks: `ZRAM` choice (`0|1|75%`, default `0`), `CPU_PERFORMANCE` switch (`1`/`0`, default `0`), `DEVICE_MODEL` text
  (pattern `auto|[A-Za-z0-9][A-Za-z0-9 ._+-]{0,39}`, max 40), plus a broken block `BROKEN` (choice with no values). The fixture's
  `gbos.cfg` has `MODE=boot`, a comment, `#ZRAM=1`, `CPU_PERFORMANCE=1`, `CPU_PERFORMANCE=0`, `DEVICE_MODEL="Old Name"`, and
  `[ -f x ] && . x`. Checks:
  - `cfg-read: source is gbos.cfg.default, dmi_product from SYSUPDATE_DMI, all #@ lines in order`
  - `cfg-read: cur values = last active line, quotes stripped` (`cur CPU_PERFORMANCE=0`, `cur DEVICE_MODEL=Old Name`, no `cur ZRAM`)
  - `cfg-read: falls back to gbos.cfg's own tags, then source=none`
  - `cfg-write: replaces the last active line only` (first `CPU_PERFORMANCE=1` line still there, the last one becomes the new value)
  - `cfg-write: appends a missing key once under the header` (two writes of ZRAM → one header line `# Set by the gbOS86 Updater
    app (Settings > Experimental > Boot options)`, one `ZRAM=` line)
  - `cfg-write: quotes values with spaces` (`DEVICE_MODEL="Surface Laptop 7"`), writes `DEVICE_MODEL=` for empty
  - `cfg-write: every other line byte for byte` (`diff` of the file minus the changed lines)
  - `cfg-write: gbos.cfg.bak is the previous file`
  - `cfg-write refuses (file unchanged, exit 1)`: an unknown key, `BROKEN`, a choice value not listed (`ZRAM=60%`), a switch value
    `2`, a text value failing the pattern, each of `$(id)`, `` `id` ``, `a;b`, `a"b`, `~/x`, a 101-byte value, a 41-line file,
    a 5000-byte file. One bad line among good ones → nothing written.
  - `cfg-write: CRLF gbos.cfg stays CRLF and still sources` (write ZRAM, then `busybox sh -c '. ./gbos.cfg'` sets it)
  - `cfg-write: no trailing newline → the appended line is still on its own line`
  - `cfg-write: refuses when G is not writable` (`chmod a-w` the fixture dir as a non-root user; skip the check when run as root)

- [ ] **Step 2: Run it** — `sh tools/test_cfg_editor.sh`. Expected: FAIL (the usage line, because there is no `cfg-read` command).

- [ ] **Step 3: Implement** `su_cfg_source G` (prints the tag source path or nothing), `su_cfg_catalog SRC OUT`,
  `su_cfg_cur CFG KEY`, `su_cfg_check CATALOG KEY VALUE` (prints the reason, returns 1 when refused), `cmd_cfg_read [--gbos G]`,
  and `cmd_cfg_write CHANGES [--gbos G]` (`su_need_root`, `su_gbos`, `su_rw_check "$G"`, check everything, then
  `cp gbos.cfg gbos.cfg.bak`, build `gbos.cfg.part`, `sync`, `mv -f`, `sync`). Pass keys and values to awk via the environment
  (`ENVIRON`), not `-v`. Keep the line ending: when the line being replaced ends in `\r`, the new line does too. Add `cfg-write` to
  `case "$_cmd" in stage|cancel|boot-ok)` (the `su_stick_rw` list), and both commands to the main `case` and the usage block.

- [ ] **Step 4: Run** — `sh tools/test_cfg_editor.sh` → `CFG_EDITOR_TEST_PASS`; `sh tools/test_system_update.sh` still passes.

- [ ] **Step 5: Commit** — `sysupdate.sh: cfg-read / cfg-write for the app's boot options`

### Task 2: Tag the 13 user options in usb/gbos.cfg

**Files:**
- Modify: `usb/gbos.cfg` (header + one tag block above each option's existing comments)
- Modify: `tools/test_cfg_editor.sh`

**Interfaces:**
- Consumes: Task 1's `cfg-read` and `su_cfg_catalog` (via `cfg-write`).

- [ ] **Step 1: Add the failing checks** to `tools/test_cfg_editor.sh`:
  - `usb/gbos.cfg: 13 tagged options, no skipped blocks` (copy it to a fixture G, run `cfg-read`, count `#@option` lines = 13 and
    `cfg-write` of an empty file prints no `skipped`)
  - `usb/gbos.cfg: every default and every listed value is accepted by cfg-write` (for each option, write each value, exit 0)
  - `usb/gbos.cfg still sources under busybox sh and sets the same active values as before` (compare `set` output with the
    `HEAD` copy, ignoring nothing: tag lines are comments)

- [ ] **Step 2: Run** — expect FAIL (0 tagged options).

- [ ] **Step 3: Add the tags.** Header line under the first comment: `# Options tagged with #@ lines are shown in the gbOS86 Updater
  app (Settings > Experimental > Boot options). Tag grammar: docs/superpowers/specs/2026-12-02-gbos-cfg-editor-design.md.`
  Then the blocks below (group / label / type and values / default / help). The defaults are what `hook.sh` does when the key is
  absent (checked in the code: `ZRAM_ALGO:-lz4`, `TOUCHPAD_FLICK:-1`, `TABLET_MODE:-1`, `TABLET_KEYBOARD:-ime`,
  `TABLET_EXT_KEYBOARD:-desktop`, `ADAPTIVE_BRIGHTNESS:-1`, `FINGERPRINT:-1`, `CPU_PERFORMANCE:-0`, empty `DENSITY` = auto).
  The five Latitude 7320 blocks get `#@device Latitude 7320 Detachable`.

| Key | Group | Label | Type: values (default **bold**) | Help |
|---|---|---|---|---|
| ZRAM | Memory | Compressed memory (zram) | choice: **0=Off** \| 25%=Small (a quarter of the RAM) \| 1=Medium (half of the RAM) \| 75%=Large (three quarters of the RAM) \| 100%=Maximum (as much as the RAM) | Keeps more apps open before Android closes them, by compressing memory in RAM. Costs some CPU. Nothing is written to the disk. |
| ZRAM_ALGO | Memory | Compression type | choice: **lz4=lz4 (fastest)** \| zstd=zstd (fits more, more CPU) \| lzo-rle=lzo-rle | Used only when compressed memory is on. |
| RESOLUTION | Display | Make everything smaller | choice: **=Normal** \| 2400x1350=Smaller (about 20%) \| 2880x1620=Much smaller (about 33%) | Android draws at a larger size and the screen scales it down, so more fits. Made for 16:9 screens. |
| DENSITY | Display | Display scaling (dpi) | choice: **auto=Automatic** \| 160=160 (small) \| 200=200 \| 240=240 \| 260=260 (Google's own) \| 320=320 (large) | Automatic picks a size from the screen's resolution. A higher number makes everything bigger. |
| DEVICE_MODEL | Device | Device name | text: pattern `auto\|[A-Za-z0-9][A-Za-z0-9 ._+-]{0,39}`, max 40, hint `e.g. Surface Laptop 7`, default **empty** | The name in Settings > About and the name other devices see. Empty = Google's own; auto = this laptop's maker and model. |
| CPU_PERFORMANCE | Performance | Full CPU speed all the time | switch 1/0, **0** | Keeps every CPU core at its highest speed. Faster, but more heat and a shorter battery life. |
| TOUCHPAD_FLICK | Input | Quick touchpad flicks | switch 1/0, **1** | Makes short, quick swipes on the touchpad work. Turn it off only if the touchpad behaves strangely. |
| IGNORE_INPUT_DEVICES | Input | Input devices to ignore | text: pattern `[A-Za-z0-9][A-Za-z0-9 ._:+/-]*(, ?[A-Za-z0-9][A-Za-z0-9 ._:+/-]*)*`, max 100, hint `e.g. 2.4G Receiver`, default **empty** | Exact device names, separated by commas, that Android should not use. For example a wireless mouse whose receiver also reports a keyboard (that hides the on-screen keyboard). The names are in logs/boot-N/hwdetect.txt. |
| TABLET_MODE | Latitude 7320 | Tablet mode | switch 1/0, **1** | Switches between laptop and tablet mode when the keyboard cover is detached or attached. |
| TABLET_KEYBOARD | Latitude 7320 | When the cover is detached | choice: **ime=Show the on-screen keyboard** \| unbind=Turn the cover's keyboard off \| 0=Do nothing | What happens to typing while the keyboard cover is detached. |
| TABLET_EXT_KEYBOARD | Latitude 7320 | External keyboard in tablet mode | choice: **desktop=Switch to desktop mode** \| 0=Stay in tablet mode | When the cover is off and a USB or Bluetooth keyboard is connected. |
| ADAPTIVE_BRIGHTNESS | Latitude 7320 | Adaptive brightness support | switch 1/0, **1** | Lets Android set the screen brightness from the light sensor. You still turn it on in Settings > Display. |
| FINGERPRINT | Latitude 7320 | Fingerprint reader (experimental) | switch 1/0, **1** | Uses the laptop's fingerprint reader for unlocking. |

- [ ] **Step 4: Run** — `sh tools/test_cfg_editor.sh` → PASS; `sh -n usb/gbos.cfg`.

- [ ] **Step 5: Commit** — `gbos.cfg: #@ tags for the 13 user options (Updater app boot options)`

### Task 3: Ship the tagged copy as gbos/gbos.cfg.default

**Files:**
- Modify: `tools/make_system_update.sh` (`compose`, after the `SETFILES` loop): always add `gbos.cfg.default` with source
  `$(src_of gbos.cfg)`; `die` when that is empty.
- Modify: `usb/install.sh:116` area: `[ -f "$G/gbos.cfg.default" ] && FILES="$FILES gbos.cfg.default"` (same pattern as the apk).
- Modify: `tools/deploy_stick.sh:31`: after the loop, `put "$U/gbos.cfg" gbos.cfg.default`.
- Modify: `tools/make_gbos86_image.sh:92` area: copy `usb/gbos.cfg` to `$G/gbos.cfg.default` **before** any image-only edit of
  `$G/gbos.cfg`.
- Modify: `tools/test_system_update.sh`.

- [ ] **Step 1: Failing check** in `tools/test_system_update.sh` next to line 94: `the set ships gbos.cfg.default = the source's
  gbos.cfg` (the manifest has a ` gbos.cfg.default` line whose sha256 is that of `$SRC/gbos.cfg`; and no ` gbos.cfg` line).

- [ ] **Step 2: Run** `sh tools/test_system_update.sh` → FAIL on that check.

- [ ] **Step 3: Make the four changes above.** Also check that `sysupdate.sh`'s protected-path rule (`u == "gbos.cfg"`) does not
  match `gbos.cfg.default` (it compares the whole first component, so it does not; add a test line if the test file has a list).

- [ ] **Step 4: Run** `sh tools/test_system_update.sh` and `sh tools/test_deploy_stick.sh` → PASS; `sh -n usb/install.sh`.

- [ ] **Step 5: Commit** — `ship usb/gbos.cfg as gbos/gbos.cfg.default (sets, stick image, deploy, menu 1)`

### Task 4: The request wiring, the Java parser and the screen

**Files:**
- Modify: `usb/sysupdate.sh` `cmd_request`: two new cases.
- Modify: `updater-app/src/org/gbos86/updater/Root.java:96`: answer line limit 300 → 2000.
- Create: `updater-app/src/org/gbos86/updater/core/CfgOptions.java`
- Create: `updater-app/test/org/gbos86/updater/core/CfgOptionsTest.java`
- Create: `updater-app/src/org/gbos86/updater/BootOptions.java`
- Modify: `updater-app/src/org/gbos86/updater/SettingsActivity.java` `experimental()`: replace the "No experimental features
  right now" text with `contentCol.addView(BootOptions.card(this))`.
- Modify: `tools/test_cfg_editor.sh`

**Interfaces:**
- Consumes: Task 1's output format; Task 2's tags.
- Produces (`core/CfgOptions.java`, plain Java, no Android imports):
  - `static final class Option { String key, group, label, help, type, on, off, pattern, hint, def, device; int max;
    List<String[]> values; }` (`values` entries are `{value, label}`)
  - `static final class Parsed { String source, dmi; List<Option> options; List<String> skipped; Map<String,String> current; }`
  - `static Parsed parse(String body)`: the `cfg-read` answer → Parsed (skips blocks by the grammar above).
  - `static String check(Option o, String v)`: `null` when allowed, else the reason.
  - `static boolean shown(Option o, String dmi)`: `o.device == null || o.device.equals(dmi)`.
  - `static String value(Parsed p, Option o)`: the current value, or `o.def` when absent.
  - `static String changesText(Map<String,String> changes)`: `KEY=value\n` lines, keys in insertion order.

- [ ] **Step 1: Failing tests.**
  - `CfgOptionsTest.java` (same `check`/`ok`/`bad` style as `CoreTest`, prints `CFG_OPTIONS_TEST_PASS`): reads the `cfg-read`
    answer that `tools/test_cfg_editor.sh` saves for the fixture and for usb/gbos.cfg (path in `args[0]`, `args[1]`). It asserts:
    fixture → 3 options + `BROKEN` in `skipped`; `current` has `DEVICE_MODEL=Old Name`; `value(ZRAM)` = `0`; `check` refuses the
    same bad values as Task 1's list and accepts the listed ones; usb/gbos.cfg → 13 options, no skipped;
    `shown(TABLET_MODE, "Latitude 7320 Detachable")` and `!shown(TABLET_MODE, "Other")`; `changesText` output.
  - In `tools/test_cfg_editor.sh`: compile with `javac --release 8` like `tools/test_updater_core.sh:72` and run it; then the
    **drift check** `the Java and shell checks agree on every value`: for each option in usb/gbos.cfg, every listed value plus
    `60%`, `2`, `a b`, `$(id)`, an empty string, and a 41-character name. Java prints `KEY<TAB>value<TAB>ok|refused`, and the shell
    side gets the same verdict from `cfg-write` on a fresh fixture copy.
  - In `tools/test_cfg_editor.sh`: `request: cfg-read and cfg-write are request actions, the changes file is owner-checked` (grep
    `^    cfg-read)`, `^    cfg-write)` and `stat -c %u "$_ccf")" = "$_uid"` in usb/sysupdate.sh, the same grep style as
    `tools/test_system_update.sh:470`).

- [ ] **Step 2: Run** `sh tools/test_cfg_editor.sh` → FAIL (no CfgOptions class).

- [ ] **Step 3: Implement.**
  - `cmd_request`: `cfg-read)` runs `sh "$0" cfg-read` the way `cancel)` does, then `respond done`. `cfg-write)`: `_ccf=$_ad/files/cfg-changes.txt`;
    require a regular non-link file owned by `$_uid` (else `respond failed` "no changes from the app"); `head -c 4097` it to
    `$W/cfgchg`; `rm -f "$_ccf"`; run `sh "$0" cfg-write "$W/cfgchg"`; `respond done` on exit 0, else `respond failed` with its output.
  - `CfgOptions.java` per the interface and grammar.
  - `BootOptions.card(Activity a)`: an `M3.card` with eyebrow `BOOT OPTIONS`, title `Boot options`, and body `Saved in gbos.cfg on
    this laptop. Changes apply the next time it starts.` It loads `Root.call(a, "cfg-read", null, null)` on a background thread
    (the progress line says `Reading the boot options …`) and then, on the UI thread, draws an eyebrow per group in order of first
    appearance. Each shown option gets its label (`M3.titleMedium`), its help (`M3.bodySmall`) and a control:
    - switch: `CheckBox`. When the current value is neither `on` nor `off`, it is drawn as a choice instead.
    - choice: `Spinner` with the labels. A current value that is not listed adds an entry `Custom: <value>` at the end.
    - text: a single-line `EditText` with `hint`. On every change run `check`; on refusal show the reason in `M3Theme.error`.
  - Buttons: `Save` (filled; enabled only when something differs from the loaded value and every *changed* text passes `check`)
    and `Undo changes` (outlined; redraws from the last loaded answer). Save writes `files/cfg-changes.txt` (write a `.part` file,
    then rename) with only the changed keys, then calls `Root.call(a, "cfg-write", null, null)` on a thread. On success it redraws
    from the answer and shows a warning card: `Restart to apply` with a `Restart now` button. That button asks for confirmation in
    an `AlertDialog` ("Restart the laptop now?") and then calls `Root.call(a, "reboot", null, null)`. On failure the body text goes
    under the buttons in `M3Theme.error`.
  - The messages: `Root.NoService` → `Boot options can be changed here only on gbOS86 installed on the laptop's disk.`; an answer
    containing `unknown action`, or `source=none` → `Update gbOS86 to change boot options here.`; any other failure → its text.

- [ ] **Step 4: Run** `sh tools/test_cfg_editor.sh` → `CFG_EDITOR_TEST_PASS`; `sh tools/test_updater_core.sh` → PASS;
  `updater-app/build.sh --test-key` → builds with no error (the Android compile of `BootOptions`/`SettingsActivity`).

- [ ] **Step 5: Commit** — `Updater app: Settings > Experimental > Boot options (gbos.cfg editor)`

### Task 5: Documentation

**Files:**
- Modify: `docs/system-update.md`: under "The app", the two new request actions, the changes file, and the `.bak`. Under
  "Security", replace the line saying the app makes "no edits to `gbos.cfg`" with: the app can set only the tagged options, to
  values its tags allow, through the root service. Under "Files on GBOSSYS", add `gbos.cfg.default` and `gbos.cfg.bak`.
- Modify: `CHANGELOG.md`: a new top entry, "Boot options in the Updater app". Explain where it is (Settings > Experimental > Boot
  options), what it shows, that changes apply after a restart, that it works only on the installed system, and that editing
  gbos.cfg by hand still works.
- Modify: `README.md`: one sentence where gbos.cfg is explained, pointing to the app's Boot options.

- [ ] **Step 1:** Write the three changes.
- [ ] **Step 2:** `sh -n usb/hook.sh usb/install.sh usb/stage0_init.sh usb/apex_patch.sh usb/sysupdate.sh`;
  `sh tools/test_cfg_editor.sh`; `sh tools/test_system_update.sh` → all pass.
- [ ] **Step 3: Commit** — `docs: boot options in the Updater app`

Not in this plan: building the release APK, `tools/release.sh`, deploying to the stick, or a lab update. Those need the
maintainer's signing key and decision. Hardware findings go to `HANDOFF.md` after the first test on the laptop.
