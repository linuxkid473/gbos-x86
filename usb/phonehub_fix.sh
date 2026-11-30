#!/system/bin/sh
# Phone Hub / phone mirror settings that live in Android's /data (log logs/boot-N/phonehub-fix.txt). hook.sh starts it
# (service gbos_phonehub_fix, root, seclabel u:r:shell:s0) at boot_completed; PHONEHUB_FIX=0 in gbos.cfg turns it off.
#   phonehub_fix.sh G LOG        G = the gbos dir as Android sees it (/postinstall/gbos)
#   phonehub_fix.sh --sql        print the flag-override SQL (tests)
# Ported from thewraith420/gbos-waydroid host/phonehub/gb-userfixes.sh steps 1-4 (MIT licence), which got Google's
# Cross-device link (com.google.ambient.streaming) working with a software KeyMint. Here it runs on the laptop itself,
# every boot, and changes only what is not already set:
#   1. user 0 (the headless system user): clear no_share_location and turn location on. Otherwise Android hides the
#      Wi-Fi name from every app, Nearby included, and the link cannot use the LAN.
#   2. ACCESS_LOCAL_NETWORK for the Cross-device app, in every user that has it.
#   3. Play services flag overrides, written as rows in that user's phenotype.db (the FLAG_OVERRIDE broadcast is refused on
#      a release-keys build):
#        com.google.ambient.streaming   45815550 = true   discovery gate
#                                       45832059 = false  do not wait for attestation (boot 46 stopped here:
#                                                         "MultideviceSync: [ndb] Failed to get certificate chain")
#        gms.multidevice                45742359 = true   multi-device group available
#      Then Play services' shared flag snapshot for the app (read before the app's own one) is moved aside and the app's
#      snapshot refreshed. This edits Play services' local database; nothing on Google's servers changes.
#   4. MultideviceSettings.pb: Quick Access and App Cast preferences on.
# phenotype.db exists only once the user has signed in and unlocked (CE storage), so it polls every GBOS_PH_POLL s (60)
# for up to GBOS_PH_WAIT s (1800). Backups of everything it overwrites go to /data/local/tmp/gbos-phonehub/.
# The phone still verifies this laptop's attestation before it offers App Cast (app streaming), so that part is
# expected to stay refused; the link itself (notifications, phone status) is what this is for.
# Android's shell is mksh.

PH_APP=com.google.ambient.streaming
PH_P_APP='com.google.ambient.streaming#com.google.ambient.streaming'
PH_P_MD='com.google.android.gms.multidevice#com.google.android.gms'

# $1 = config package, $2 = flag, $3 = 1|0: replace the override for every account Play services has state for.
ph_sql_for() {
  _c="(SELECT config_package_id FROM config_packages WHERE name='$1')"
  _o="(SELECT override_id FROM flag_overrides WHERE name='$2' AND config_package_id=$_c)"
  _es="(SELECT config_package_id, account_id, MAX(experiment_state_id) AS id FROM experiment_states WHERE config_package_id=$_c GROUP BY account_id)"
  cat <<EOS
DELETE FROM experiment_states_to_overrides WHERE override_id IN $_o;
DELETE FROM flag_overrides_to_commit WHERE override_id IN $_o;
DELETE FROM flag_overrides WHERE name='$2' AND config_package_id=$_c;
INSERT INTO flag_overrides (config_package_id, account_id, active, name, type, value, source) SELECT config_package_id, account_id, 1, '$2', 2, $3, 0 FROM $_es;
INSERT INTO experiment_states_to_overrides (experiment_state_id, override_id) SELECT es.id, o.override_id FROM $_es es JOIN flag_overrides o ON o.config_package_id=es.config_package_id AND o.account_id=es.account_id AND o.name='$2';
INSERT INTO flag_overrides_to_commit (override_id, config_package_id, account_id) SELECT override_id, config_package_id, account_id FROM flag_overrides WHERE name='$2' AND config_package_id=$_c;
EOS
}

ph_sql() {
  ph_sql_for "$PH_P_APP" 45815550 1
  ph_sql_for "$PH_P_APP" 45832059 0
  ph_sql_for "$PH_P_MD" 45742359 1
}

# One row per flag: flag, accounts Play services has state for, accounts whose override already has the value.
ph_check_for() {
  _c="(SELECT config_package_id FROM config_packages WHERE name='$1')"
  echo "SELECT '$2', (SELECT count(DISTINCT account_id) FROM experiment_states WHERE config_package_id=$_c), (SELECT count(DISTINCT account_id) FROM flag_overrides WHERE name='$2' AND active=1 AND value=$3 AND config_package_id=$_c)"
}

