# App Cast dual capture — run one attempt, log both sides

**Why.** App Cast (phone mirroring) is *not* blocked by attestation — both the
laptop and the Pixel are clean on keys, and App Cast is enabled on the phone. The
block is the phone's companion-device **account-association** step: it opens and
self-aborts, so no laptop ever lands in the phone's device map
(`DtdiDeviceMap: availableDevices 0`). See
`docs/superpowers/specs/2026-12-03-appcast-attestation-design.md` and the
2026-12-03 HANDOFF line.

A default-verbosity Pixel bug report does **not** show why that step aborts
(release build, no app log). To get the reason we need **one** attempt captured
on both machines, at raised verbosity, with clocks we can line up:

- **Laptop:** `logs/boot-N/appcast.txt` — the `APPCAST_DEBUG` capture (lab ≥ 57).
- **Phone:** all log buffers at VERBOSE for the cross-device tags — via
  `tools/pixel_appcast_capture.sh`.

Everything lands under `build/` (gitignored). A phone log is personal data — it
is never committed (AGENTS.md).

---

## One-time: adb

`tools/pixel_appcast_capture.sh` needs `adb` (Google platform-tools, ~5 MB) on
PATH; it is not installed on this machine yet. Ask David before downloading
(AGENTS.md), then grab platform-tools from
<https://developer.android.com/tools/releases/platform-tools> and put `adb` on
PATH. WSL reaches the phone over the LAN, so no USB/usbipd is needed.

On the Pixel: **Settings → System → Developer options → Wireless debugging → ON.**

---

## Best path — verbose both sides (gets the abort reason)

1. **Laptop:** turn the capture on. In the Updater app's **Boot options**, enable
   **“Log phone mirroring (App Cast)”** (the `APPCAST_DEBUG` toggle), or set
   `APPCAST_DEBUG=1` in `gbos.cfg`. Boot the laptop into gbOS86 and reach the
   screen where you start phone mirroring — but don't start it yet.

2. **Mac/WSL:** pair once, then start the phone capture.
   ```bash
   tools/pixel_appcast_capture.sh pair <HOST:PAIR_PORT> <CODE>
   ```
   (From the phone's “Pair device with pairing code” dialog — `HOST:PAIR_PORT`
   and the 6-digit `CODE`.)
   ```bash
   tools/pixel_appcast_capture.sh run <HOST:CONNECT_PORT>
   ```
   (`HOST:CONNECT_PORT` is on the Wireless-debugging main screen — a **different**
   port from pairing. If already connected, just `run`.)

   It prints both clocks and `DO THE APP CAST ATTEMPT NOW`.

3. **Do the one attempt** on the laptop: start phone mirroring, let it fail.

4. **Mac/WSL:** press **Enter** (or Ctrl-C) in the capture terminal. It snapshots
   the phone's companion-device associations + cross-device state, resets the log
   tags, and prints a folder like `build/appcast-dual/<timestamp>/`
   (`pixel.txt`, `companiondevice.txt`, `ambient_streaming_service.txt`,
   `clock.txt`).

5. **Laptop → stick:** boot the stick and pick **1 (Update)** so the laptop's
   last boots copy to `gbos/logs/boot-N/nvme-logs/`, then plug the stick into the
   Mac. The matching file is `logs/boot-N/appcast.txt`.

6. **Hand both to Claude:** the `build/appcast-dual/<timestamp>/` folder **and**
   the laptop's `appcast.txt`. `clock.txt` lets the two be aligned.

---

## Fallback — no adb (weaker)

If adb isn't available, capture `APPCAST_DEBUG` on the laptop as above, note the
wall-clock time of the attempt, then on the phone take **Developer options → Take
bug report → Full report** right after the failure and share the zip. This is
what we did on 2026-12-03: it is enough to see the *shape* (signaling service
start, `ACCOUNT_ASSOCIATION` launching and self-finishing, empty Dtdi map) but
**not** the app-level reason for the abort. Use it only if the verbose path
isn't possible.

---

## What we're looking for in the pair

- Phone `pixel.txt`: what the `CompanionDeviceSetupActivity` / `ACCOUNT_ASSOCIATION`
  step logs just before it finishes (`app-request`) — consent skipped, association
  already present/stale, the `DevicePolicyManager: Found incompatible accounts`
  check, or a Nearby/WiFi transport failure before the link forms.
- `companiondevice.txt`: whether the laptop is already a (stale) association.
- Laptop `appcast.txt`: whether the laptop actually sends a stream/association
  request at the same instant the phone's step aborts.
