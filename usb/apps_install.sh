#!/system/bin/sh
# Install the bundled third-party APKs in gbos/apps/ with pm, at boot_completed.
# hook.sh adds the gbos_apps_install init service (seclabel u:r:shell:s0, oneshot, disabled) and starts it
# on sys.boot_completed=1 when gbos/apps/ holds any *.apk. Runs as root, like the Updater app's install step.
# Each APK is (re)installed only when its sha256 differs from the last install (stamp in /data/local/tmp);
# pm needs the framework, so this must not run before boot_completed. Nothing here is a Google OS binary.
#   apps_install.sh [G] [BOOTN]      G = gbos dir (Android's view, default /postinstall/gbos); BOOTN = boot number for the log path
# Pattern mirrors sysupdate.sh cmd_install_app. No "$"-less init constraints here (this is a shell script, not an .rc).

G=${1:-/postinstall/gbos}
N=${2:-0}
APPS=$G/apps
LOG=$G/logs/boot-$N/apps-install.txt
TMP=/data/local/tmp

[ -d "$APPS" ] || exit 0
mkdir -p "$G/logs/boot-$N" 2>/dev/null
# No APKs: nothing to do.
set -- "$APPS"/*.apk
[ -e "$1" ] || exit 0

echo "apps_install: $(date 2>/dev/null) boot $N" >> "$LOG" 2>/dev/null

for apk in "$APPS"/*.apk; do
  [ -f "$apk" ] || continue
  name=${apk##*/}; name=${name%.apk}
  stamp=$TMP/.gbos-app-$name.sha256
  h=$(sha256sum "$apk" 2>/dev/null | cut -c1-64)
  [ -n "$h" ] || { echo "$name: cannot hash $apk" >> "$LOG" 2>/dev/null; continue; }
  if [ "$(cat "$stamp" 2>/dev/null)" = "$h" ]; then
    echo "$name: $h already installed" >> "$LOG" 2>/dev/null
    continue
  fi
  # Copy to app-readable tmp first: pm (as the shell/install uid) cannot always read the stick mount directly.
  cp "$apk" "$TMP/$name.apk" || { echo "$name: copy to $TMP failed" >> "$LOG" 2>/dev/null; continue; }
  o=$(pm install -r "$TMP/$name.apk" 2>&1)
  echo "pm install $name.apk ($h): $o" >> "$LOG" 2>/dev/null
  rm -f "$TMP/$name.apk"
  case "$o" in *Success*) echo "$h" > "$stamp" ;; esac
done
exit 0
