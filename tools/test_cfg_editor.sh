#!/bin/sh
# Tests for the Updater app's boot options editor: usb/sysupdate.sh cfg-read / cfg-write (the root side), the #@ tags in usb/gbos.cfg,
# and the app's parser (updater-app/src/org/gbos86/updater/core/CfgOptions.java) agreeing with the root side on every value.
# Design: docs/superpowers/specs/2026-12-02-gbos-cfg-editor-design.md. No root, no laptop: a fake gbos/ folder and the stick's busybox.
#   sh tools/test_cfg_editor.sh              BUSYBOX=/path/busybox to choose the busybox (default: the main checkout's kernel/out/busybox)
# Prints CFG_EDITOR_TEST_PASS at the end.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BB=${BUSYBOX:-}
if [ -z "$BB" ]; then
  _c=$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null || true)
  [ -n "$_c" ] && _m=$(cd "$ROOT" && cd "$_c/.." && pwd) && [ -x "$_m/kernel/out/busybox" ] && BB=$_m/kernel/out/busybox
  [ -n "$BB" ] || [ ! -x "$ROOT/kernel/out/busybox" ] || BB=$ROOT/kernel/out/busybox
  [ -n "$BB" ] || BB=$(command -v busybox || true)
fi
[ -n "$BB" ] && [ -x "$BB" ] || { echo "no busybox: set BUSYBOX=" >&2; exit 1; }
T=$(mktemp -d); trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT HUP INT TERM
export BUSYBOX=$BB SU_BB=$BB SYSUPDATE_TEST=1 SYSUPDATE_KMSG=/dev/null TMPDIR=$T SYSUPDATE_DMI=$T/dmi
FAILS=0
ok() { echo "ok - $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
SU() { "$BB" sh "$ROOT/usb/sysupdate.sh" "$@"; }
HDR='# Set by the gbOS86 Updater app (Settings > Experimental > Boot options)'
echo "Latitude 7320 Detachable" > "$T/dmi"

# ------------------------------------------------------------------------------------------------ fixture
G=$T/g
fixture() {
  rm -rf "$G"; mkdir -p "$G"
  cat > "$G/gbos.cfg.default" <<'EOF'
# template
#@option ZRAM
#@group Memory
#@label Compressed memory
#@help Keeps more apps open.
#@help Costs some CPU.
#@type choice
#@values 0=Off | 1=Half | 75%=Most
#@default 0
#ZRAM=1
#@option CPU_PERFORMANCE
#@group Performance
#@label Full CPU
#@type switch
#@on 1
#@off 0
#@default 0
#@option DEVICE_MODEL
#@group Device
#@label Device name
#@type text
#@pattern auto|[A-Za-z0-9][A-Za-z0-9 ._+-]{0,39}
#@max 40
#@hint e.g. Surface Laptop 7
#@default
#@option BROKEN
#@label Broken
#@type choice
#@default x
#@option BADPAT
#@label Bad pattern
#@type text
#@pattern auto|[A-Za-z0-9 ._+-{0,39}
#@default
EOF
  printf '%s\n' 'MODE=boot' '# a comment' '#ZRAM=1' 'CPU_PERFORMANCE=1' 'CPU_PERFORMANCE=0' 'DEVICE_MODEL="Old Name"' '[ -f x ] && . x' > "$G/gbos.cfg"
}
chg() { printf '%s\n' "$@" > "$T/chg"; }
W() { SU cfg-write "$T/chg" --gbos "$G"; }

# ------------------------------------------------------------------------------------------------ cfg-read
fixture
SU cfg-read --gbos "$G" > "$T/r" 2> "$T/r.err"
grep '^#@' "$G/gbos.cfg.default" > "$T/g.tags"
check "cfg-read: source is gbos.cfg.default, dmi_product from SYSUPDATE_DMI, all #@ lines in order" \
  "[ \"\$(sed -n 1p '$T/r')\" = source=gbos.cfg.default ] && [ \"\$(sed -n 2p '$T/r')\" = 'dmi_product=Latitude 7320 Detachable' ] && grep '^#@' '$T/r' | cmp -s - '$T/g.tags'"
check "cfg-read: cur values = last active line, quotes stripped" \
  "grep -qx 'cur CPU_PERFORMANCE=0' '$T/r' && grep -qx 'cur DEVICE_MODEL=Old Name' '$T/r' && ! grep -q '^cur ZRAM=' '$T/r' && [ \$(grep -c '^cur ' '$T/r') = 2 ]"
rm "$G/gbos.cfg.default"; printf '%s\n' '#@option ZRAM' '#@label Z' '#@type switch' '#@on 1' '#@off 0' >> "$G/gbos.cfg"
check "cfg-read: falls back to gbos.cfg's own tags" "SU cfg-read --gbos '$G' | grep -qx 'source=gbos.cfg' && SU cfg-read --gbos '$G' | grep -qx '#@option ZRAM'"
fixture; rm "$G/gbos.cfg.default"
check "cfg-read: source=none when there are no tags" "SU cfg-read --gbos '$G' | grep -qx 'source=none'"

# ------------------------------------------------------------------------------------------------ cfg-write
fixture; cp "$G/gbos.cfg" "$T/orig"
chg CPU_PERFORMANCE=1; W > "$T/w" 2>&1; _r=$?
check "cfg-write: replaces the last active line only" \
  "[ $_r = 0 ] && [ \"\$(grep -n '^CPU_PERFORMANCE=' '$G/gbos.cfg' | tr '\n' ' ')\" = '4:CPU_PERFORMANCE=1 5:CPU_PERFORMANCE=1 ' ]"
check "cfg-write: every other line byte for byte" "[ \"\$(diff '$T/orig' '$G/gbos.cfg' | grep -c '^[<>]')\" = 2 ] && diff '$T/orig' '$G/gbos.cfg' | grep -qx '> CPU_PERFORMANCE=1'"
check "cfg-write: gbos.cfg.bak is the previous file" "cmp -s '$T/orig' '$G/gbos.cfg.bak'"
check "cfg-write: answers with cfg-read's output" "grep -qx 'source=gbos.cfg.default' '$T/w' && grep -qx 'cur CPU_PERFORMANCE=1' '$T/w'"
chg ZRAM=1; W > /dev/null 2>&1; chg ZRAM=75%; W > /dev/null 2>&1
check "cfg-write: appends a missing key once under the header" \
  "[ \"\$(grep -cxF '$HDR' '$G/gbos.cfg')\" = 1 ] && [ \"\$(grep -c '^ZRAM=' '$G/gbos.cfg')\" = 1 ] && [ \"\$(tail -n 2 '$G/gbos.cfg' | tr '\n' '|')\" = '$HDR|ZRAM=75%|' ]"
chg 'DEVICE_MODEL=Surface Laptop 7'; W > /dev/null 2>&1
check "cfg-write: quotes values with spaces" "grep -qx 'DEVICE_MODEL=\"Surface Laptop 7\"' '$G/gbos.cfg'"
chg 'DEVICE_MODEL='; W > /dev/null 2>&1
check "cfg-write: writes KEY= for an empty value" "grep -qx 'DEVICE_MODEL=' '$G/gbos.cfg'"
check "cfg-write: the result still sources" "\"$BB\" sh -c '. \"\$1\"; [ \"\$ZRAM\" = 75% ] && [ \"\$CPU_PERFORMANCE\" = 1 ] && [ -z \"\$DEVICE_MODEL\" ]' sh '$G/gbos.cfg'"

refused() { # NAME CHANGE-LINES...: cfg-write exits 1, says refused, changes nothing
  _n=$1; shift; fixture; cp "$G/gbos.cfg" "$T/orig"; chg "$@"
  W > "$T/w" 2>&1; _r=$?
  check "cfg-write refuses $_n" "[ $_r = 1 ] && grep -q '^refused' '$T/w' && cmp -s '$T/orig' '$G/gbos.cfg' && [ ! -e '$G/gbos.cfg.bak' ]"
}
refused "an unknown key" 'MODE=live'
refused "a skipped block's key" 'BROKEN=x'
refused "a text option whose #@pattern does not compile" 'BADPAT='
check "cfg-read: lists the skipped blocks with the reason" \
  "SU cfg-read --gbos '$G' > '$T/rs' 2>&1 && grep -q '^skipped BROKEN: ' '$T/rs' && grep -qx 'skipped BADPAT: #@pattern does not compile' '$T/rs' && [ \$(grep -c '^skipped ' '$T/rs') = 2 ]"
refused "a choice value not listed" 'ZRAM=60%'
refused "a switch value that is neither on nor off" 'CPU_PERFORMANCE=2'
refused "a text value failing the pattern" 'DEVICE_MODEL=-bad'
refused "command substitution" 'DEVICE_MODEL=$(id)'
refused "backticks" 'DEVICE_MODEL=`id`'
refused "a semicolon" 'DEVICE_MODEL=a;b'
refused "a double quote" 'DEVICE_MODEL=a"b'
refused "a tilde" 'DEVICE_MODEL=~/x'
refused "a 101-byte value" "DEVICE_MODEL=$(printf '%0101d' 0)"
refused "a line without =" 'ZRAM'
refused "a bad key" 'zram=1'
refused "one bad line among good ones" 'CPU_PERFORMANCE=1' 'ZRAM=60%'
fixture; cp "$G/gbos.cfg" "$T/orig"; _i=0; : > "$T/chg"; while [ $_i -lt 41 ]; do echo CPU_PERFORMANCE=1 >> "$T/chg"; _i=$((_i + 1)); done; W > "$T/w" 2>&1; _r=$?
check "cfg-write refuses a 41-line file" "[ $_r = 1 ] && grep -q '^refused' '$T/w' && cmp -s '$T/orig' '$G/gbos.cfg'"
fixture; { echo CPU_PERFORMANCE=1; printf '%05000d\n' 0; } > "$T/chg"; W > "$T/w" 2>&1; _r=$?
check "cfg-write refuses a 5000-byte file" "[ $_r = 1 ] && grep -q '^refused' '$T/w' && cmp -s '$T/orig' '$G/gbos.cfg'"

fixture; printf 'MODE=boot\r\nCPU_PERFORMANCE=0\r\nDEVICE_MODEL="Old Name"\r\n' > "$G/gbos.cfg"
check "cfg-read: a CRLF file's values come without the CR" "SU cfg-read --gbos '$G' | grep -qx 'cur DEVICE_MODEL=Old Name'"
chg CPU_PERFORMANCE=1 ZRAM=1; W > /dev/null 2>&1
check "cfg-write: in a CRLF file the changed lines source correctly, the others keep their CR" \
  "\"$BB\" sh -c '. \"\$1\"; [ \"\$ZRAM\" = 1 ] && [ \"\$CPU_PERFORMANCE\" = 1 ]' sh '$G/gbos.cfg' && [ \"\$(grep -c \"\$(printf '\r')\$\" '$G/gbos.cfg')\" = 2 ]"
fixture; printf 'MODE=boot\nKVM_TRACE=0' > "$G/gbos.cfg"; chg ZRAM=1; W > /dev/null 2>&1
check "cfg-write: no trailing newline -> the appended lines are on their own lines" "grep -qx 'KVM_TRACE=0' '$G/gbos.cfg' && grep -qx 'ZRAM=1' '$G/gbos.cfg'"
if [ "$(id -u)" != 0 ]; then
  fixture; cp "$G/gbos.cfg" "$T/orig"; chmod a-w "$G"; chg ZRAM=1; W > "$T/w" 2>&1; _r=$?; chmod u+w "$G"
  check "cfg-write: refuses when G is not writable" "[ $_r != 0 ] && cmp -s '$T/orig' '$G/gbos.cfg' && [ ! -e '$G/gbos.cfg.bak' ]"
fi
fixture; rm "$G/gbos.cfg.default"; chg ZRAM=1; W > "$T/w" 2>&1; _r=$?
check "cfg-write: refuses when there are no tags" "[ $_r = 1 ] && grep -q '^refused' '$T/w'"

# The app shows a failed cfg-write's text as it is: under the /postinstall lockdown su_stick_rw logs mount lines to stderr first,
# so cmd_request passes the output through su_cfg_failmsg (only the reasons).
eval "$(sed -n '/^su_cfg_failmsg() {/,/^}/p' "$ROOT/usb/sysupdate.sh")"
mkdir -p "$T/pi" "$T/rwd/stick/gbos"
printf '%s\n' "36 25 259:5 / $T/pi ro,nosuid - vfat /dev/sda1 ro" "37 25 259:5 / $T/rwd/stick rw,nosuid - vfat /dev/sda1 rw" > "$T/mi"
LW() { SU_MOUNTINFO="$T/mi" SU_PI="$T/pi" SU_RW_DIR="$T/rwd" "$BB" sh "$ROOT/usb/sysupdate.sh" cfg-write "$T/chg" --gbos "$G"; }
fixture; chg ZRAM=60%; LW > "$T/w" 2>&1
check "failmsg: a refusal under the lockdown shows only the refused line" \
  "grep -q 'sysupdate: ' '$T/w' && [ \"\$(su_cfg_failmsg < '$T/w')\" = 'refused ZRAM: the value is not one of its choices' ]"
if [ "$(id -u)" != 0 ]; then
  fixture; chmod a-w "$G"; chg ZRAM=1; LW > "$T/w" 2>&1; chmod u+w "$G"
  check "failmsg: a read-only volume shows only the reason, without the sysupdate: ERROR: prefix" \
    "_m=\$(su_cfg_failmsg < '$T/w'); [ \$(printf '%s\n' \"\$_m\" | wc -l) = 1 ] && case \"\$_m\" in 'cannot write '*) true;; *) false;; esac"
fi
check "failmsg: other output keeps its last 3 lines" "[ \"\$(printf 'a\nb\nc\nd\n' | su_cfg_failmsg)\" = \"\$(printf 'b\nc\nd')\" ]"

# ------------------------------------------------------------------------------------------------ menu 1 keeps the laptop's gbos.cfg
# install.sh write_installed_cfg replaces the laptop's gbos.cfg with the stick's; the previous one becomes gbos.cfg.before-update.
say() { :; }
eval "$(sed -n '/^write_installed_cfg() {/,/^}/p' "$ROOT/usb/install.sh")"
MS=$T/stickg; MN=$T/nsys; rm -rf "$MS" "$MN"; mkdir -p "$MS" "$MN"
printf '%s\n' 'MODE=live' 'ACTION=update' 'ZRAM=0' 'DENSITY=auto' > "$MS/gbos.cfg"
printf '%s\n' 'MODE=boot' 'ZRAM=75%' 'DENSITY=240' > "$MN/gbos.cfg"; cp "$MN/gbos.cfg" "$T/laptop"
G=$MS write_installed_cfg "$MN"
check "menu 1: gbos.cfg is the stick's without MODE=/ACTION=, plus MODE=boot" \
  "[ \"\$(tr '\n' '|' < '$MN/gbos.cfg')\" = 'ZRAM=0|DENSITY=auto|MODE=boot|' ] && [ ! -e '$MN/gbos.cfg.part' ]"
check "menu 1: the laptop's previous gbos.cfg is kept as gbos.cfg.before-update" "cmp -s '$T/laptop' '$MN/gbos.cfg.before-update'"
G=$MS write_installed_cfg "$MN"
check "menu 1 again with the same stick: gbos.cfg.before-update still holds the laptop's values" "cmp -s '$T/laptop' '$MN/gbos.cfg.before-update'"
rm -f "$MN"/*; G=$MS write_installed_cfg "$MN"
check "install (no gbos.cfg yet): no gbos.cfg.before-update" "[ -f '$MN/gbos.cfg' ] && [ ! -e '$MN/gbos.cfg.before-update' ]"

# ------------------------------------------------------------------------------------------------ restoring the saved values
G=$T/g
saved_fixture() {
  fixture
  printf '%s\n' 'MODE=live' 'ZRAM=75%' 'CPU_PERFORMANCE=2' 'DEVICE_MODEL="My PC"' 'BROKEN=x' > "$G/gbos.cfg.before-update"
}
saved_fixture; SU cfg-read --gbos "$G" > "$T/r" 2>&1
check "cfg-read: saved KEY=value for each tagged key gbos.cfg.before-update sets to an allowed value" \
  "grep -qx 'saved ZRAM=75%' '$T/r' && grep -qx 'saved DEVICE_MODEL=My PC' '$T/r' && [ \$(grep -c '^saved ' '$T/r') = 2 ]"
check "cfg-read: saved_bad KEY for a saved value the tags no longer allow" "grep -qx 'saved_bad CPU_PERFORMANCE' '$T/r' && [ \$(grep -c '^saved_bad ' '$T/r') = 1 ]"
fixture
check "cfg-read: no saved lines without gbos.cfg.before-update" "! SU cfg-read --gbos '$G' | grep -q '^saved'"
saved_fixture; cp "$G/gbos.cfg" "$T/orig"; SU cfg-restore --gbos "$G" > "$T/w" 2>&1; _r=$?
check "cfg-restore: sets the saved values, leaves the refused one" \
  "[ $_r = 0 ] && \"$BB\" sh -c '. \"\$1\"; [ \"\$ZRAM\" = 75% ] && [ \"\$DEVICE_MODEL\" = \"My PC\" ] && [ \"\$CPU_PERFORMANCE\" = 0 ] && [ \"\$MODE\" = boot ]' sh '$G/gbos.cfg'"
check "cfg-restore: gbos.cfg.bak is the previous file, the saved file set aside as .done" \
  "cmp -s '$T/orig' '$G/gbos.cfg.bak' && [ ! -e '$G/gbos.cfg.before-update' ] && [ -f '$G/gbos.cfg.before-update.done' ]"
check "cfg-restore: answers with cfg-read's output, without saved lines" \
  "grep -qx 'cur ZRAM=75%' '$T/w' && ! grep -q '^saved' '$T/w' && [ \$(grep -c '^#@option ZRAM' '$T/w') = 1 ]"
saved_fixture; cp "$G/gbos.cfg" "$T/orig"; SU cfg-restore --dismiss --gbos "$G" > "$T/w" 2>&1; _r=$?
check "cfg-restore --dismiss: gbos.cfg unchanged, the saved file set aside" \
  "[ $_r = 0 ] && cmp -s '$T/orig' '$G/gbos.cfg' && [ ! -e '$G/gbos.cfg.before-update' ] && [ -f '$G/gbos.cfg.before-update.done' ] && grep -qx 'source=gbos.cfg.default' '$T/w'"
fixture; SU cfg-restore --gbos "$G" > "$T/w" 2>&1; _r=$?
check "cfg-restore: refused when there is nothing saved" "[ $_r = 1 ] && grep -q '^refused' '$T/w'"
saved_fixture; printf '%s\n' 'CPU_PERFORMANCE=2' > "$G/gbos.cfg.before-update"; cp "$G/gbos.cfg" "$T/orig"; SU cfg-restore --gbos "$G" > "$T/w" 2>&1; _r=$?
check "cfg-restore: nothing allowed to restore -> gbos.cfg untouched, the file set aside" \
  "[ $_r = 0 ] && cmp -s '$T/orig' '$G/gbos.cfg' && [ ! -e '$G/gbos.cfg.bak' ] && [ -f '$G/gbos.cfg.before-update.done' ]"
if [ "$(id -u)" != 0 ]; then
  saved_fixture; cp "$G/gbos.cfg" "$T/orig"; chmod a-w "$G"; SU cfg-restore --gbos "$G" > "$T/w" 2>&1; _r=$?; chmod u+w "$G"
  check "cfg-restore: refuses when G is not writable, keeps the saved file" "[ $_r != 0 ] && cmp -s '$T/orig' '$G/gbos.cfg' && [ -f '$G/gbos.cfg.before-update' ]"
fi

# ------------------------------------------------------------------------------------------------ the tags in usb/gbos.cfg
fixture; rm "$G/gbos.cfg.default"; cp "$ROOT/usb/gbos.cfg" "$G/gbos.cfg.default"; cp "$ROOT/usb/gbos.cfg" "$G/gbos.cfg"
SU cfg-read --gbos "$G" > "$T/real" 2>&1
: > "$T/chg"; W > "$T/w" 2>&1
check "usb/gbos.cfg: 16 tagged options, no skipped blocks" "[ \"\$(grep -c '^#@option ' '$T/real')\" = 16 ] && ! grep -q '^skipped' '$T/real'"
check "usb/gbos.cfg: APPCAST_DEBUG is a tagged option" "grep -q '^#@option APPCAST_DEBUG$' '$T/real'"
_all=1
for _k in $(sed -n 's/^#@option //p' "$T/real"); do
  _blk=$(awk -v k="$_k" '/^#@option /{on=($2==k)} on' "$T/real")
  _vals=$(printf '%s\n' "$_blk" | sed -n -e 's/^#@\(on\|off\|default\) *//p' -e '/^#@values /{s/^#@values //;s/ | /\n/g;p}' | sed 's/=.*//')
  printf '%s\n' "$_vals" | while IFS= read -r _v; do
    printf '%s=%s\n' "$_k" "$_v" > "$T/chg"; cp "$ROOT/usb/gbos.cfg" "$G/gbos.cfg"
    W > "$T/w1" 2>&1 || { echo "  refused: $_k=$_v: $(head -n 1 "$T/w1")"; exit 1; }
  done || _all=0
done
check "usb/gbos.cfg: every default and every listed value is accepted by cfg-write" "[ $_all = 1 ]"
vars() { "$BB" sh -c '. "$1" >/dev/null 2>&1; set' sh "$1" | grep -v -e '^_=' -e '^PPID=' -e '^OPTIND=' -e '^PWD=' -e '^LINENO=' -e '^RANDOM=' -e '^SECONDS='; }
grep -v '^#@' "$ROOT/usb/gbos.cfg" > "$T/untagged.cfg"
check "usb/gbos.cfg's tags change nothing when it is sourced" "\"$BB\" sh -n '$ROOT/usb/gbos.cfg' && [ \"\$(vars '$ROOT/usb/gbos.cfg')\" = \"\$(vars '$T/untagged.cfg')\" ]"

# ------------------------------------------------------------------------------------------------ the app's parser (Java) agrees
[ -n "${JAVA_HOME:-}" ] && PATH=$JAVA_HOME/bin:$PATH
if command -v javac >/dev/null && command -v java >/dev/null; then
  fixture; SU cfg-read --gbos "$G" > "$T/fx.answer" 2>/dev/null
  mkdir -p "$T/cls"
  if javac -encoding UTF-8 --release 8 -Xlint:-options -d "$T/cls" "$ROOT/updater-app/src/org/gbos86/updater/core/CfgOptions.java" \
       "$ROOT/updater-app/test/org/gbos86/updater/core/CfgOptionsTest.java" > "$T/javac.log" 2>&1; then
    java -cp "$T/cls" org.gbos86.updater.core.CfgOptionsTest "$T/fx.answer" "$T/real" "$T/verdicts" > "$T/java.log" 2>&1; _r=$?
    grep -v '^ok' "$T/java.log" | sed 's/^/  java: /'
    check "CfgOptionsTest passes" "[ $_r = 0 ] && grep -qx CFG_OPTIONS_TEST_PASS '$T/java.log'"
    _agree=1; _n=0
    while IFS= read -r _line; do
      _k=$(printf '%s\n' "$_line" | cut -f1); _v=$(printf '%s\n' "$_line" | cut -f2); _j=$(printf '%s\n' "$_line" | cut -f3)
      printf '%s=%s\n' "$_k" "$_v" > "$T/chg"; cp "$ROOT/usb/gbos.cfg" "$G/gbos.cfg"; cp "$ROOT/usb/gbos.cfg" "$G/gbos.cfg.default"
      if W > /dev/null 2>&1; then _s=ok; else _s=refused; fi
      _n=$((_n + 1))
      [ "$_s" = "$_j" ] || { echo "  disagree: $_k=$_v java=$_j shell=$_s"; _agree=0; }
    done < "$T/verdicts"
    check "the Java and shell checks agree on every value ($_n probes)" "[ $_agree = 1 ] && [ $_n -gt 100 ]"
  else
    sed 's/^/  javac: /' "$T/javac.log" | head -n 20
    bad "CfgOptions.java compiles"
  fi
else
  echo "(no JDK: the Java parser checks are skipped)"
fi
check "request: cfg-read and cfg-write are request actions, the changes file owner-checked" \
  "grep -q '^    cfg-read)' '$ROOT/usb/sysupdate.sh' && grep -q '^    cfg-write)' '$ROOT/usb/sysupdate.sh' && grep -q 'stat -c %u \"\$_ccf\")\" = \"\$_uid\"' '$ROOT/usb/sysupdate.sh'"
check "request: cfg-restore and cfg-restore-dismiss are request actions, run with GBOSSYS writable" \
  "grep -q '^    cfg-restore|cfg-restore-dismiss)' '$ROOT/usb/sysupdate.sh' && grep -q '^case \"\$_cmd\" in .*|cfg-restore)' '$ROOT/usb/sysupdate.sh' && grep -q 'restore.*app request\\|cfg-restore' '$ROOT/updater-app/src/org/gbos86/updater/BootOptions.java'"

[ $FAILS = 0 ] && echo CFG_EDITOR_TEST_PASS || { echo "$FAILS check(s) failed"; exit 1; }
