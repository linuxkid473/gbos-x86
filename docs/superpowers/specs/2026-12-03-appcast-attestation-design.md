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

Crucial unknown — is the first hard stop laptop-side or phone-side? **RESOLVED
(2026-12-03, corrected): it is a phone-side attestation wall, but in the
CompanionDeviceManager SecureChannel, not keystore2/Play Integrity.** Four Pixel 6
(oriole) bug reports, lab 57, flag `45832059=0` live, trace it in two stages:

Stage 1 — 21:39 and 21:57 reports (before clearing stale associations):

- No keystore2 / Play Integrity / DroidGuard failure near the App Cast flow; the
  boot-46 `Failed to get certificate chain` signature did not reproduce. App Cast
  is **enabled** on the phone (`MULTIDEVICE_SYNC_APP_CAST ENABLED`,
  `CrossDeviceState ENABLED`, BetterTogether up to date).
- The flow **self-aborted at the account-association step** before reaching any
  attestation exchange: `ambient.streaming/.core.CompanionDeviceSetupActivity`
  action `ACCOUNT_ASSOCIATION` launched twice and finished in ~50 ms each;
  `DtdiDeviceMap: availableDevices 0`. Cause: **4 stale duplicate `profile=null`
  "ASUS Googlebook 14" associations (mId 4–7)** clogging the companion-device list.
  This is why the first reads said "not an attestation wall" — the flow never got
  that far.

Stage 2 — 23:09 report (after clearing the stale associations on the phone with
`debug.cdm.cdmservice.removal_time_window 1` + `cmd companiondevice
remove-inactive-associations`, keeping watch id=1 / buds id=2): the flow
progressed and hit the **real wall**.

- A QR → "Link devices" → App Cast approval makes **two** self-managed
  associations: **id=8 "os seus dispositivos" profile=`COMPANION_DEVICE_APP_STREAMING`**
  (the account/role enrolment) and **id=9 "ASUS Googlebook 14" profile=null** (the
  laptop device).
- The phone attaches a CDM transport to **id=9** and opens a Ukey2 SecureChannel.
  During `exchangeAttestation`, **system_server** (uid 1000,
  `com.android.server.companion.securechannel`) verifies the **laptop's**
  peer-device attestation via the AVF and fails:
  `AVF: Unable to parse/validate Android Attestation certificate(s)` →
  `AttestationVerificationPeerDeviceVerifier.validateCertificateChain` →
  `PKIXCertPathValidator.validate` fails → `verifyAttestation result: 4` →
  `CDM_SecureChannel: AttestationVerificationException: Failed to verify remote
  attestation` → `Detaching transport for association id=[9]`.
- No secure transport to the laptop ⇒ App Cast cannot stream; the phone's
  Link-devices window hangs (what the owner sees).

So this **is Wall B** — the phone rejects the laptop's software-rooted km_compat
attestation chain — but located in **AOSP's CDM framework on the phone**, not in
keystore2, Play Integrity, or a GMS Phenotype-gated path. The receiver-side flag
`45832059` ("don't wait for attestation") sits in GMS and cannot affect this
system_server check. A forged/leaked hardware root (OhMyKeymint etc.) *would*
satisfy PKIX here, which is exactly why it stays a refused anti-goal.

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

The wall is now identified (see the resolved block): the phone's CDM SecureChannel
rejects the laptop's software-rooted peer-device attestation chain (`id=9`,
AVF `result: 4`). The question is no longer *where* it stops but *which honest fix
clears it*:

- **1c — Trusty VM (honest laptop-side, back on the table).** If the Trusty
  security VM answered, KeyMint could produce a Google-hardware-rooted chain and
  the phone's `AttestationVerificationPeerDeviceVerifier` PKIX check would pass
  legitimately — the one honest laptop-only path, and it would also fix Widevine
  L1 etc. **Investigated 2026-12-03 (NVMe boots 13/14, lab 48; see HANDOFF):** the
  VM is not just "spinning". `hook.sh` starts `trusty_security_protected_vm_launcher`;
  the launcher falls back to a **non-protected** crosvm/KVM VM (protected
  unsupported, no pKVM on x86), `Loaded ELF kernel`, then the guest dies early and
  **silent** — crosvm (`crosvm_security`) is a zombie by boot_completed, and the
  guest has no `console=`/`earlycon` so it emits nothing we can read. Boot still
  completes (software KeyMint via `rkp_only=0`). **The feasibility question is
  whether non-protected is viable at all**, since this guest is wired for a
  protected pKVM environment (`--allow-ffa` "only settable on a protected vm",
  `enableHypervisorSpecificAuthMethod`, `IVmAttestation`, pvmfw boot) that x86 KVM
  does not provide; genuine Google desktop hw sets `protected_vm.supported=1`
  (hook hides it). Answering it needs the **guest console** — an instrumentation
  boot capturing the guest serial + crosvm exit to `logs/boot-N/trusty-vm.txt`
  (console cmdline is baked into the launcher/virtmgr; `early_vms.xml` is only
  name/cid/path — so capture means a guest `console=hvc0`/`earlycon` injection or
  a hand-rolled crosvm with `--serial type=file`). High effort/risk; the likely
  ceiling is the pKVM question.
- **Approach 2 — phone-side (owner's own phone).** Soften/skip the CDM
  peer-device attestation verification for the owner's laptop. Note this check is
  **AOSP `com.android.server.companion.securechannel` in system_server**, not a
  GMS flag — so 2a (a GMS Phenotype flag) likely does **not** reach it; it needs a
  framework-level override (a `device_config`/`AttestationVerificationManager`
  toggle if one exists) or a system patch. The phone already carries ReVanced GMS
  components (`app.revanced.android.gms.auth.proximity.securechannelservice`), so
  it is already modded — worth probing whether that framework check is reachable.
- **Confirm/benchmark with dual capture** if a laptop-side change is tried:
  laptop `logs/boot-N/appcast.txt` (APPCAST_DEBUG, lab ≥57) + phone cross-device
  tags at VERBOSE (`tools/pixel_appcast_capture.sh`, `docs/appcast-dual-capture.md`),
  watching for the `id=9` SecureChannel to reach `verifyAttestation result: 1`.
- Any **leaked-keybox / forged root** path (OhMyKeymint) is a refused anti-goal
  even though it would satisfy the PKIX check.

## Deployment & testing

- Per `AGENTS.md`: change on the stick + mirror in `usb/` + commit; kernel
  changes (only if 1c) go to both EFI copies.
- No QEMU coverage possible; host test for the script's SQL/.pb logic only.
  Hardware verification = read `logs/boot-N/appcast.txt` + the phone pairing UI.
- Public-repo rule: ship a runtime script like `phonehub_fix.sh`, never a Google
  binary/key/image.
