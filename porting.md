# Porting gbOS86 to a new Google build

Google's lapis build is pinned in [`lapis/BUILD`](lapis/BUILD) (currently `17068098`, `CL3B.260622.301.R2`, made from Google's delta OTA before its recovery image was published). A new build changes the
files our patches were made from. This page is the whole procedure; the tools do the mechanical parts and say what a person
has to look at.

```sh
tools/check_new_build.sh            # is there a newer lapis build? (also: tools/check_new_build.sh <build id you heard about>)
# edit lapis/BUILD (BUILD_ID, VERSION, URL); lapis/recovery.zip.sha256 is optional (see below), then:
rm -rf lapis/parts && python3 tools/fetch_google_parts.py recovery.zip lapis/parts   # or the delta, below
tools/pin_parts.sh                  # lapis/parts.sha256: the partitions build.sh accepts (port_build.sh --write also does it)
tools/port_build.sh --isa           # DRY RUN: re-patch, check anchors, scan for unsupported instructions. Touches nothing.
tools/port_build.sh --write --product   # when it says 0 FAIL: writes usb/patched/*, usb/libkm_compat.so, usb/system_ext_manifest.xml, usb/patched/MANIFEST, lapis/parts.sha256
sh tools/test_port_scripts.sh       # the boot scripts' patch logic under the stick's busybox: PORT_SCRIPTS_PASS
tools/deploy_stick.sh               # then boot the stick, choose 1 (Update), read stage0-dmesg.txt (below)
```

**Faster: Google's delta update instead of the recovery image.** A Googlebook gets new builds as OTA packages; the same
packages work here, and Google's update server offers a build before its recovery image is published:

```sh
tools/ota_check.py --partitions     # what Google offers lapis/parts' build: delta or full, size, target build, partition hashes
tools/ota_apply.py                  # downloads that package (16833189 -> 17068098: 120 MB), writes lapis/parts-<new build>
tools/port_build.sh lapis/parts-17068098 --isa   # dry run on the new set, as above
```

