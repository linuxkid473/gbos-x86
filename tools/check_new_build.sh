#!/bin/sh
# check_new_build.sh: is there a newer Googlebook OS (lapis, x86) build than the one in lapis/BUILD?
#
#   1. reads Google's own recovery catalog (dl.google.com/.../production_recovery.json, ~2.5 KB): every lapis entry
#      with its channel, build id, URL and date. This is the authoritative answer;
#   2. asks dl.google.com whether the pinned recovery.zip is still served (size compared with the sha file's record);
#   3. as a fallback, scrapes build ids from a third-party index (aluminium-os.com, same board page) and from cros.tech's version table;
#      neither is Google, both can lag or change layout, so treat "nothing newer" as "nothing newer that they list";
#   4. with an id as argument (a build you heard about), probes dl.google.com/.../lapis-user/<id>/recovery.zip directly;
#   5. asks Google's update server what it offers lapis/parts' build (tools/ota_check.py; needs dump.erofs or docker), which knows new builds first.
# Prints what it found and, for a newer build, the exact steps from porting.md. Downloads nothing but headers, the small catalog and two HTML pages.
#   tools/check_new_build.sh [BUILD_ID]
. "$(dirname "$0")/../lapis/BUILD"
UA="gbos86-check/1"
head_of() { curl -sIL -A "$UA" --max-time 20 "$1" 2>/dev/null; }
CATALOG=${GBOS_RECOVERY_CATALOG:-https://dl.google.com/dl/edgedl/device/recovery/production_recovery.json}
echo "pinned: $BOARD $BUILD_ID ($VERSION)"
# Google's catalog: one line per $BOARD entry: "<build id> <channel> <date> <build identifier> <url>"
CAT=$(curl -s -A "$UA" --max-time 25 "$CATALOG" 2>/dev/null | python3 -I -c '
import json, sys
try:
    items = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for x in items if isinstance(items, list) else []:
    if x.get("device") != sys.argv[1]:
        continue
    bid = (x.get("buildidentifier") or "").split("_")[0]
    if bid.isdigit():
        print(bid, x.get("channel", "?"), x.get("dateupdated", "?"), x.get("buildidentifier", "?"), x.get("url", "?"))
' "$BOARD")
if [ -n "$CAT" ]; then echo "Google's recovery catalog:"; printf '%s\n' "$CAT" | sed 's/^/  /'
else echo "Google's recovery catalog: no $BOARD entry (or no network)"; fi
H=$(head_of "$URL")
case $(printf '%s' "$H" | head -1) in *200*) echo "  still served: $(printf '%s' "$H" | grep -i '^content-length\|^x-identity-content-length' | tr -d '\r' | tr '\n' ' ')";; *) echo "  NOT served any more (or no network): $(printf '%s' "$H" | head -1 | tr -d '\r')";; esac
echo "listed elsewhere:"
for src in "https://aluminium-os.com/googlebookos/googlebook-lapis/" "https://aluminium-os.com/googlebookos/"; do
  curl -s -A "$UA" --max-time 25 "$src" 2>/dev/null | grep -oE '(lapis-user/[0-9]+|[0-9]{7,9}_CL[0-9A-Z]+\.[0-9]+\.[0-9]+\.R[0-9]+)' | sort -u | sed "s#^#  $src: #"
done
curl -s -A "$UA" --max-time 25 "https://cros.tech/googlebooks/" 2>/dev/null | tr '<>' '\n\n' | grep -E 'lapis|CL[0-9A-Z]+\.[0-9]+\.[0-9]+\.R[0-9]+' | head -4 | sed 's/^/  cros.tech: /'
NEWER=
if [ -n "$1" ]; then
  U="https://dl.google.com/device/recovery/lapis-user/$1/recovery.zip"
  case $(head_of "$U" | head -1) in *200*) echo "build $1 EXISTS at $U"; [ "$1" != "$BUILD_ID" ] && NEWER=$1;; *) echo "build $1: not served";; esac
fi
# aluminium-os.com answers 403 to curl at times, so cros.tech's page (its "Latest recovery image" row carries lapis-user/<id>) is read as well
IDS=$( { curl -s -A "$UA" --max-time 25 "https://aluminium-os.com/googlebookos/googlebook-lapis/" 2>/dev/null; curl -s -A "$UA" --max-time 25 "https://cros.tech/googlebook/lapis/" 2>/dev/null; } | grep -oE 'lapis-user/[0-9]+' | sed 's#.*/##' | sort -u)
IDS="$IDS $(printf '%s\n' "$CAT" | awk 'NF {print $1}')"
for i in $(printf '%s\n' $IDS | sort -u); do [ "$i" -gt "$BUILD_ID" ] 2>/dev/null && NEWER="$NEWER $i"; done
# Google's update server (the check-in a Googlebook makes; tools/ota_check.py) knows a build before its recovery image is
# in the catalog. Asked for lapis/parts' build, which is the pinned one after ./build.sh.
R=$(cd "$(dirname "$0")/.." && pwd)
if [ -f "$R/lapis/parts/vendor_a.img" ]; then
  ERR=$(mktemp)
  OTA=$(python3 -I "$R/tools/ota_check.py" --from "$R/lapis/parts" 2>"$ERR"); ORC=$?
  WHY=$(tail -n 1 "$ERR"); rm -f "$ERR"
  OPOST=$(printf '%s\n' "$OTA" | sed -n 's/^OTA_POST=//p'); OTYPE=$(printf '%s\n' "$OTA" | sed -n 's/^OTA_TYPE=//p')
  OSIZE=$(printf '%s\n' "$OTA" | sed -n 's/^OTA_SIZE=//p'); OID=$(printf '%s\n' "$OPOST" | sed -n 's#.*/\([0-9][0-9]*\):.*#\1#p')
  if [ -n "$OID" ]; then
    echo "update server: offers $OPOST ($OTYPE, $((OSIZE / 1000000)) MB)"
    [ "$OID" -gt "$BUILD_ID" ] 2>/dev/null && case " $NEWER " in *" $OID "*) ;; *) NEWER="$NEWER $OID"; OTAONLY=$OID;; esac
  elif [ "$ORC" = 1 ]; then
    echo "update server: no update offered for lapis/parts' build"
  else
    echo "update server: NOT CHECKED (${WHY:-ota_check.py exit $ORC})"; UNCHECKED=1
  fi
else
  echo "update server: NOT CHECKED (no lapis/parts/vendor_a.img: ./build.sh makes it)"; UNCHECKED=1
fi
if [ -n "$NEWER" ]; then
  echo; echo "NEWER build(s): $NEWER"
  [ -n "${OTAONLY:-}" ] && echo "  ($OTAONLY: only the update server knows it so far. tools/ota_apply.py builds lapis/parts-$OTAONLY from its package now,
   to port and test; a release still needs its recovery.zip on dl.google.com for lapis/BUILD's URL)"
  echo "  1. edit lapis/BUILD (BUILD_ID, VERSION, URL) and ./build.sh  -> new lapis/parts"
  echo "  2. tools/port_build.sh --isa            (dry run: patches, anchors, instruction scan)"
  echo "  3. tools/port_build.sh --write --product; sh tools/test_port_scripts.sh"
  echo "  see porting.md"
else
  echo; echo "no build newer than $BUILD_ID found${UNCHECKED:+ (update server not checked)}"
fi
