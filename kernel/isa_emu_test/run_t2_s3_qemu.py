#!/usr/bin/env python3
"""run_t2_s3_qemu.py KERNEL [T2_S3_MOD.ko] -- real S3 cycles in QEMU for the two sleep patches in kernel/t2linux/patches (docs/apple-t2.md):
  9101  the Thunderbolt controller of an Apple T2 Mac stays in D0 for S3. Otherwise its ACPI _PS0 methods wait on a dead mailbox
        for about 7 s on every wake.
  9102  button.user_wake_only=1: KEY_WAKEUP after S3 only when a person may have woken the machine, not for an RTC alarm (Android wakes
        itself many times an hour), not after an aborted suspend and not with the lid closed.
Two virtual machines run side by side. Both have a PCIe switch laid out like the laptop's Thunderbolt controller (t2_s3_mod) and an ACPI table
whose _PS0 methods take as long as Apple's time-outs. "mac" has Apple's DMI strings and must wake fast; "pc" has not, and must behave as
without the patches. QEMU has no T2, no Titan Ridge and no Apple firmware: this tests the patches' logic, not the laptop.

KERNEL = bzImage. T2_S3_MOD.ko = t2_s3_mod/build.sh's output for the same kernel tree (default: next to the source).
Needs qemu-system-x86_64 and kernel/out/busybox. Takes about a minute. Logs: t2_s3_last_{mac,pc}.log in the current folder. Prints T2_S3_TEST_PASS."""
import json, os, pathlib, re, socket, subprocess, sys, tempfile, threading, time
here = pathlib.Path(__file__).resolve().parent
repo = here.parents[1]
sys.path[:0] = [str(here), str(repo / 'lapis/qemu')]
import aml  # noqa: E402
from cpio_tree import pack  # noqa: E402

UP_MS, NHI_MS = 3500, 1750          # two and one CRMW calls: 5 tries of 250 ms polling + 100 ms sleep each
KEY_POWER, KEY_WAKEUP = 116, 143

# (wake by, button.user_wake_only, lid open, KEY_WAKEUP expected). "test" = suspend aborted before S3 (pm_test=devices).
MAC = [('rtc', 0, 1, True), ('rtc', 1, 1, False), ('button', 1, 1, True), ('button', 1, 0, False), ('rtc', 1, 0, False), ('test', 1, 1, False)]
PC = [('rtc', 0, 1, True), ('button', 0, 0, True)]


def ssdt():
    def power(tag, ms=0):
        return (aml.method('_PS0', 0, aml.debug(tag + ' _PS0'), *([aml.sleep(ms)] if ms else [])),
                aml.method('_PS3', 0, aml.debug(tag + ' _PS3')))
    sw = '\\_SB.PCI0.SE0.S00'       # QEMU's node for the switch in slot 1c.0
    return aml.table(
        aml.scope(sw, *power('UPSB', UP_MS), aml.method('CRMW', 5, aml.ret(aml.integer(0)))),
        aml.scope(sw + '.S00', *power('DSB0')), aml.scope(sw + '.S00.S00', *power('NHI0', NHI_MS)),
        aml.scope(sw + '.S10', *power('DSB2')), aml.scope(sw + '.S10.S00', *power('XHC2')),
        aml.scope('\\_SB', aml.device('LID0', aml.define('_HID', aml.eisaid('PNP0C0D')), aml.define('LIDV', aml.integer(1)),
                                      aml.method('_LID', 0, aml.ret(aml.name('LIDV'))),
                                      aml.method('SLID', 1, aml.store(aml.ARG0, 'LIDV')))))


