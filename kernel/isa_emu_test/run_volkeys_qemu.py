#!/usr/bin/env python3
"""run_volkeys_qemu.py KERNEL [MODULE] -- boot KERNEL in QEMU with usb/kmod/gbos-volkeys.ko, press keys on the emulated
PS/2 keyboard through the QEMU monitor (HMP sendkey, QMP input-send-event) and check where they arrive (HANDOFF.md
2026-12-02):
  - volume up/down and mute only on "gbOS86 volume buttons", never on "AT Translated Set 2 keyboard", each press as an
    instant tap (press and release within 20 ms, never a repeat event): the laptop's EC holds every click ~488 ms and
    Android's own key repeat (400 ms) then added a second step;
  - a held key like the EC's (QMP: key down, 7 repeated make codes 50 ms apart = atkbd value 2, key up) gives one tap at
    the press and one per 3 repeats: 3 taps;
  - letter keys stay on the AT keyboard;
  - after rmmod the volume keys are back on the AT keyboard (clean unload).
Needs qemu-system-x86_64 (QEMU env var = command prefix, e.g. "docker exec CONTAINER"). Prints VOLKEYS_TEST_PASS."""
import os, pathlib, shlex, socket, subprocess, sys, tempfile, time
repo = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(repo / 'lapis/qemu'))
from cpio_tree import pack

kernel = pathlib.Path(sys.argv[1]).resolve()
module = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else repo / 'usb/kmod/gbos-volkeys.ko').resolve()
busybox = repo / 'kernel/out/busybox'

# Each phase: the guest starts readers on both event nodes, prints PHASE n READY, the host sends keys, the guest prints
# the EV_KEY events (code value) of each node after a pause. struct input_event on x86_64 = 24 bytes: 16 time, u16 type,
# u16 code, s32 value -> od -t u2: fields 9 (type), 10 (code), 11 (value low).
init = r'''#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t tmpfs dev /dev; mdev -s  # no DEVTMPFS here
node() { for e in /sys/class/input/event*; do [ "$(cat $e/device/name)" = "$1" ] && echo /dev/input/${e##*/}; done; }
dump() { od -A n -t u2 -w24 -v "$1" | awk '$9 == 1 { printf " %d:%d@%d.%03d", $10, $11, $1, ($5 + $6 * 65536) / 1000 }'; echo; }
phase() {
  mdev -s; K=$(node "AT Translated Set 2 keyboard"); V=$(node "gbOS86 volume buttons")
  echo "PHASE $1 nodes kbd=$K vol=${V:-none}"
  cat $K > /tmp/k.bin & KP=$!
  [ -n "$V" ] && { cat $V > /tmp/v.bin & VP=$!; }
  sleep 1; echo "PHASE $1 READY"
  sleep 9
  kill $KP $VP 2>/dev/null; sleep 0.2
  echo "PHASE $1 KBD$(dump /tmp/k.bin)"
  if [ -n "$V" ]; then echo "PHASE $1 VOL$(dump /tmp/v.bin)"; else echo "PHASE $1 VOL none"; fi
  rm -f /tmp/k.bin /tmp/v.bin
}
sleep 1
insmod /gbos-volkeys.ko && echo INSMOD_OK || echo INSMOD_FAIL
grep -A1 -B1 'gbOS86 volume buttons' /proc/bus/input/devices
dmesg | grep gbos-volkeys
phase 1
rmmod gbos_volkeys && echo RMMOD_OK || echo RMMOD_FAIL
phase 2
dmesg | grep -E 'BUG:|Oops|WARNING:|lockdep|Call Trace' && echo KERNEL_WARN || echo KERNEL_CLEAN
echo VOLKEYS_GUEST_DONE
poweroff -f
'''

def qmp_held(path, qcode, repeats):
    s = socket.socket(socket.AF_UNIX); s.connect(path); s.settimeout(5); f = s.makefile('rw')
    f.readline(); f.write('{"execute": "qmp_capabilities"}\n'); f.flush(); f.readline()
    def key(down):
        f.write('{"execute": "input-send-event", "arguments": {"events": [{"type": "key", "data": {"down": %s, '
                '"key": {"type": "qcode", "data": "%s"}}}]}}\n' % ('true' if down else 'false', qcode)); f.flush(); f.readline()
    key(True)
    for _ in range(repeats):
        time.sleep(0.05); key(True)
    time.sleep(0.05); key(False)
    s.close()

def monitor(path, cmds):
    s = socket.socket(socket.AF_UNIX); s.connect(path); s.settimeout(2)
    time.sleep(0.3)
    for c in cmds:
        s.sendall((c + '\n').encode()); time.sleep(0.6)
    s.close()

