#!/bin/sh
# Phone side of the App Cast dual capture (see docs/appcast-dual-capture.md).
#
# Grabs a Pixel's cross-device logs at VERBOSE during ONE App Cast attempt, so
# they can be lined up against the laptop's logs/boot-N/appcast.txt (APPCAST_DEBUG,
# lab >= 57). A default-verbosity bug report does NOT show why the phone's
# ACCOUNT_ASSOCIATION / CompanionDeviceSetup step aborts; this does, because it
# raises log.tag.* before the attempt and keeps the whole window.
#
# Needs adb (platform-tools) on PATH and the Pixel reachable over Wireless
# debugging. Nothing here is specific to one phone or account; it stores no
# secrets. Output goes under build/ (gitignored) and is never committed - a
# phone log is personal data (AGENTS.md).
#
# Usage:
#   tools/pixel_appcast_capture.sh pair <HOST:PAIR_PORT> <CODE>   # one time
#   tools/pixel_appcast_capture.sh run  [HOST:CONNECT_PORT]       # the capture
#   tools/pixel_appcast_capture.sh run                            # already connected
#
# On the phone: Settings > System > Developer options > Wireless debugging > ON.
#   "Pair device with pairing code" shows HOST:PAIR_PORT + CODE  -> use with `pair`.
#   The Wireless debugging main screen shows HOST:CONNECT_PORT    -> use with `run`.
#   (The two ports differ; pairing is one-time per host.)
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUTBASE=$ROOT/build/appcast-dual

# Cross-device / App Cast tags worth forcing to VERBOSE on the phone. Tags that
# gate on Log.isLoggable() stay silent until their log.tag.<T> property is set.
TAGS='CrossDevice Dtdi DtdiService MultideviceSync NearbyConnections NearbyMediums NearbyPresence Nearby MagicTether ExoSignaling ExoNearbySignaling DeviceLink CompanionDeviceManager Phenotype ProximityAuth'

die() { echo "pixel_appcast_capture: $*" >&2; exit 1; }

command -v adb >/dev/null 2>&1 || die 'adb not found on PATH.
  Install Google platform-tools (~5 MB, https://developer.android.com/tools/releases/platform-tools)
  and put adb on PATH, then re-run. (Ask David before downloading - AGENTS.md.)'

cmd=${1:-}
[ -n "$cmd" ] || die 'need a subcommand: pair | run   (see the header)'
shift || true

case "$cmd" in
  pair)
    [ $# -eq 2 ] || die 'usage: pixel_appcast_capture.sh pair <HOST:PAIR_PORT> <CODE>'
    echo "Pairing with $1 ..."
    adb pair "$1" "$2"
    echo "Paired. Now: tools/pixel_appcast_capture.sh run <HOST:CONNECT_PORT>"
    ;;

  run)
    if [ $# -ge 1 ]; then
      echo "Connecting to $1 ..."
      adb connect "$1" >/dev/null || die "adb connect $1 failed"
    fi
    # Exactly one device must be reachable, or filters below hit the wrong one.
    n=$(adb devices | awk 'NR>1 && $2=="device"{c++} END{print c+0}')
    [ "$n" = 1 ] || die "need exactly one connected device, saw $n (run: adb devices)"

    ts=$(date +%Y%m%d-%H%M%S)
    out=$OUTBASE/$ts
    mkdir -p "$out"

    # Raise verbosity for this session. Harmless, transient (cleared on reboot);
    # we reset them on stop anyway.
    for t in $TAGS; do adb shell "setprop log.tag.$t VERBOSE" >/dev/null 2>&1 || true; done

    # Clock correlation: write both ends' wall clock so the phone log and the
    # laptop appcast.txt can be aligned even if the phone clock drifts.
    {
      echo "mac_utc   $(date -u +%Y-%m-%dT%H:%M:%S.%3NZ 2>/dev/null || date -u)"
      echo "phone_now $(adb shell date '+%Y-%m-%d %H:%M:%S.%3N %z' 2>/dev/null | tr -d '\r')"
      echo "device    $(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r') / $(adb shell getprop ro.build.fingerprint 2>/dev/null | tr -d '\r')"
    } > "$out/clock.txt"
    cat "$out/clock.txt"

    adb logcat -c >/dev/null 2>&1 || true   # start from a clean buffer

    pix=$out/pixel.txt
    echo "Capturing all buffers at VERBOSE -> $pix"
    adb logcat -b all -v threadtime -v uid > "$pix" 2>&1 &
    logpid=$!

    # Restore tags + grab the association snapshot + stop logcat, once.
    stop() {
      trap - INT TERM
      kill "$logpid" 2>/dev/null || true
      wait "$logpid" 2>/dev/null || true
      echo
      echo "Snapshotting companion-device associations + cross-device state ..."
      adb shell dumpsys companiondevice > "$out/companiondevice.txt" 2>&1 || true
      # The Dtdi device map lives in the GMS cross-device dump; keep it if present.
      adb shell "dumpsys activity service com.google.ambient.streaming" > "$out/ambient_streaming_service.txt" 2>&1 || true
      for t in $TAGS; do adb shell "setprop log.tag.$t \"\"" >/dev/null 2>&1 || true; done
      echo
      echo "Saved:"
      echo "  $pix"
      echo "  $out/companiondevice.txt"
      echo "  $out/ambient_streaming_service.txt"
      echo "  $out/clock.txt"
      echo
      echo "Send the whole folder to Claude:  $out"
      exit 0
    }
    trap stop INT TERM

    echo
    echo "=============================================================="
    echo " DO THE APP CAST ATTEMPT NOW on the laptop (open phone mirroring)."
    echo " Let it fail, then press Enter here (or Ctrl-C) to stop."
    echo "=============================================================="
    # shellcheck disable=SC2034
    read -r _ || true
    stop
    ;;

  -h|--help|help)
    sed -n '2,25p' "$0"
    ;;

  *)
    die "unknown subcommand: $cmd (pair | run)"
    ;;
esac
