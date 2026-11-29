#!/bin/sh
# Speakup: say_from_to() copies a console line into `static u16 buf[256]`, but its loop only stops at vc->vc_size_row, the row
# width in BYTES (2 per cell). On a console wider than 254 columns (about 2040 px with the 8x16 font, e.g. 384 columns on a
# 3072 px panel) it writes past the buffer; the two terminator writes after the loop add two more cells. With CONFIG_UBSAN_TRAP=y
# that is "UBSAN: array index out of bounds at say_from_to" + "Oops: invalid opcode" in the cursor timer, a fatal Oops
# (issue 41: ThinkBook 14 G6+, cursor_done -> say_from_to, 384x120 console). Reachable whenever a synthesizer is set (the stage0
# screen reader runs with speakup.synth=soft from the command line; usb/a11y/stop.sh and usb/hook.sh set synth=none before Android).
# Fix: also stop at ARRAY_SIZE(buf) - 2 so the SPACE and NUL after the loop stay inside buf; a wider line is read up to 254 cells.
# Unchanged in 6.18.21 and not fixed upstream as of 2026-11. Built in (CONFIG_SPEAKUP=y): kernel relink. Idempotent.
set -e
cd /build/src/drivers/accessibility/speakup
grep -q 'gbos: bound say_from_to' main.c && { echo already; exit 0; }
python3 - main.c <<'PYEOF'
import sys
p = sys.argv[1]; s = open(p).read()
old = """		buf[i++] = get_char(vc, (u_short *)from, &tmp);
		from += 2;
		if (i >= vc->vc_size_row)
			break;
"""
new = """		buf[i++] = get_char(vc, (u_short *)from, &tmp);
		from += 2;
		/* gbos: bound say_from_to by buf (kernel/isa_emu_patch/speakup_say_from_to.sh) */
		if (i >= vc->vc_size_row || i >= ARRAY_SIZE(buf) - 2)
			break;
"""
assert s.count(old) == 1, "anchor mismatch"
open(p, 'w').write(s.replace(old, new))
PYEOF
grep -n -B3 -A2 'gbos: bound say_from_to' main.c