with tempfile.TemporaryDirectory(dir=os.environ.get('VOLKEYS_TMP')) as tmp:
    t = pathlib.Path(tmp); os.chmod(t, 0o777)
    (t / 'root/bin').mkdir(parents=True)
    (t / 'root/bin/busybox').write_bytes(busybox.read_bytes()); os.chmod(t / 'root/bin/busybox', 0o755)
    (t / 'root/gbos-volkeys.ko').write_bytes(module.read_bytes())
    extra = [('init', 0o100755, init.encode(), 0, 0)] + [(d, 0o40755, b'', 0, 0) for d in ('dev', 'proc', 'sys', 'tmp')]
    (t / 'rd.cpio').write_bytes(pack(str(t / 'root'), extra=extra))
    (t / 'kernel').write_bytes(kernel.read_bytes())
    serial, mon, qmp = t / 'serial.log', t / 'mon.sock', t / 'qmp.sock'
    cmd = shlex.split(os.environ.get('QEMU', '')) + [
        'qemu-system-x86_64', '-machine', 'pc', '-m', '1024', '-smp', '2', '-display', 'none', '-no-reboot',
        '-serial', f'file:{serial}', '-monitor', f'unix:{mon},server,nowait', '-qmp', f'unix:{qmp},server,nowait',
        '-kernel', str(t / 'kernel'), '-initrd', str(t / 'rd.cpio'),
        '-append', 'console=ttyS0 8250.nr_uarts=1 panic=-1 loglevel=4 rdinit=/init']
    q = subprocess.Popen(cmd)
    keys = ['sendkey volumeup', 'sendkey volumedown', 'sendkey audiomute', 'sendkey a']
    sent, deadline = set(), time.time() + 600
    while q.poll() is None and time.time() < deadline:
        log = serial.read_text(errors='replace') if serial.exists() else ''
        for n in ('1', '2'):
            if f'PHASE {n} READY' in log and n not in sent:
                monitor(str(mon), keys if n == '1' else keys[:2]); sent.add(n)
                time.sleep(0.5); qmp_held(str(qmp), 'volumeup', 7)
        if 'VOLKEYS_GUEST_DONE' in log:
            break
        time.sleep(0.5)
    try:
        q.wait(timeout=60)
    except subprocess.TimeoutExpired:
        q.kill()
    out = serial.read_text(errors='replace') if serial.exists() else ''

open('volkeys_last.log', 'w').write(out)
lines = {l.split(' ', 2)[2].split(' ', 1)[0] + l.split(' ', 2)[1]: l for l in out.splitlines() if l.startswith('PHASE ')}
def events(key):
    l = lines.get(key, '')
    out = []
    for e in l.split()[3:]:
        if ':' not in e: continue
        cv, ts = e.split('@'); sec, ms = ts.split('.')
        out.append(tuple(map(int, cv.split(':'))) + (int(sec) * 1000 + int(ms),))
    return out
fails = []
def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond: fails.append(what)
VUP, VDN, MUTE, A = 115, 114, 113, 30
k1t, v1t, k2t = events('KBD1'), events('VOL1'), events('KBD2')
k1, v1, k2 = [e[:2] for e in k1t], [e[:2] for e in v1t], [e[:2] for e in k2t]
check('INSMOD_OK' in out, 'module loads')
check('volume keys of "AT Translated Set 2 keyboard" move to' in out, 'attached to the AT keyboard')
for code, name in ((VUP, 'volume up'), (VDN, 'volume down'), (MUTE, 'mute')):
    check((code, 1) in v1 and (code, 0) in v1, f'{name}: press and release on gbOS86 volume buttons')
    check(all(c != code for c, _ in k1), f'{name}: not on the AT keyboard')
check((A, 1) in k1 and (A, 0) in k1, 'letter key stays on the AT keyboard')
check(all(c != A for c, _ in v1), 'letter key not on gbOS86 volume buttons')
check(all(v != 2 for _, v in v1), 'no repeat events on gbOS86 volume buttons')
taps = [(a, b) for a, b in zip(v1t, v1t[1:]) if a[1] == 1 and b[1] == 0 and a[0] == b[0]]
check(len(taps) * 2 == len(v1t) and all(b[2] - a[2] <= 20 for a, b in taps), 'every press is a tap (release within 20 ms)')
raw = sum(1 for c, v in k2 if c == VUP and v == 2)  # repeats the same held sequence produced on the AT keyboard (phase 2)
want = [VUP, VDN, MUTE] + [VUP] * (1 + raw // 3)
check(raw >= 3 and [p[0][0] for p in taps] == want, f'clicks 1 tap each, held key 1 + {raw}//3 taps (got {[p[0][0] for p in taps]})')
check('RMMOD_OK' in out and 'vol=none' in lines.get('nodes2', ''), 'rmmod removes the device')
check((VUP, 1) in k2 and (VDN, 1) in k2 and raw > 0, f'after rmmod volume keys (and {raw} repeats) are back on the AT keyboard')
check('KERNEL_CLEAN' in out, 'no kernel warning/oops')
if fails:
    print('\n'.join(out.splitlines()[-60:]))
    raise SystemExit(f'{len(fails)} failed')
print('VOLKEYS_TEST_PASS')
