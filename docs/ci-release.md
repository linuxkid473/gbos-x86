# Releasing a system update from GitHub Actions

`.github/workflows/release.yml` does what `tools/release.sh check` and `publish` do on the maintainer's computer, on an x86-64
runner: the same checks, the three test suites, the signed set, the delta and the feed. On the Mac the same job needs an emulated
container and an hour.

## Using it

Actions tab, **Release system update**, **Run workflow** on `main`. Leave *publish* off for a dry run (builds, checks and signs,
uploads nothing, keeps the feed and manifests as an artifact for three days); turn it on to upload `sysupdate-<seq>` and move
`sysupdate-feed`. GitHub asks the maintainer to approve the run (the `release` environment) before the job can read the key.

The first run, or a run after the Google build, kernel, modules or firmware pins changed, builds the *tree* (firmware, modules,
ksu, `super.img`: what git does not hold, `docs/system-update.md`) with `./build.sh --standard`, which downloads Google's 7.8 GB
recovery image and takes about 40 minutes. The tree (4.4 GB) is then cached; later runs take minutes.

## The Updater APK

It is signed with the app's own keystore, which is not in CI. After a change under `updater-app/`, build it on your computer and
upload it under the name the workflow looks for:

    h=$(git rev-parse HEAD:updater-app | cut -c1-12)
    APK_OUT=$PWD/gbos86-updater-$h.apk updater-app/build.sh
    gh release upload updater-apks gbos86-updater-$h.apk      # create the release once: gh release create updater-apks --notes "..."

The workflow stops with that command in its message when the APK for the current `updater-app/` is missing.

## What it needs (set once)

    gh secret set SYSUPDATE_KEY            --env release --repo OWNER/REPO < ~/.gbos86-signing/key/sysupdate-private.pem
    gh secret set SYSUPDATE_KEY_PASSPHRASE --env release --repo OWNER/REPO      # asks for it; the characters do not show

The key is the encrypted PEM from `tools/make_system_update.sh keygen`; the passphrase is the one chosen then. The `release`
environment requires the maintainer's approval and accepts `main` only.

## What this changes about the key

The project's own rule (`docs/system-update.md`, "The signing key") is that the private key stays offline. With this workflow a
copy of the encrypted key and its passphrase are GitHub secrets, which GitHub encrypts but which every workflow run on `main`,
after approval, can read. So:

* Keep push access to `main` to the maintainer. Read every pull request that touches `tools/`, `usb/`, `build.sh` or
  `.github/` before merging it: merged code runs with the secrets.
* The approval of a run is the last gate. Read the run's commit before approving.
* If the secrets might have leaked: delete them (Settings, Environments, release), make a new key
  (`tools/make_system_update.sh keygen`), put its public half in `usb/sysupdate.pub`, and every laptop needs one stick update.
* The offline key and its backup remain the way to publish without GitHub.
