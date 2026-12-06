# Build study (2026-11-26, branch `latitude-7320-integration`)

What was checked: `build.sh`, `tools/make_gbos86_image.sh`, `kernel/build_kernel.sh`, `tools/release.sh`, the 54 `tools/test_*`
scripts (all run on WSL, no root), `sh -n` on all 130 tracked shell scripts, and git history size.

## What is already good
- Every boot/install script passes `sh -n`.
- Tests ran with no privileges: 53 of 58 (54 shell + 4 Python) pass. Of the other 5:
  - 2 need root or a privileged container (`test_camera_fw_trace_kernel`, `test_sensor_overlay_mount`);
  - 2 Python tests only run in a particular way (`python3 -m tools.test_analyze_iio_trace` passes; `test_camera_7320_patch.py` needs a kernel source path as its argument);
  - **`test_ui_defaults.sh` really fails:** it looks for the blur and animation settings in `hook.sh`, but `540ef59` moved them to `optimize.sh` and the test was never updated. Nobody runs it, so nobody noticed.
- File-list drift between `install.sh`, the image builder, `install_dualboot.sh` and `deploy_stick.sh` is already caught by `test_build_lists.sh`.
- Downloads are hash-pinned, and build steps can be resumed.

## Findings (most important first)

| # | Problem | Evidence | Effect |
|---|---|---|---|
| 1 | **The module download no longer matches the kernel.** `build.sh` gets module tree r5 (kernel #42, release v40). The kernel in git is #64. | r5's `gbos-build-id` is `4d80…`, the local tree's is `668f…`. r5 is missing 13 modules: `intel-ipu6*`, `ov8856`, `ov5675`, `dw9714`, `int3472*`, `tps68470*`, `ipu-bridge`, `mwifiex_sdio`. `have_mods` only checks that one `.ko` file exists. | A fresh clone builds an image with no IPU6 camera or Surface Wi-Fi drivers. Modules whose symbol CRCs changed fail to load. Only builds that reuse a local `usb/modules/` are fine. |
| 2 | **No CI and no single test runner.** There is no `.github/workflows`. `release.sh check` runs 3 of the 54 tests. A test that needs root just exits with an error, and it looks the same as a real failure. Some tests print no PASS marker. | Ran all 54 by hand: about 3 minutes. | Breakage turns up late, on the stick. |
| 3 | **The kernel config is not a source file.** `build_kernel.sh` reads its base config back out of the last built `BOOTX64.EFI`. | `build_kernel.sh` lines 33-40 | There is no reviewable kernel config diff. A bad build is carried into every build after it. |
| 4 | **Each kernel adds ~33 MB to git.** `usb/out/BOOTX64.EFI` is tracked: 16 versions, 531 MB uncompressed. `ipu6-loopback` builds add another 58 MB. | `.git` is 392 MB | Clones are slow, and the repo is public. |
| 5 | **The image builder misses files without saying so.** `[ -f "$U/$f" ] && cp`: a missing `sysupdate.pub`, `gbos86-updater.apk`, `soft_gk` or `gbos_fp` still gives a "Done" image. | `make_gbos86_image.sh` line 91 | The image boots, but a feature is gone (screen lock, updates, fingerprint). |
| 6 | **The image builder is slow and uses a lot of disk.** It copies `super.img` (about 8 GB) into a stage directory, then copies it again into the FAT file and the `.img`. It also duplicates the module tree for `+` and non-`+` names. | lines 72-85 and 104-115 | That is about 3× the size of `super.img` on disk (README: 35 GB) and minutes of I/O on every build. |
| 7 | **Unpinned toolchain images.** `alpine:latest` plus `apk add` (network) on every image build. The Debian kernel image is not pinned by digest. | `make_gbos86_image.sh`, `fetch_installer_tools.sh`, `kernel/docker/Dockerfile` | Builds are not reproducible, and an image build can't run offline. |
| 8 | **Images don't record what they were built from.** Neither the image nor `gbos/` has a git commit or kernel build number. The name is just the date. | — | A tester's stick can't be traced to a commit. |
| 9 | **Stale bits.** `kernel/ci/BUILD_INFO` has been empty since 2026-10-15. The `build.sh` comment still says "v40: tag to be created" (it exists). HANDOFF's "Not done" list still says "never run on real hardware". | — | This misleads new contributors and agents. |

## Plan

Order: correctness first, then the safety net, then speed and size. Each step is one commit on `latitude-7320-integration` (not main, not lab).

**Phase 1: correct builds from a fresh clone (fixes #1, #5, #8). About half a day.**
1. `build.sh`: check that the module tree matches the kernel by `gbos-build-id` (`kernel/module_build_id.sh`), not by the presence of one `.ko`. On a mismatch, stop with "publish modules for kernel #N". The test is to run `have_mods` against r5 and confirm it now fails.
2. Publish a module tree for kernel #64 (r6) as a new release and update `MODS`/`MODS_SHA`. **This needs you:** it is an upload to the public repo.
   Long term, `build_kernel.sh` writes the tarball, and `release.sh check` refuses a kernel whose module release isn't published.
3. Image builder: split the list into required items (fail if missing) and optional items (log "not included: X").
4. Write `gbos/BUILD` into each image: git commit, dirty flag, kernel `#N`, module build id, Google build, and the flags used. stage0 copies it into `logs/boot-N/`.

**Phase 2: a safety net (#2). About half a day.**
5. Fix `test_ui_defaults.sh` so it checks `optimize.sh`. Then add `tools/run_tests.sh`. It runs every `test_*`, gives each a PASS / FAIL / SKIP result (tests that need root exit 77 = SKIP), and prints a summary. The tests with no PASS marker get one.
6. Point `release.sh check` and AGENTS.md at it instead of the hand-written list of 3 tests.
7. Optionally, a GitHub Actions workflow (`ubuntu-latest`, no Google files) that runs `sh -n`, the runner and shellcheck on pushes. **Your call:** the repo is public, so CI runs in the open.

**Phase 3: the kernel config as source (#3). About 2 hours.**
8. Commit `kernel/gbos_defconfig`, the full config extracted from kernel #64. `build_kernel.sh` uses it by default, and `configure_whl.py` changes then show up as diffs.
9. `test_camera_kernel_config.sh` (and friends) check the committed defconfig, not only the binary.

**Phase 4: faster, smaller image builds (#6, #7). About half a day.**
10. Stop copying `super.img` into the stage directory: `mcopy` it straight from `build/` or `lapis/parts`. Make the second copy of the module tree a symlink, or add it only inside the FAT image. Expected result: roughly 8 to 16 GB less disk and several minutes less per build. Measure before and after.
11. A small local `gbos-imgtools` Dockerfile (alpine pinned by digest, with mtools, dosfstools, sfdisk, e2fsprogs) built once. After that, image builds need no network. Pin `debian:trixie` by digest too.

**Phase 5: repo size (#4). Discuss first.**
12. New kernels go to a release asset (like the modules), and `build.sh` fetches them by sha. Git keeps only a pointer file. This changes your stick workflow (`deploy_stick.sh` reads `usb/out/`), so it needs your OK.
    Rewriting history to drop the old 500 MB is possible but breaks every clone and fork: not recommended.

**Phase 6: housekeeping (#9). 15 minutes.**
13. Delete `kernel/ci/BUILD_INFO`, fix the `build.sh` v40 comment, and update the HANDOFF "Not done" list.

## Decisions needed from you
- Publish module release r6 for kernel #64 (Phase 1, step 2)?
- Public GitHub Actions CI: yes or no?
- Move kernel binaries out of git (Phase 5)?
