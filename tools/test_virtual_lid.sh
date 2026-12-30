#!/bin/sh
# Host tests for usb/hook.sh's virtual lid switch (issue 105): gbos_virtual_lid_config decides from /sys/class/drm and
# /proc/bus/input/devices whether to queue the uinput service, writes the device description, and the service is wired
# into gbos.rc ("on boot").
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

sed -n '/^gbos_virtual_lid_config() {/,/^}/p' "$ROOT/usb/hook.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || fail "gbos_virtual_lid_config missing"
. "$T/fn.sh"

log() { echo "$*" >> "$T/log"; }
N=7
SYSFS=$T/sys
GBOS_INPUT_DEVICES=$T/devices
GBOS_NEW_ROOT=$T/new
GBOS_VIRTUAL_LID_JSON=$T/lid.json
mkdir -p "$T/new/system/bin"
: > "$T/new/system/bin/uinput"

connectors() { rm -rf "$T/sys"; mkdir -p "$T/sys/class/drm"; for c in "$@"; do mkdir "$T/sys/class/drm/$c"; done; }
run() { rm -f "$T/log" "$T/lid.json"; : > "$T/log"; gbos_virtual_lid_config; }
queued() { [ -n "$GBOS_VIRTUAL_LID_SERVICE" ] && [ "$GBOS_VIRTUAL_LID_START" = "    start gbos_virtual_lid" ]; }

cat > "$T/devices.desktop" <<'EOF'
I: Bus=0019 Vendor=0000 Product=0003 Version=0000
N: Name="Sleep Button"
P: Phys=PNP0C0E/button/input0
B: PROP=0
B: EV=3
B: KEY=4000 0 0

I: Bus=0000 Vendor=0000 Product=0000 Version=0000
N: Name="HDA Intel PCH Mic"
B: PROP=0
B: EV=21
B: SW=10

I: Bus=0000 Vendor=0000 Product=0000 Version=0000
N: Name="HDA Intel PCH HDMI/DP,pcm=3"
B: PROP=0
B: EV=21
B: SW=140
EOF
{ cat "$T/devices.desktop"; printf '\nI: Bus=0019 Vendor=0000 Product=0005 Version=0000\nN: Name="Lid Switch"\nB: EV=21\nB: SW=1\n'; } > "$T/devices.lid"

# 1. The HP Elite Mini of issue 105: DP-1..3, HDMI-A-1..4, no eDP; only jack switches (SW=10, SW=140).
connectors card1-DP-1 card1-DP-2 card1-DP-3 card1-HDMI-A-1 card1-HDMI-A-2 card1-HDMI-A-3 card1-HDMI-A-4 card1-Writeback-1
cp "$T/devices.desktop" "$T/devices"
unset VIRTUAL_LID || true
run
queued || fail "desktop: service not queued ($(cat "$T/log"))"
grep -q 'virtual lid switch (open) queued: no built-in panel connector, no lid switch' "$T/log" || fail "desktop: log line"
ok "desktop without a lid switch gets the virtual lid"

# The service line: no "$" (init property), logs to boot-N, keeps the pipe open, has a seclabel.
printf '%s\n' "$GBOS_VIRTUAL_LID_SERVICE" > "$T/svc"
head -n 1 "$T/svc" | grep -q '^service gbos_virtual_lid /system/bin/sh -c "(cat /dev/gbos-virtual-lid.json; exec sleep 2147483647) | /system/bin/uinput - > /postinstall/gbos/logs/boot-7/virtual-lid.txt 2>&1"$' \
  || fail "service line: $(head -n 1 "$T/svc")"
! grep -q '\$' "$T/svc" || fail "service block contains a \$ (init would read a property)"
grep -q '^    seclabel u:r:shell:s0$' "$T/svc" && grep -q '^    disabled$' "$T/svc" && grep -q '^    group root input$' "$T/svc" \
  || fail "service options"
ok "service block"

# The device description: valid JSON, EV_SW (5) and SW_LID (0).
python3 - "$T/lid.json" <<'PY' || fail "device description"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["command"] == "register" and d["id"] == 1 and d["name"] == "gbos virtual lid", d
cfg = {c["type"]: c["data"] for c in d["configuration"]}
assert cfg == {"UI_SET_EVBIT": [5], "UI_SET_SWBIT": [0]}, cfg
PY
ok "device description is JSON with EV_SW/SW_LID"

