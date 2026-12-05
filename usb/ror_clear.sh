#!/system/bin/sh
# Fingerprint after the first unlock of a boot (log logs/boot-N/ror.txt). hook.sh starts it (service gbos_ror_clear) at
# boot_completed together with the fingerprint HAL; FINGERPRINT=0 in gbos.cfg turns both off.
#   ror_clear.sh LOG
# Play services' SystemUpdate prepares "resume on reboot" at every boot, a few seconds after the first password unlock
# ("Package<com.google.android.gms> requesting LSKF", NVMe boots 2-14 and stick boots 40-51, 2026-12-02). LockSettings
# then sets STRONG_AUTH_REQUIRED_FOR_UNATTENDED_UPDATE (flag 64) for every user: the next unlock is password-only and the
# lock screen does not listen for a finger until the password is typed once more. On a phone that only happens with a
# downloaded OTA waiting for its reboot; gbOS86 never applies Google's OTAs (its own updater does), so the escrow is never
# used. Clearing the request (cmd recovery clear-lskf PACKAGE, as root) makes LockSettings drop flag 64 for all users
# (services.jar: LockSettingsService$LocalService.clearRebootEscrow → noLongerRequireStrongAuth(64, USER_ALL)), so
# fingerprint behaves as on stock Android: password once after a boot, then fingerprint.
# Android's shell is mksh.

RC_OUT=${1:-/postinstall/gbos/logs/ror.txt}
RC_TRIES=${GBOS_ROR_TRIES:-5}		# clear-lskf attempts per request (the request may still be in flight)
RC_WAIT=${GBOS_ROR_WAIT:-2}		# seconds before each attempt

rc_log() { echo "$(date '+%H:%M:%S') $*" >> "$RC_OUT"; }

# rc_clear PACKAGE: clears that package's resume-on-reboot request; retries while LockSettings has not seen it yet.
rc_clear() {
  _i=1
  while [ "$_i" -le "$RC_TRIES" ]; do
    sleep "$RC_WAIT"
    _r=$(cmd recovery clear-lskf "$1" 2>&1)
    case $_r in
      *"status: success"*) rc_log "$1 prepared resume on reboot: cleared (attempt $_i), fingerprint stays available"; return 0;;
    esac
    _i=$((_i + 1))
  done
  rc_log "$1 prepared resume on reboot: clear FAILED after $RC_TRIES attempts ($_r); the next unlock needs the password"
  return 1
}

rc_log "watching for resume-on-reboot requests"
# The whole main buffer first (a request made before this started), then new lines.
logcat -b main -v brief -s RecoverySystem:I 2>/dev/null | while IFS= read -r _l; do
  case $_l in
    *"Package<"*"> requesting LSKF"*)
      _p=${_l#*Package<}; _p=${_p%%>*}
      case $_p in
        ""|*[!A-Za-z0-9._]*) rc_log "ignored a request line with an odd package name";;
        *) rc_clear "$_p";;
      esac;;
  esac
done
rc_log "logcat ended"