ph_check_sql() {
  echo "$(ph_check_for "$PH_P_APP" 45815550 1) UNION ALL $(ph_check_for "$PH_P_APP" 45832059 0) UNION ALL $(ph_check_for "$PH_P_MD" 45742359 1)"
}

if [ "${1:-}" = --sql ]; then ph_sql; echo "-- check"; ph_check_sql; exit 0; fi

G=${1:-/postinstall/gbos}
PH_OUT=${2:-$G/logs/phonehub-fix.txt}
PH_DATA=${GBOS_PH_DATA:-/data}
PH_W=${GBOS_PH_WORK:-$PH_DATA/local/tmp/gbos-phonehub}
PH_WAIT=${GBOS_PH_WAIT:-1800}
PH_POLL=${GBOS_PH_POLL:-60}

ph_log() { echo "$(date '+%H:%M:%S') $*" >> "$PH_OUT"; }
ph_tool() { CLASSPATH=$PH_W/phonehub-tool.jar app_process /system/bin org.gbos86.phonehub.Main "$@"; }
ph_stamp() { date '+%Y%m%d-%H%M%S'; }

mkdir -p "$PH_W" "${PH_OUT%/*}" 2>/dev/null
# app_process loads the dex from /data (the stick is vfat, mounted noexec for some readers).
cp "$G/phonehub-tool.jar" "$PH_W/phonehub-tool.jar" 2>/dev/null || { ph_log "no $G/phonehub-tool.jar: nothing done"; exit 0; }
chmod 644 "$PH_W/phonehub-tool.jar"
ph_log "phonehub_fix: start (wait up to ${PH_WAIT}s for a signed-in user)"

PH_LOC_DONE=0
PH_APPLIED=
ph_location() {
  [ "$PH_LOC_DONE" = 1 ] && return 0
  _r=$(ph_tool restrict get 0 no_share_location 2>&1 | tail -n 1)
  _m=$(settings --user 0 get secure location_mode 2>/dev/null)
  case "$_r" in
    *"= false") [ "$_m" = 3 ] && { ph_log "1. user 0 location: already on (mode 3, sharing allowed)"; PH_LOC_DONE=1; return 0; } ;;
    *"= true") ph_log "1. $(ph_tool restrict set 0 no_share_location false 2>&1 | tail -n 1)" ;;
    *) ph_log "1. user 0 location: cannot read the restriction: $_r"; return 1 ;;
  esac
  settings --user 0 put secure location_mode 3 2>/dev/null
  cmd location set-location-enabled true --user 0 >/dev/null 2>&1
  ph_log "1. user 0 location_mode now $(settings --user 0 get secure location_mode 2>/dev/null)"
  PH_LOC_DONE=1
}

ph_grant() {   # $1 = user
  pm list packages --user "$1" "$PH_APP" 2>/dev/null | grep -qx "package:$PH_APP" || return 0
  dumpsys package "$PH_APP" 2>/dev/null | grep -q 'ACCESS_LOCAL_NETWORK: granted=true' && return 0
  _g=$(pm grant --user "$1" "$PH_APP" android.permission.ACCESS_LOCAL_NETWORK 2>&1 | head -n 1)
  ph_log "2. user $1: grant ACCESS_LOCAL_NETWORK ${_g:-ok}"
}