# 2. A laptop: eDP connector -> nothing, whatever the input devices.
connectors card1-eDP-1 card1-DP-1 card1-HDMI-A-1
run
! queued || fail "eDP laptop got the virtual lid"
[ ! -e "$T/lid.json" ] || fail "eDP laptop: description written"
ok "eDP laptop: none"
connectors card0-LVDS-1 card0-VGA-1
run; ! queued || fail "LVDS laptop got the virtual lid"
connectors card0-DSI-1
run; ! queued || fail "DSI tablet got the virtual lid"
ok "LVDS / DSI: none"

# 3. A desktop that has a lid switch device (some all-in-ones): nothing.
connectors card1-DP-1 card1-HDMI-A-1
cp "$T/devices.lid" "$T/devices"
run; ! queued || fail "lid switch present but virtual lid queued"
ok "existing lid switch: none"

# 4. No connectors at all (no GPU driver yet): nothing, logged.
connectors
cp "$T/devices.desktop" "$T/devices"
run; ! queued || fail "no connectors but queued"
grep -q 'no display connectors found' "$T/log" || fail "no-connector log"
ok "no connectors: skipped"

# 4b. DMI chassis type (after connectors(), which recreates $T/sys).
chassis() { mkdir -p "$T/sys/class/dmi/id"; echo "$1" > "$T/sys/class/dmi/id/chassis_type"; }
cp "$T/devices.desktop" "$T/devices"
connectors card1-eDP-1 card1-DP-1; chassis 13
run; queued || fail "all-in-one with an eDP panel not queued ($(cat "$T/log"))"
grep -q 'queued: desktop chassis (type 13), no lid switch' "$T/log" || fail "all-in-one log: $(cat "$T/log")"
cp "$T/devices.lid" "$T/devices"; run; ! queued || fail "all-in-one with a lid switch queued"
cp "$T/devices.desktop" "$T/devices"
connectors card1-eDP-1 card1-DP-1; chassis 10
run; ! queued || fail "notebook (chassis 10) with eDP queued"
connectors card1-HDMI-A-1 card1-HDMI-A-2 card1-HDMI-A-3; chassis 13   # issue 153: OptiPlex 7450 AIO, panel on HDMI-A-2
run; queued || fail "OptiPlex 7450 AIO layout not queued"
ok "chassis: all-in-one with eDP gets it, not with a lid switch, not a notebook; issue 153 layout gets it"

# 5. VIRTUAL_LID=0 / 1 / junk.
connectors card1-DP-1 card1-HDMI-A-1
VIRTUAL_LID=0; run; ! queued || fail "VIRTUAL_LID=0 queued"
grep -q 'VIRTUAL_LID=0' "$T/log" || fail "VIRTUAL_LID=0 log"
connectors card1-eDP-1
VIRTUAL_LID=1; run; queued || fail "VIRTUAL_LID=1 on a laptop not queued"
grep -q 'queued: VIRTUAL_LID=1' "$T/log" || fail "VIRTUAL_LID=1 log"
VIRTUAL_LID=yes; run; ! queued || fail "VIRTUAL_LID=yes queued"
grep -q "VIRTUAL_LID='yes' ignored" "$T/log" || fail "junk value log"
unset VIRTUAL_LID
ok "VIRTUAL_LID=0/1/junk"

# 6. Google's image without the uinput command: nothing, logged.
connectors card1-DP-1 card1-HDMI-A-1
rm "$T/new/system/bin/uinput"
run; ! queued || fail "queued without /system/bin/uinput"
grep -q 'uinput missing' "$T/log" || fail "missing uinput log"
: > "$T/new/system/bin/uinput"
ok "no uinput command: skipped"

# 7. Unwritable description path: nothing.
GBOS_VIRTUAL_LID_JSON=$T/no/such/dir/lid.json
run 2>/dev/null; ! queued || fail "queued although the description could not be written"
GBOS_VIRTUAL_LID_JSON=$T/lid.json
ok "unwritable description: skipped"

# 8. hook.sh wiring.
H=$ROOT/usb/hook.sh
grep -q '^  gbos_virtual_lid_config$' "$H" || fail "not called"
grep -q '^\$GBOS_VIRTUAL_LID_SERVICE$' "$H" || fail "service not in gbos.rc"
awk '/^on boot$/ { b=1; next } /^on / { b=0 } b && /^\$GBOS_VIRTUAL_LID_START$/ { f=1 } END { exit !f }' "$H" || fail "start not under 'on boot'"
grep -q '^#VIRTUAL_LID=0$' "$ROOT/usb/gbos.cfg" || fail "gbos.cfg entry"
ok "wired into gbos.rc under 'on boot'; gbos.cfg documents VIRTUAL_LID"

echo "test_virtual_lid: all passed"