INIT = r'''#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t tmpfs dev /dev; mdev -s   # no DEVTMPFS here
insmod /t2_s3_mod.ko && echo INSMOD_OK
dmesg | grep t2_s3_mod: | sed 's/^/MOD /'
echo 1 > /sys/power/pm_debug_messages; echo 1 > /sys/module/acpi/parameters/aml_debug_output
echo 1 > /sys/module/suspend/parameters/pm_test_delay
P=/sys/module/button/parameters/user_wake_only
echo "PARAM $(cat $P 2>/dev/null || echo none)"
RTC=/sys/class/rtc/rtc0/wakealarm
cycle() { # number, wake by, user_wake_only, lid
  [ -e $P ] && echo $3 > $P
  echo $4 > /sys/module/t2_s3_mod/parameters/lid
  pids=; for e in /sys/class/input/event*; do
    [ "$(cat $e/device/name)" = "Power Button" ] && { cat /dev/input/${e##*/} > /tmp/${e##*/} & pids="$pids $!"; }
  done
  sleep 0.3; echo "T2S3 cycle $1" > /dev/kmsg
  echo 0 > $RTC; [ $2 = rtc ] && echo +3 > $RTC
  [ $2 = test ] && echo devices > /sys/power/pm_test || echo none > /sys/power/pm_test
  echo "CYCLE $1 SLEEP $2"
  echo mem > /sys/power/state; rc=$?
  sleep 0.5; kill $pids 2>/dev/null; sleep 0.1
  echo "CYCLE $1 RC $rc"
  echo "CYCLE $1 KEYS $(cat /tmp/event* | od -A n -t u2 -w24 -v | awk '$9 == 1 { printf "%d:%d ", $10, $11 }')"
  dmesg | sed "1,/T2S3 cycle $1\$/d" | sed "s/^/CYCLE $1 LOG /" | grep -E "ACPI Debug|PM: |quirk|low-level|Low-level|wake"
  echo "CYCLE $1 NHI_KEPT $(cat /sys/module/t2_s3_mod/parameters/nhi_kept)"
  rm -f /tmp/event*
}
@CYCLES@
dmesg | grep -E 'BUG:|Oops|WARNING:|Call Trace|possible circular' && echo KERNEL_WARN || echo KERNEL_CLEAN
echo T2S3_GUEST_DONE
sleep 60
'''


class Qmp:
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX); self.s.connect(str(path)); self.s.settimeout(20); self.f = self.s.makefile('rw')
        self.f.readline(); self.events = []; self('qmp_capabilities')

    def __call__(self, cmd):
        self.f.write(json.dumps({'execute': cmd}) + '\n'); self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if 'event' in r:
                self.events.append(r['event'])
            if 'return' in r or 'error' in r:
                return r.get('return')


def run(name, kernel, module, cycles, smbios, out):
    with tempfile.TemporaryDirectory() as tmp:
        t = pathlib.Path(tmp); (t / 'root/bin').mkdir(parents=True)
        (t / 'root/bin/busybox').write_bytes((repo / 'kernel/out/busybox').read_bytes()); os.chmod(t / 'root/bin/busybox', 0o755)
        (t / 'root/t2_s3_mod.ko').write_bytes(module.read_bytes()); (t / 'ssdt.aml').write_bytes(ssdt())
        init = INIT.replace('@CYCLES@', '\n'.join('cycle %d %s %d %d' % ((i + 1,) + c[:3]) for i, c in enumerate(cycles)))
        extra = [('init', 0o100755, init.encode(), 0, 0)] + [(d, 0o40755, b'', 0, 0) for d in ('dev', 'proc', 'sys', 'tmp')]
        (t / 'rd.cpio').write_bytes(pack(str(t / 'root'), extra=extra))
        port = 'hotplug=off'        # a hotplug port would notice the changed PCI IDs as a replaced device
        q = subprocess.Popen([
            'qemu-system-x86_64', '-machine', 'q35', '-cpu', 'Skylake-Client', '-m', '1024', '-smp', '2', '-display', 'none', '-no-reboot',
            '-nic', 'none', '-global', 'ICH9-LPC.disable_s3=0', '-acpitable', f'file={t}/ssdt.aml',
            '-smbios', 'type=0,vendor=test,version=1,date=09/15/2025', '-smbios', smbios,
            '-device', f'pcie-root-port,id=rp,bus=pcie.0,addr=0x1c,chassis=1,slot=1,{port}', '-device', 'x3130-upstream,id=up,bus=rp',
            '-device', f'xio3130-downstream,id=ds0,bus=up,addr=0,chassis=2,slot=2,{port}',
            '-device', f'xio3130-downstream,id=ds2,bus=up,addr=2,chassis=3,slot=3,{port}',
            '-device', 'nvme,serial=nhi,bus=ds0', '-device', 'qemu-xhci,bus=ds2',
            '-serial', f'file:{t}/serial.log', '-qmp', f'unix:{t}/qmp,server,nowait', '-kernel', str(kernel), '-initrd', f'{t}/rd.cpio',
            '-append', 'console=ttyS0 8250.nr_uarts=1 panic=-1 loglevel=4 rdinit=/init'], stderr=subprocess.DEVNULL)
        try:
            log, qmp, woken, start = '', None, set(), time.time()
            while not (t / 'qmp').exists() and q.poll() is None:
                time.sleep(0.1)
            qmp = Qmp(t / 'qmp')
            while q.poll() is None and time.time() < start + (110 if 'INSMOD_OK' in log else 50) and 'T2S3_GUEST_DONE' not in log:
                time.sleep(0.3)
                log = (t / 'serial.log').read_text(errors='replace').replace('\r', '') if (t / 'serial.log').exists() else ''
                suspended = qmp('query-status')['status'] == 'suspended'
                for n in re.findall(r'^CYCLE (\d+) SLEEP button', log, re.M):
                    if n not in woken and suspended:
                        time.sleep(0.5); qmp('system_wakeup'); woken.add(n)
        finally:
            q.kill(); q.wait()
    log += f"\nQEMU slept {qmp.events.count('SUSPEND')} woke {qmp.events.count('WAKEUP')}\n"
    open(f't2_s3_last_{name}.log', 'w').write(log); out[name] = log