# Returns 0 when every flag has its override for every account (and the app has state), 1 otherwise.
ph_flags() {   # $1 = user
  _gms=$PH_DATA/user/$1/com.google.android.gms
  _db=$_gms/databases/phenotype.db
  _st=$(ph_tool db "$_db" query "$(ph_check_sql)" 2>&1)
  _need=$(echo "$_st" | awk -F'\t' 'NR > 1 && $2 ~ /^[0-9]+$/ { if ($2 == 0) z++; else if ($3 < $2) n++ } END { if (z) print "noapp"; else if (n) print "yes"; else print "no" }')
  case "$_need" in
    no) [ -n "$(echo "$_st" | sed -n 2p)" ] && return 0
        ph_log "3. user $1: cannot read phenotype.db: $(echo "$_st" | tail -n 2 | tr '\n' ' ')"; return 1 ;;
    noapp) [ "${PH_NOAPP_LOGGED:-}" = "$1" ] || ph_log "3. user $1: Play services has no flag state for the Cross-device app yet (open it once): waiting"
           PH_NOAPP_LOGGED=$1; return 1 ;;
  esac
  case " $PH_APPLIED " in
    *" $1 "*) [ "${PH_STUCK_LOGGED:-}" = "$1" ] || ph_log "3. user $1: overrides written but the check still fails: $(echo "$_st" | sed 1d | tr '\t\n' ' ;') (not retried this boot)"
              PH_STUCK_LOGGED=$1; return 0 ;;
  esac
  PH_APPLIED="$PH_APPLIED $1"
  ph_log "3. user $1: flag state before: $(echo "$_st" | sed 1d | tr '\t\n' ' ;')"
  _b=$PH_W/phenotype-u$1-$(ph_stamp).db
  ph_log "   $(ph_tool db "$_db" backup "$_b" 2>&1 | tail -n 1)"
  ph_sql > "$PH_W/overrides.sql"
  ph_tool db "$_db" file "$PH_W/overrides.sql" 2>&1 | while read -r _l; do ph_log "   $_l"; done
  ph_log "   after: $(ph_tool db "$_db" query "$(ph_check_sql)" 2>&1 | sed 1d | tr '\t\n' ' ;')"
  # Play services' shared snapshot for the app is read before the app's own one and would hide the overrides.
  mkdir -p "$PH_W/hold"
  for _f in $(ls "$_gms/files/phenotype/shared" 2>/dev/null | grep -E 'y_xpBOai8TmjEndDHPChTQ|multidevice#com.google.android.gms'); do
    mv "$_gms/files/phenotype/shared/$_f" "$PH_W/hold/u$1-$(ph_stamp)-$_f" && ph_log "   moved shared snapshot $_f aside"
  done
  am force-stop --user "$1" "$PH_APP" >/dev/null 2>&1
  am start-foreground-service --user "$1" -n "$PH_APP/.multidevicesync.devicelink.dtdi.foreground.ForegroundDiscoveryService" >/dev/null 2>&1
  sleep 4
  ph_log "   refresh: $(am broadcast --user "$1" -a com.google.android.gms.phenotype.UPDATE -p "$PH_APP" --es com.google.android.gms.phenotype.PACKAGE_NAME "$PH_P_APP" 2>&1 | tail -n 1)"
  sleep 6
  am force-stop --user "$1" "$PH_APP" >/dev/null 2>&1
  return 1   # check again on the next poll
}

# Returns 0 when the settings file exists and both preferences are on.
ph_pb() {   # $1 = user
  _gms=$PH_DATA/user/$1/com.google.android.gms
  _f=$_gms/files/multidevice/settings/MultideviceSettings.pb
  [ -f "$_f" ] || return 1
  rm -f "$PH_W/pb.new"
  _r=$(ph_tool pbfix "$_f" "$PH_W/pb.new" 2>&1 | tail -n 1)
  [ -f "$PH_W/pb.new" ] || { case "$_r" in *" 0 entries"*) return 0 ;; esac; ph_log "4. user $1: pbfix: $_r"; return 1; }
  cp -p "$_f" "$PH_W/MultideviceSettings-u$1-$(ph_stamp).pb"
  # Stop Play services first so it cannot write its copy back; "cat >" keeps the file's owner, mode and label.
  am force-stop --user "$1" com.google.android.gms >/dev/null 2>&1
  cat "$PH_W/pb.new" > "$_f" && ph_log "4. user $1: MultideviceSettings.pb: $_r (App Cast, Quick Access on)"
  rm -f "$PH_W/pb.new"
  return 0
}

ph_users() {
  for _u in $(ls "$PH_DATA/user" 2>/dev/null); do
    [ "$_u" = 0 ] && continue
    [ -f "$PH_DATA/user/$_u/com.google.android.gms/databases/phenotype.db" ] && echo "$_u"
  done
}

PH_T=0
while :; do
  ph_location
  PH_ALL=0; PH_ANY=0
  for PH_U in $(ph_users); do
    PH_ANY=1
    ph_grant "$PH_U"
    ph_flags "$PH_U" || PH_ALL=1
    ph_pb "$PH_U" || PH_ALL=1
  done
  if [ "$PH_ANY" = 1 ] && [ "$PH_ALL" = 0 ]; then ph_log "phonehub_fix: all set"; break; fi
  if [ "$PH_T" -ge "$PH_WAIT" ]; then
    [ "$PH_ANY" = 1 ] && ph_log "phonehub_fix: stopped waiting (the settings file appears after opening Cross-device services once)" \
                       || ph_log "phonehub_fix: no signed-in user with Play services data after ${PH_WAIT}s"
    break
  fi
  sleep "$PH_POLL"; PH_T=$((PH_T + PH_POLL))
done
exit 0
