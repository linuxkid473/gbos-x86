#!/usr/bin/env python3
"""Test a source-built libcrypto.so (tools/boringssl-android/build.sh) inside Google's real userspace under QEMU, on a Haswell CPU model
(no SHA-NI, VAES, VPCLMULQDQ-256, GFNI, AVX-VNNI: the instructions Google's own copy needs emulated). Google's whole userspace
(bionic, toybox) needs our kernel's instruction emulator on such a CPU, so it stays on; with --accel tcg the emulator's profile
(which library needed emulation) must not name libcrypto.

  qemu_test.py [--build build/boringssl] [--kernel usb/out/BOOTX64.EFI] [--parts lapis/parts] [--busybox kernel/out/busybox] [--cpu Haswell-noTSX]

Boots our kernel with a tiny initramfs that mounts Google's system/vendor/product/system_ext erofs images read-only (like
tools/swiftshader-android/qemu/run.py), bind-mounts libcrypto.so over /system/lib64/libcrypto.so and /vendor/lib64/libcrypto.so
exactly like early_patch.sh does, then under Google's bootstrap linker64 in a chroot runs
  1. Google's /system/bin/boringssl_self_test64 (init reboots the machine unless it exits 0: FIPS mode + module integrity hash),
  2. BoringSSL's own crypto_test (every algorithm against its known-answer vectors).
Prints BORINGSSL_QEMU_PASS and exits 0 when both pass. QEMU runs in docker (image gbos-qemu, built here); /dev/kvm is used when present.
"""
import argparse, os, pathlib, subprocess, sys, tempfile
here = pathlib.Path(__file__).resolve().parent
root = here.parents[1]
sys.path.insert(0, str(root / 'lapis/qemu'))  # cpio_tree.py
from cpio_tree import pack

ap = argparse.ArgumentParser()
ap.add_argument('--build', default=str(root / 'build/boringssl'))
ap.add_argument('--kernel', default=os.environ.get('KERNEL', str(root / 'usb/out/BOOTX64.EFI')))
ap.add_argument('--parts', default=os.environ.get('PARTS', str(root / 'lapis/parts')))
ap.add_argument('--busybox', default=os.environ.get('BUSYBOX', str(root / 'kernel/out/busybox')))
ap.add_argument('--cpu', default='Haswell-noTSX'); ap.add_argument('--mem', default='3072'); ap.add_argument('--timeout', type=int, default=1800)
ap.add_argument('--gtest-filter', default='*')
ap.add_argument('--accel', choices=['auto', 'kvm', 'tcg'], default='auto',
                help='tcg = the QEMU CPU itself, which refuses instructions the CPU model lacks (with --noisaemu: SIGILL, the real proof)')
ap.add_argument('--noisaemu', action='store_true', help="boot with noisaemu: our kernel's instruction emulator off")
ap.add_argument('--google', action='store_true', help="control run: keep Google's own libcrypto (no bind); expect a SIGILL with --tcg --noisaemu")
ap.add_argument('--httpengine', action='store_true',
                help='test the BORINGSSL_FLAVOR=httpengine build: crypto_test runs against its libcrypto-test.so (same flags, full exports; '
                     'the shipped libcrypto_httpengine.so exports only 323 symbols), and there is no FIPS self-test to pass')
ap.add_argument('--native', action='store_true', help="use this computer's qemu-system-x86_64 instead of the gbos-qemu docker image")
a = ap.parse_args()
b = pathlib.Path(a.build)
out = pathlib.Path(os.environ.get('OUT', tempfile.mkdtemp(prefix='ssltest.')))
out.mkdir(parents=True, exist_ok=True)