`ota_apply.py` checks every source partition's sha256 against the one the delta was made from before it writes anything, and
every result against the payload's own hash. The patching is AOSP's `ota_extractor` (update_engine code) from a pinned AOSP
CI `otatools.zip` (~520 MB once, cached in `build/ota/`), run in the gbos-erofs container with no network. `ota_check.py`
sends only the build fingerprint, build time and device name (no IMEI, MAC or serial; `tools/test_ota_tools.py` checks
that). `./build.sh` needs no checksum of the recovery image: it checks every partition it extracts against
`lapis/parts.sha256` (sizes and sha256 of the six partitions, `tools/pin_parts.sh`), which a delta-made `lapis/parts` gives as
well as the full image. A sha256 in `lapis/recovery.zip.sha256` is checked too when one is there. The image itself must be on
dl.google.com before `./build.sh` can make a stick (Google published 17068098's hours after its delta); laptops with the Updater
take Google's delta and need only the signed delta list (`tools/google_delta_feed.py`).

`PORT_KEEP=1 tools/port_build.sh ...` keeps the unpacked build in a docker volume (`gbos-port-work`), so re-runs skip the unpacking.
`docker volume rm gbos-port-work` forgets it.

## What is generated, and how it finds its place

Nothing is located by address or pinned by hash in a script any more. Patchers find their site by pattern or exported symbol,
and the scripts on the stick read [`usb/patched/MANIFEST`](usb/patched/MANIFEST), which `port_build.py` writes.

| Substitution | Tool | How it finds the site | If it finds nothing |
|---|---|---|---|
| `libz.so` (system, vendor): `adler32_z` never calls its AVX-VNNI helper | `tools/patch_libz_adler.py` | the `cmp $0x40,%rdx; jae` gate, `cmpl $0,x86_cpu_enable_simd; je; call` and the scalar entry bytes | exit 3; read the new `adler32_z` in `objdump -d` and adjust `GATE` |
| `libcrypto.so` (system, vendor, every APEX copy): our source-built BoringSSL `usb/patched/libcrypto.so`, one file for all | `tools/boringssl_replace.py` | `tools/boringssl-android/compare_exports.py`: every Google export present with the same type/size, same NEEDED and SONAME | falls back to `tools/sha_redirect.py` (WARN). For a new Google build, rebuild with `BORINGSSL_COMMIT=` set to the upstream commit whose exports match (`git log -S<new symbol>` in boringssl.googlesource.com), run `qemu_test.py`, copy `build/boringssl/libcrypto.so` to `usb/patched/` |
| `libcrypto_httpengine.so` (tethering APEX; Cronet's own BoringSSL, 323 exports under the version `INTERSECTED_SYMBOLS`): `usb/patched/libcrypto_httpengine.so`, our source-built BoringSSL of the `httpengine` flavour (`BORINGSSL_FLAVOR=httpengine tools/boringssl-android/build.sh`) | `tools/httpengine_replace.py` | `compare_exports.py`: every export with the same type, object size and symbol version, same SONAME, nothing extra NEEDED | exit 3, FAIL: Cronet TLS (every download in Play, Chrome-based apps) runs on the kernel emulator again |
| (fallback) `libcrypto.so`: SHA-NI block functions jump to the scalar ones | `tools/sha_redirect.py` | every `sha*` instruction, back to the function prologue, and the scalar sibling's prologue | exit 3 with `UNMATCHED`; add the new prologue to `FAMILIES` |
| `libkm_compat.so`: software KeyMint for every security level | `tools/patch_km_compat.py` | the exported `KeystoreCompatService::getKeyMintDevice` symbol, the first `mov %edx,%reg` in its prologue becomes `xor reg,reg` | exit 3; disassemble `getKeyMintDevice`, the level is argument 2 (`edx`) |
| `system_ext_manifest.xml`: VINTF without the Trusty KeyMint/RKP/SecureClock `<hal>`s | `port_build.py` | removes those three blocks from Google's own manifest, so it is always in sync with the build | WARN names the HAL that is no longer declared |

On the device, `hook.sh` (`gbos_bind_patches`), `early_patch.sh` and `apex_patch.sh` bind a patched file only over a file whose sha256 is
the one recorded in the MANIFEST, so a stale patch is never bound over a different library. They now log why when they do not:

```
hook: /new/system/lib64/libz.so NOT patched (original is 77f1..., patch was made for 371f...: run tools/port_build.sh)
hook: PATCH-STATUS 4 applied, 1 not applied
```

`PATCH-STATUS N applied, 0 not applied` in `stage0-dmesg.txt` is the one line that says a build is fully patched.
`apex_patch: ... left alone (sha256 ...)` lists APEX copies of libcrypto that no patch covers.

## Reading the `port_build` output

* `OK ... identical to the shipped file`: the patcher reproduces what is already in `usb/` (the proof that the tool, not a
  lucky hand edit, makes our patches; on builds 16452207, 16658739, 16693588 and 16833189 all six patches and the VINTF manifest match byte for byte).
* `FAIL ...`: a patch could not be made. Nothing is written. Fix the patcher's pattern (the table above), run again.
* `WARN anchor GONE: ...`: a file, line or property the boot scripts assume has moved or been renamed. Each line says what
  breaks and lists similar paths. Typical case: Google renames a Trusty-backed service's VINTF fragment, so `hook.sh` no longer hides
  it and boot hangs on it ("Waited one second for ..."): update the path in `hook.sh` and in `port_build.py`'s `anchors()` together.
* `WARN watched file ... CHANGED`: a file our overlay was copied from changed in Google's build (the audio HAL config,
  `sof-soundwire_*` configs, the vold fstab). Compare it with `usb/audio/` / the `hook.sh` code, merge the difference, and
  re-run with `--write` to record the new baseline.
* `FAIL isa ...: NOT emulated`: the build uses an instruction family the kernel emulator lacks (AVX-512, AMX, ...). It needs an
  emulator addition (`kernel/isa_emu_patch/`, kernel rebuild) or a CPU-feature gate, as for the existing ones. Instructions listed
  `OK ... emulated` need nothing.
* `OK other APEX libcrypto ... replaced by our BoringSSL too`: APEX copies with another hash (clearkey, crosfp, StrongBox) whose
  exports also match get their own `apex` line pointing at the same `patched/libcrypto.so`. `INFO other APEX libcrypto` means one
  did not match and stays Google's.

## What no tool can check (needs the laptop)

1. SELinux: `gbos.rc` names `u:r:shell:s0` and `u:r:hal_gatekeeper_default:s0`; a policy change would make init refuse a service.
2. First-stage init expectations of the new build (dm-linear layout, `super.layout`, bootdisk/vbmeta faking).
3. New Trusty-backed or GSC-backed services that did not exist before (they show up as a hang waiting on one).
4. Kernel: the vendor/system DLKMs are for Google's kernel and are not used, but the userspace may need newer kernel features
   than our android17-6.18 tree (`port_build` prints Google's kernel version for comparison).

Boot once, choose **1 (Update)** from the stick on the installed system to collect the logs, and read, in this order:
`stage0-dmesg.txt` (`PATCH-STATUS`, `hook:` lines, `FATAL`), `kmsg.log` (confirm `Linux version ... #N`), `logcat.txt` (crash loops, `drmhwc`).
Data carries over to a newer build; going back to an older one needs a data wipe.

## After a successful port

* Commit `usb/patched/`, `usb/libkm_compat.so`, `usb/system_ext_manifest.xml`, `lapis/BUILD`, `lapis/parts.sha256` (and `lapis/recovery.zip.sha256` when known).
* Add a dated line to `HANDOFF.md` (build id, what the tool reported, what the laptop showed).
* To ship the port to installed laptops without the stick: push the port commit, then `tools/publish_system_update.sh --key KEY.pem --tree <stick's gbos/>`
  (the laptops' app finds it on GitHub; the new `super.img` comes from the stick or, with the app's experimental setting, from Google's own
  download, which `tools/super_parts.py` checks is possible: see `docs/system-update.md`). For a bundle to copy by hand:
  `tools/make_system_update.sh build --key KEY.pem --tree <stick's gbos/> --commit <the port commit> --base <the last bundle's manifest>`
  ([`docs/system-update.md`](docs/system-update.md)). The bundle carries `super.img`, `super.layout` and the patches of the same commit; the laptop
  refuses it if `super.img` is another build than `patched/MANIFEST` names.
* `usb/make_super.py`, `tools/make_gbos86_image.sh` and the installer need no change: they take whatever is in `lapis/parts`.
