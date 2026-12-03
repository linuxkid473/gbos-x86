# App Cast (phone mirroring) attestation — design

Date: 2026-12-03
Status: draft, awaiting maintainer approval
Scope: gbOS86 on the Latitude 7320, with the owner's own Pixel 6

## Intent / why

Google's Cross-device link between the Pixel 6 and the 7320 already works for
notifications and phone status (`usb/phonehub_fix.sh`). **App Cast** — streaming
the phone's apps onto the laptop screen — is still refused. The owner wants App
Cast working between two devices they own, on their own OS. This is
owned-device interoperability, the same goal `phonehub_fix.sh` already serves;
it is not an attack on a third party and ships no Google binary or key.

## What actually blocks it (observed / read)

- `phonehub_fix.sh` already sets Phenotype flag `45832059 = false` ("do not wait
  for attestation") for `com.google.ambient.streaming`, plus the discovery-gate
  and multi-device flags, and the link still comes up — but App Cast does not.
- The relevant failure we have is logged **on the laptop**: boot 46,
  `MultideviceSync: [ndb] Failed to get certificate chain`.
- Root cause chain (`usb/hook.sh` ~1518-1535, `AGENTS.md`): there is no
  Trusty/GSC TEE answering here, so keystore2 runs with
  `remote_provisioning.*.rkp_only 0` and KeyMint falls back to km_compat's
  **software** attestation key. Attested keys generate, but with a
  software-rooted chain that remote verifiers reject.
- So "the security" is **Android key attestation**: App Cast wants the receiver
  to present a hardware-backed, Google-rooted attestation, and this box can only
  produce a software-rooted one.

Crucial unknown: is the first hard stop **laptop-side** (the laptop's own GMS
gives up locally because it cannot build/attach a chain — which is what boot 46
literally shows) or **phone-side** (the Pixel receives a chain and rejects it as
software-rooted)? We have never driven App Cast far enough on the 7320 to see
the phone-side verdict. This gap decides whether approach 1 can win.

## Goals

- App Cast mirrors the Pixel's apps onto the 7320.
- Laptop-side first: a stick-deployable change in `usb/`, mirrored in the repo,
  behind a `gbos.cfg` knob, logging to `logs/boot-N/`, in the mould of
  `phonehub_fix.sh`.
- Keep a fully specified phone-side fallback ready, to use only if the evidence
  forces it.

## Non-goals

- The notification/status link (already done).
- App Cast over anything but the local network / existing Cross-device
  transport.
- A general Play Integrity / SafetyNet pass for other apps (a working Trusty VM
  would hand us that for free, but it is not the target).

## Anti-goals (would make this a failure even if mirroring worked)

- **No forged Google hardware root / leaked attestation keys.** That is an
  ecosystem-wide integrity break, not owned-device interop, and is out of bounds
  regardless of whether it would work.
- Nothing that weakens the laptop's own lock-screen or key security for the user.
- No Google OS image, key, token, or server address committed to this public repo.
- No change that silently breaks the existing working link.

## Constraints

- Laptop has no shell/adb; all evidence is logs on the stick (`AGENTS.md`
  workflow). Deploy = `tools/deploy_stick.sh`, user boots and picks 1.
- Not testable in QEMU: needs the real Pixel and real GMS. Hardware-only, same
  caution label as `phonehub_fix.sh` / `ror_clear.sh`.
- Android ships no `sqlite3`; Phenotype edits go through the existing
  `usb/phonehub-tool.jar` (app_process) as `phonehub_fix.sh` already does.
- Stick/`usb/` parity rule: any file on the stick gets the same change in `usb/`
  and a commit.

## Approaches considered

1. **Laptop-only (CHOSEN as primary).** Find where App Cast gives up and clear
   the lowest wall we can from the laptop. Sub-options, cheapest first (details
   below). Pro: in-repo, stick-deployable, matches the project; the honest
   Trusty-VM variant would also fix Widevine L1 etc. Con: may be impossible if
   the hard stop is a phone-side hardware-attestation check.
2. **Phone-side GMS patch (CHOSEN as documented backup).** Stop the Pixel's Play
   Services from demanding hardware attestation of the receiver (flag override or
   microG/Morphe-style bytecode patch on the phone). Pro: the guaranteed win if
   the wall is phone-side. Con: modifies the owner's daily-driver phone, lives
   outside this repo, needs root/Shizuku or a patched GMS on the Pixel.
3. **Forge a Google-rooted hardware attestation on the laptop (REJECTED).**
   Needs leaked attestation keys; see anti-goals.

Maintainer's call (2026-12-03): try 1, keep 2 designed as the backup.

## Approach 1 — design (primary)

Method, not a predetermined byte: **instrument, read, then pick the smallest
mechanism that clears the observed wall.** The specific flag/patch is left to the
builder because it cannot be known until the spike logs are read.

**Step 0 — spike: capture the real App Cast failure (do this first).**
A throwaway debug build/knob that, with full logging on
(`MultideviceSync`, `Phenotype`, `keystore2`, `com.google.ambient.streaming`,
and the attestation/IRPC tags), drives an App Cast attempt and saves it to
`logs/boot-N/appcast.txt`. Deliverable of the spike is just the answer to: *what
does keystore2 report when the chain fails, and does the Pixel ever render a
verdict?* No tests, throwaway, reported back before any real build.

**Decision tree from the spike:**

- **Wall A — laptop self-aborts** (keystore2 can't build the chain App Cast asked
  for, e.g. it requested an rkp_only / StrongBox / IRPC-provisioned key the
  software path can't satisfy, and GMS bails on the null result):
  - 1a. Redirect/relax the key request so the software KeyMint path produces
    *a* chain (flag override via `phonehub-tool.jar`, or the `rkp_only`/key-params
    already in `hook.sh`), pushing the decision to the phone. Re-capture.
  - 1b. If GMS still self-gates on `getCertificateChain`, a laptop-side override
    that lets its multidevice path proceed with the chain that exists. Lowest-risk
    form is a Phenotype flag (like `45832059`); a bytecode patch of the laptop's
    own GMS is the fallback within 1b.
- **Wall B — phone rejects the software-rooted chain:** laptop-only cannot
  satisfy this honestly except by making attestation genuinely hardware-backed:
  - 1c (stretch). Get the **Trusty security VM** to answer. It is already wired
    in `hook.sh` (`trusty_security_protected_vm_launcher`, `TRUSTY_VM=1`) but
    spins a core and never responds (HANDOFF 2026-10-22; `kvm_amd`/AMD-MSR path
    for it "never tried", HANDOFF 480 — note this box is the Intel 7320, so the
    AMD caveat is about a different machine). If it answered, the chain would be
    Google-rooted and Wall B passes legitimately. High effort/risk; attempt only
    if the spike shows Wall B is the stop and 1a/1b can't move it.
  - If 1c is infeasible → **fall to approach 2.**

**Shipping shape (whichever of 1a/1b lands):** a stick script `usb/appcast_fix.sh`
(or an extension of `phonehub_fix.sh`), service started at boot_completed, knob
`APPCAST_FIX` in `gbos.cfg` **defaulting off** until proven on hardware, log
`logs/boot-N/appcast.txt`, backups under `/data/local/tmp/`, added to
`install.sh` FILES + the three copy lists, with a host test like
`tools/test_phonehub_fix.sh`. 1c instead would be a `hook.sh`/VM change, no new
Google binary.

## Approach 2 — design (backup)

Trigger: the approach-1 spike shows a phone-side hardware-attestation wall that
1a/1b can't clear and 1c is infeasible.

Target: the Pixel 6's Play Services as the **sender/verifier**. Make it stop
requiring hardware attestation of the receiver, or accept a software-rooted chain
from a paired, owner-controlled device.

Mechanisms, cheapest first:
- 2a. A sender-side Phenotype flag override on the phone (the counterpart to the
  receiver's `45832059`), identified from the phone's own `MultideviceSync`
  logs. Needs root or Shizuku on the Pixel; reuses the `phenotype.db` method.
- 2b. A microG / Morphe-style bytecode patch of the phone's GMS multidevice
  attestation check (ties to the Morphe study: x86 is irrelevant here, it's an
  ARM64 phone; the patcher model is the reference, not the bundle).

Constraints specific to 2: modifies the owner's daily driver; lives in its own
notes/repo, not committed here; reversible (flag removal / unpatched GMS
restore). Documented now, built only on trigger, and only with the owner's
go-ahead at that point since it touches the phone.

## What's left to the builder

- The exact keystore2 error and whether the Pixel renders a verdict — produced by
  the step-0 spike, written into this doc before the real build.
- The specific flag id or patch site — chosen from the spike logs per the
  decision tree.
- Whether 1c (Trusty VM) is even worth a serious attempt — gated on the spike.

## Deployment & testing

- Per `AGENTS.md`: change on the stick + mirror in `usb/` + commit; kernel
  changes (only if 1c) go to both EFI copies.
- No QEMU coverage possible; host test for the script's SQL/.pb logic only.
  Hardware verification = read `logs/boot-N/appcast.txt` + the phone pairing UI.
- Public-repo rule: ship a runtime script like `phonehub_fix.sh`, never a Google
  binary/key/image.