def main():
    kernel = pathlib.Path(sys.argv[1]).resolve()
    module = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else here / 't2_s3_mod/t2_s3_mod.ko').resolve()
    out, vms = {}, {'mac': (MAC, 'type=1,manufacturer=Apple Inc.,product=MacBookAir8,,1'), 'pc': (PC, 'type=1,manufacturer=QEMU,product=PC')}
    threads = [threading.Thread(target=run, args=(n, kernel, module, c, s, out)) for n, (c, s) in vms.items()]
    for x in threads: x.start()
    for x in threads: x.join()
    fails = []

    def check(cond, what):
        print(('ok   ' if cond else 'FAIL ') + what)
        if not cond: fails.append(what)
    for vm, (cycles, _) in vms.items():
        log = out.get(vm, '')
        check('INSMOD_OK' in log and 'T2S3_GUEST_DONE' in log, f'{vm}: all cycles ran')
        n = sum(c[0] != 'test' for c in cycles); real = re.search(r'^QEMU (slept .*)', log, re.M)
        check(real and real.group(1) == f'slept {n} woke {n}', f'{vm}: QEMU was in S3 {n} times ({real.group(1) if real else "no record"})')
        for n, (by, user, lid, want) in enumerate(cycles, 1):
            who = f'{vm} {n} ({by}, user_wake_only={user}, lid {"open" if lid else "closed"})'
            c = '\n'.join(re.findall(rf'^CYCLE {n} (?!SLEEP)(.*)', log, re.M))
            keys = re.search(r'^KEYS (.*)', c, re.M); keys = keys.group(1).split() if keys else None
            slept = 'Low-level resume complete' in c
            check(keys is not None and slept == (by != 'test') and 'RC 0' in c, f'{who}: {"woke from S3" if by != "test" else "aborted before S3"}')
            got = keys is not None and {f'{KEY_WAKEUP}:1', f'{KEY_WAKEUP}:0'} <= set(keys)
            check(got == want and keys is not None, f'{who}: KEY_WAKEUP {"sent" if want else "not sent"} (got {" ".join(keys or []) or "nothing"})')
            check(keys is not None and f'{KEY_POWER}:1' not in keys, f'{who}: no KEY_POWER')
            check('NHI_KEPT 0' in c, f'{who}: afterwards the Thunderbolt controller may power down again')
            if not slept:
                continue
            noirq = re.search(r'noirq resume of devices complete after (\d+)', c); noirq = int(noirq.group(1)) if noirq else -1
            ps = set(re.findall(r'(\w+ _PS[03])', c)); tbt = {f'{d} _PS{s}' for d in ('UPSB', 'DSB0', 'NHI0') for s in (0, 3)}
            usb = {'DSB2 _PS0', 'DSB2 _PS3', 'XHC2 _PS0', 'XHC2 _PS3'}
            if vm == 'mac':
                check(0 <= noirq < 1500, f'{who}: no Thunderbolt stall, noirq resume took {noirq} ms')
                check(not ps & tbt, f'{who}: Thunderbolt controller left in D0 ({", ".join(sorted(ps & tbt)) or "no _PS0/_PS3"})')
                src = re.search(r'S3 wake source: (.*)', c); src = src.group(1) if src else 'not logged'
                check({'rtc': ' rtc alarm;', 'button': ' power button;'}[by] in ' ' + src, f'{who}: wake source logged ({src})')
            else:
                check(noirq >= UP_MS, f'{who}: not a Mac, power methods still run, noirq resume took {noirq} ms')
                check(tbt <= ps, f'{who}: Thunderbolt-like controller power-managed as before')
            check(usb <= ps, f'{who}: the other downstream port is power-managed as before')
        check('KERNEL_CLEAN' in log, f'{vm}: no kernel warning')
    check('PARAM N' in out.get('mac', ''), 'button.user_wake_only exists and is off by default')
    if fails:
        raise SystemExit(f'{len(fails)} failed (logs: t2_s3_last_mac.log, t2_s3_last_pc.log)')
    print('T2_S3_TEST_PASS')


if __name__ == '__main__':
    main()