init = r'''#!/bin/busybox sh
export PATH=/bin:/sbin
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t tmpfs -o mode=0755 tmpfs /dev
mknod -m 666 /dev/null c 1 3; mknod -m 666 /dev/zero c 1 5; mknod -m 666 /dev/random c 1 8; mknod -m 666 /dev/urandom c 1 9
mknod -m 600 /dev/console c 5 1; mknod -m 666 /dev/tty c 5 0; mknod -m 600 /dev/kmsg c 1 11
ifconfig lo 127.0.0.1 up 2>/dev/null || ip link set lo up
exec >/dev/console 2>&1
for d in /sys/block/*; do n=${d##*/}; [ -f $d/dev ] && mknod /dev/$n b $(cat $d/dev | tr ':' ' '); done
find_disk() { for d in /sys/block/nvme*; do [ "$(cat $d/device/serial 2>/dev/null | tr -d ' ')" = "$1" ] && echo /dev/${d##*/} && return; done; }
mkdir -p /new
mount -t erofs -o ro $(find_disk system) /new || { echo "BORINGSSL_QEMU_FAIL mount system"; poweroff -f; }
for p in vendor product system_ext; do mount -t erofs -o ro $(find_disk $p) /new/$p || echo "mount $p failed"; done
mount --bind /dev /new/dev; mount --bind /proc /new/proc; mount --bind /sys /new/sys
mount -t tmpfs -o mode=0755 tmpfs /new/mnt; mkdir -p /new/mnt/t; mount --bind /t /new/mnt/t
mount -t tmpfs tmpfs /new/data; mkdir -p /new/dev/boringssl/selftest /new/data/local/tmp
echo "cpu: $(grep -m1 'model name' /proc/cpuinfo)"
for f in sha_ni vaes vpclmulqdq gfni avx_vnni avx2 aes; do grep -qw $f /proc/cpuinfo && echo "cpu flag: $f yes" || echo "cpu flag: $f no"; done
# exactly what early_patch.sh does:
if [ BIND = 1 ]; then
  mount --bind /t/libcrypto.so /new/system/lib64/libcrypto.so && echo "bound over /system/lib64/libcrypto.so"
  mount --bind /t/libcrypto.so /new/vendor/lib64/libcrypto.so && echo "bound over /vendor/lib64/libcrypto.so"
else
  echo "control run: Google's own libcrypto"
fi
echo "SSLTEST_START"
LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 chroot /new /system/bin/bootstrap/linker64 /system/bin/toybox true
echo "TOYBOX_EXIT=$?"
LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 chroot /new /system/bin/bootstrap/linker64 /system/bin/boringssl_self_test64
echo "SELFTEST_EXIT=$?"
BORINGSSL_TEST_DATA_ROOT=/mnt/t/src LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 chroot /new /system/bin/bootstrap/linker64 /mnt/t/crypto_test --gtest_filter='FILTER' 2>&1 | tail -n 40
echo "CRYPTO_TEST_EXIT=$?"
# a few more self tests: each FIPS integrity check hashes the whole module (with Google's copy ~3.7M emulated SHA-NI
# instructions), so the kernel's emulation profile (printed every 2^20 emulated instructions) shows who needed emulation
for i in 1 2 3 4; do LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 chroot /new /system/bin/bootstrap/linker64 /system/bin/boringssl_self_test64; done
echo "ISA_EMU_PROFILE_START"
dmesg | grep -E "isa_emu" | tail -n 25
echo "ISA_EMU_PROFILE_END"
poweroff -f
'''.replace('FILTER', a.gtest_filter).replace('BIND', '0' if a.google else '1')
# crypto_test's exit status is lost in the pipe; read gtest's own summary instead
files = [('dev', 0o40755, b'', 0, 0), ('dev/console', 0o20600, b'', 5, 1), ('proc', 0o40755, b'', 0, 0), ('sys', 0o40755, b'', 0, 0),
         ('bin', 0o40755, b'', 0, 0), ('new', 0o40755, b'', 0, 0), ('t', 0o40755, b'', 0, 0),
         ('bin/busybox', 0o100755, pathlib.Path(a.busybox).read_bytes(), 0, 0), ('init', 0o100755, init.encode(), 0, 0),
         ('t/libcrypto.so', 0o100644, (b / ('libcrypto-test.so' if a.httpengine else 'libcrypto.so')).read_bytes(), 0, 0),
         ('t/crypto_test', 0o100755, (b / 'crypto_test').read_bytes(), 0, 0)]
import tarfile
with tempfile.TemporaryDirectory() as t:
    if (b / 'testdata.tar').exists():
        with tarfile.open(b / 'testdata.tar') as tf:
            tf.extractall(os.path.join(t, 't', 'src'), filter='data')
    (out / 'rd.cpio').write_bytes(pack(t, extra=files))
