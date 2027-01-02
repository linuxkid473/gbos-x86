#!/bin/sh
# The parts of the Apple T2 kernel work that can be checked without building a kernel:
#   - kernel/configure_whl.py turns PCIe Broadcom Wi-Fi on and the USB one off, also when the base configuration says otherwise
#   - kernel/t2linux/patch_t2audio_pcm.py patches the sound driver of patch 1001, leaves a patched one alone, and refuses one that an
#     older version of it patched (it would keep the old code without a word)
#   - going to sleep and waking stop every sound stream of the T2, also one without a PCM device, whose timer was never set up
# Usage: tools/test_t2_kernel.sh   (needs python3 and git; the last check also a C compiler)
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

printf 'CONFIG_BRCMFMAC=m\nCONFIG_BRCMFMAC_USB=y\n# CONFIG_BRCMFMAC_PCIE is not set\n' > "$W/base"
python3 "$ROOT/kernel/configure_whl.py" "$W/base" "$W/config" --generic > "$W/log" 2>&1 || bad "configure_whl.py: $(tail -n 1 "$W/log")"
if grep -qx 'CONFIG_BRCMFMAC_PCIE=y' "$W/config"; then ok "PCIe Broadcom Wi-Fi is on"; else bad "PCIe Broadcom Wi-Fi: $(grep BRCMFMAC_PCIE "$W/config")"; fi
if grep -q '^CONFIG_BRCMFMAC_USB=' "$W/config"; then bad "USB Broadcom Wi-Fi: $(grep BRCMFMAC_USB "$W/config")"; else ok "USB Broadcom Wi-Fi is off"; fi

D=drivers/staging/t2bce/t2bce_audio
mkdir "$W/src" && cd "$W/src" || exit 1
git init -q . && git apply --include="$D/*" "$ROOT/kernel/t2linux/patches/1001-Add-t2bce-driver-stack.patch" || { echo "FAIL: patch 1001 does not apply to an empty tree"; exit 1; }
patch_it() { python3 "$ROOT/kernel/t2linux/patch_t2audio_pcm.py" "$W/src" > "$W/log" 2>&1; }
if patch_it && grep -q t2audio_sw_pump_locked $D/pcm.c; then ok "the sound driver gets patched"; else bad "the sound driver: $(tail -n 1 "$W/log")"; fi
cp $D/pcm.c "$W/pcm.c"
if patch_it && cmp -s $D/pcm.c "$W/pcm.c"; then ok "a second run changes nothing"; else bad "second run: $(tail -n 1 "$W/log")"; fi
sed '/Every wake comes here/{N;d;}' "$W/pcm.c" > $D/pcm.c
if cmp -s $D/pcm.c "$W/pcm.c"; then bad "the check for the timer is not in pcm.c"
elif patch_it; then bad "a driver from an older version is taken for patched: $(grep pcm.c "$W/log")"
else case "$(cat "$W/log")" in *"older version"*) ok "a driver from an older version is refused" ;; *) bad "a driver from an older version: $(tail -n 1 "$W/log")" ;; esac; fi

CC=$(command -v cc || command -v gcc || command -v clang)
if [ -z "$CC" ]; then echo "skip streams without a PCM device: no C compiler"
else
  sed -n '/^void t2audio_pcm_quiesce_stream(/,/^}/p' "$W/pcm.c" > "$W/fn.c"
  cat > "$W/t.c" <<'C'
#include <string.h>
#define smp_store_release(p, v) (*(p) = (v))
struct base { unsigned seq; };
struct hrtimer { struct base *base; int active; };
struct t2audio_stream { int started; void *substream; struct hrtimer sw_timer; };
static int cancelled;
static volatile unsigned seq;
/* like the kernel's, it reads the timer's base first: a timer that was never set up has none */
static int hrtimer_try_to_cancel(struct hrtimer *t) { seq = t->base->seq; cancelled += t->active; t->active = 0; return 0; }
#include "fn.c"
int main(void)
{
    struct base b = { 0 };
    struct t2audio_stream with = { 1, &b, { &b, 1 } }, without;
    memset(&without, 0, sizeof(without));
    t2audio_pcm_quiesce_stream(&with);
    t2audio_pcm_quiesce_stream(&without);
    return with.started || cancelled != 1;
}
C
  if "$CC" -o "$W/t" "$W/t.c" 2> "$W/log" && "$W/t"; then ok "streams with and without a PCM device are stopped"; else bad "stopping the streams crashed or left the timer running $(head -n 1 "$W/log")"; fi
fi

[ $fail = 0 ] && echo T2_KERNEL_TEST_PASS
exit $fail