if not a.native:
    subprocess.run(['docker', 'build', '-q', '-t', 'gbos-qemu', '-'], input=b'FROM debian:trixie-slim\nRUN apt-get update -qq && '
                   b'apt-get install -y -qq --no-install-recommends qemu-system-x86 >/dev/null && rm -rf /var/lib/apt/lists/*\n',
                   check=True, stdout=subprocess.DEVNULL)
parts = pathlib.Path(a.parts).resolve()
kvm = a.accel == 'kvm' or (a.accel == 'auto' and os.path.exists('/dev/kvm') and not a.native)
if a.native:
    pp, oo, kk = str(parts), str(out), str(pathlib.Path(a.kernel).resolve())
    cmd = ['qemu-system-x86_64', '-machine', 'q35' + (',accel=kvm' if kvm else ''), '-cpu', a.cpu, '-m', a.mem, '-smp', '4',
           '-nographic', '-no-reboot', '-nic', 'none', '-kernel', kk, '-initrd', f'{oo}/rd.cpio',
           '-append', 'console=ttyS0 8250.nr_uarts=1 loglevel=4 panic=-1 rdinit=/init' + (' noisaemu' if a.noisaemu else '')]
else:
    pp, oo = '/parts', '/o'
    cmd = ['docker', 'run', '--rm'] + (['--device', '/dev/kvm'] if kvm else []) + [
           '-v', f'{parts}:/parts:ro', '-v', f'{out}:/o', '-v', f'{pathlib.Path(a.kernel).resolve()}:/kernel:ro', 'gbos-qemu',
           'qemu-system-x86_64', '-machine', 'q35' + (',accel=kvm' if kvm else ''), '-cpu', a.cpu, '-m', a.mem, '-smp', '4',
           '-nographic', '-no-reboot', '-nic', 'none', '-kernel', '/kernel', '-initrd', '/o/rd.cpio',
           '-append', 'console=ttyS0 8250.nr_uarts=1 loglevel=4 panic=-1 rdinit=/init' + (' noisaemu' if a.noisaemu else '')]
print('qemu: %s, cpu %s%s%s' % ('kvm' if kvm else 'tcg', a.cpu, ', noisaemu' if a.noisaemu else '', ", Google's libcrypto" if a.google else ''))
for i, (serial, img) in enumerate([('system', 'system_a'), ('vendor', 'vendor_a'), ('product', 'product_a'), ('system_ext', 'system_ext_a')]):
    cmd += ['-drive', f'if=none,id=d{i},file={pp}/{img}.img,format=raw,readonly=on', '-device', f'nvme,drive=d{i},serial={serial}']
log = out / 'qemu.log'
try:
    subprocess.run(cmd, stdout=open(log, 'wb'), stderr=subprocess.STDOUT, timeout=a.timeout)
except subprocess.TimeoutExpired:
    print('timeout')
txt = log.read_bytes().decode(errors='replace')
i = txt.find('cpu: ')
print(txt[i if i >= 0 else -4000:][-5000:])
print('log:', log)
prof = txt[txt.find('ISA_EMU_PROFILE_START'):txt.find('ISA_EMU_PROFILE_END')]
emu_crypto = [l for l in prof.splitlines() if 'isa_emu_prof' in l and 'libcrypto' in l]
if kvm:
    print('(kvm: the host CPU runs every instruction itself, so the emulation profile says nothing; use --accel tcg for that)')
elif emu_crypto:
    print('libcrypto needed the kernel emulator:\n  ' + '\n  '.join(emu_crypto))
else:
    print('emulation profile: no libcrypto entry%s' % ('' if 'isa_emu_prof' in prof else ' (fewer than 2^20 emulated instructions in total)'))
ok = (('SELFTEST_EXIT=0' in txt or a.httpengine) and '[  PASSED  ]' in txt and '[  FAILED  ]' not in txt
      and (kvm or a.google or not emu_crypto))
print('BORINGSSL_QEMU_PASS' if ok else 'BORINGSSL_QEMU_FAIL')
sys.exit(0 if ok else 1)
