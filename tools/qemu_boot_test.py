#!/usr/bin/env python3
"""qemu_boot_test.py: boot the whole gbOS86 system (shipped kernel, stage0, hook.sh, Google's Android) in QEMU, to catch a broken
boot before a stick test on the laptop.

    tools/qemu_boot_test.py [--usb DIR] [--image IMG] [--timeout S] [--mem MB] [--keep]

What it does:
  1. kernel/qemu-gpu/build.sh: virtio-gpu.ko for the shipped kernel (the laptop kernel has no virtual GPU driver; Google's gralloc
     has a virtio-gpu backend). Only the test's copy of the stick tree gets it (modules/.../extra, depmod); usb/ is unchanged.
  2. tools/make_gbos86_image.sh --type looper (persistent image: GBOSSYS + /metadata + /data, MODE=boot, DEBUG_LOGS=1), or --image.
  3. QEMU (gbos-qemu docker image, KVM needed): q35, -cpu host, virtio-gpu, the image as an NVMe disk, usb keyboard/tablet, no network,
     the kernel from usb/out/BOOTX64.EFI.
  4. Reads the guest's own logs on GBOSSYS while it runs (mtools, read-only) until init processes sys.boot_completed=1.
Checks: boot completed in time; the running kernel is usb/out's; hook's PATCH-STATUS has 0 not applied; software rendering chose
SwiftShader on virtio-gpu; system_server started once; no "FATAL EXCEPTION IN SYSTEM PROCESS"; the screen is not black (screendump).
Prints QEMU_BOOT_TEST_PASS. Work folder: build/qemu-boot (logs/, screen.png). Needs docker with gbos-kbuild + gbos-ksrc (step 1),
alpine (steps 2, 4), gbos-qemu, /dev/kvm, ~10 GB free and ~5 GB of RAM for the guest (default 4608 MB; WSL with 8 GB has 7).
"""
import argparse, os, re, shutil, struct, subprocess, sys, time, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
W = os.path.join(ROOT, 'build', 'qemu-boot')
NAME = 'gbos-qemu-boot'
FAIL = []


def check(name, ok, detail=''):
    print('%s %s%s' % ('ok  ' if ok else 'FAIL', name, (' (%s)' % detail) if detail and not ok else ''), flush=True)
    if not ok:
        FAIL.append(name)


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


def gpt(img):
    with open(img, 'rb') as f:
        f.seek(512)
        h = f.read(92)
        lba, n, sz = struct.unpack('<QII', h[72:88])
        f.seek(lba * 512)
        t = f.read(n * sz)
    out = {}
    for i in range(n):
        e = t[i * sz:(i + 1) * sz]
        if e[:16] != b'\0' * 16:
            out[e[56:128].decode('utf-16le').rstrip('\0')] = struct.unpack('<Q', e[32:40])[0] * 512
    return out


def guest_file(img, off, path):
    """A file from the guest's GBOSSYS (FAT) while it runs: read-only, may lag behind the guest's cache."""
    r = subprocess.run(['docker', 'run', '--rm', '-v', '%s:/q/i.img:ro' % img, 'alpine:latest', 'sh', '-c',
                        'apk add -q mtools >/dev/null 2>&1; echo \'drive x: file="/q/i.img" offset=%d\' > /tmp/m; '
                        'MTOOLSRC=/tmp/m mtype "x:%s"' % (off, path)], capture_output=True)
    return r.stdout.replace(b'\0', b'').decode('utf-8', 'replace')


def screendump(png):
    """QEMU monitor screendump (PPM) -> PNG; returns the share of non-black pixels."""
    ppm = os.path.join(W, 'screen.ppm')
    mon = ('use IO::Socket::UNIX; my $s = IO::Socket::UNIX->new(Peer => "/q/mon.sock") or die; sleep 1; '
           'print $s "screendump /q/screen.ppm\\n"; sleep 2;')
    subprocess.run(['docker', 'exec', NAME, 'perl', '-e', mon], capture_output=True)
    if not os.path.exists(ppm):
        return 0.0
    d = open(ppm, 'rb').read()
    parts = d.split(b'\n', 3)
    w, h = map(int, parts[1].split())
    px = parts[3][:w * h * 3]
    raw = b''.join(b'\0' + px[y * w * 3:(y + 1) * w * 3] for y in range(h))

    def chunk(t, b):
        return struct.pack('>I', len(b)) + t + b + struct.pack('>I', zlib.crc32(t + b) & 0xffffffff)
    open(png, 'wb').write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
                          + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b''))
    lit = sum(1 for i in range(0, len(px), 3 * 97) if px[i] | px[i + 1] | px[i + 2] > 24)
    return lit / max(1, len(px) // (3 * 97))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--usb', default=os.path.join(ROOT, 'usb'))
    ap.add_argument('--image', help='a looper image to boot (default: build one from --usb)')
    ap.add_argument('--timeout', type=int, default=900)
    ap.add_argument('--mem', type=int, default=4608)
    ap.add_argument('--keep', action='store_true', help='leave QEMU running after the checks')
    a = ap.parse_args()
    if not os.path.exists('/dev/kvm'):
        sys.exit('needs /dev/kvm (Google\'s Android under TCG takes far too long)')
    os.makedirs(W, exist_ok=True)
    kernel = os.path.join(a.usb, 'out', 'BOOTX64.EFI')
    mods = os.path.join(a.usb, 'modules', 'lib', 'modules')
    rel = sorted(os.listdir(mods))[0]

    img = a.image
    if not img:
        gpu = os.path.join(ROOT, 'build', 'qemu-gpu')
        if not os.path.exists(os.path.join(gpu, 'virtio-gpu.ko')):
            run(['sh', os.path.join(ROOT, 'kernel', 'qemu-gpu', 'build.sh'), gpu])
        tree = os.path.join(W, 'usb')
        if os.path.exists(tree):
            shutil.rmtree(tree)
        print('== the stick tree + virtio-gpu', flush=True)
        run(['cp', '-a', a.usb, tree])
        extra = os.path.join(tree, 'modules', 'lib', 'modules', rel, 'extra')
        os.makedirs(extra, exist_ok=True)
        for k in ('virtio-gpu.ko', 'virtio_dma_buf.ko'):
            shutil.copy(os.path.join(gpu, k), extra)
        run(['depmod', '-b', os.path.join(tree, 'modules'), rel])
        print('== looper image (tools/make_gbos86_image.sh)', flush=True)
        out = os.path.join(W, 'img')
        env = dict(os.environ, GBOS_USB_SOURCE=tree, GBOS_CFG_SET='DEBUG_LOGS=1')
        run(['sh', os.path.join(ROOT, 'tools', 'make_gbos86_image.sh'), '--type', 'looper', '--data-size', '16', out], env=env,
            stdout=open(os.path.join(W, 'image.log'), 'w'), stderr=subprocess.STDOUT)
        img = sorted(f for f in (os.path.join(out, x) for x in os.listdir(out)) if f.endswith('.img'))[-1]
    disk = os.path.join(W, 'run.img')
    run(['cp', '--sparse=always', img, disk])
    off = gpt(disk)['GBOSSYS']
    shutil.copy(kernel, os.path.join(W, 'BOOTX64.EFI'))
    for f in ('serial.log', 'screen.ppm', 'screen.png'):
        if os.path.exists(os.path.join(W, f)):
            os.unlink(os.path.join(W, f))
    subprocess.run(['docker', 'rm', '-f', NAME], capture_output=True)
    print('== QEMU (%d MB, KVM, virtio-gpu, NVMe)' % a.mem, flush=True)
    run(['docker', 'run', '-d', '--name', NAME, '--device', '/dev/kvm', '-v', '%s:/q' % W, 'gbos-qemu', 'qemu-system-x86_64',
         '-machine', 'q35,accel=kvm', '-cpu', 'host', '-m', str(a.mem), '-smp', '4', '-vga', 'none', '-device', 'virtio-gpu-pci',
         '-display', 'none', '-drive', 'file=/q/run.img,if=none,id=nv,format=raw', '-device', 'nvme,drive=nv,serial=QEMU-NVME-0001',
         '-device', 'qemu-xhci', '-device', 'usb-kbd', '-device', 'usb-tablet', '-nic', 'none', '-kernel', '/q/BOOTX64.EFI',
         '-append', 'console=ttyS0,115200 loglevel=7', '-serial', 'file:/q/serial.log',
         '-monitor', 'unix:/q/mon.sock,server,nowait', '-no-reboot'], stdout=subprocess.DEVNULL)
    t0, kmsg, done = time.time(), '', False
    try:
        while time.time() - t0 < a.timeout:
            time.sleep(20)
            running = subprocess.run(['docker', 'inspect', '-f', '{{.State.Running}} {{.State.OOMKilled}}', NAME],
                                     capture_output=True, text=True).stdout.split()
            kmsg = guest_file(disk, off, '/gbos/logs/boot-1/kmsg.log')
            if 'processing action (sys.boot_completed=1)' in kmsg:
                done = True
                break
            if running[:1] != ['true']:
                check('QEMU kept running', False, 'out of memory: lower --mem' if running[1:] == ['true'] else 'it stopped')
                break
            print('  %3d s: %s' % (time.time() - t0, 'Android starting' if 'gbos-stage0: hook:' in kmsg else 'stage0'), flush=True)
        check('boot completed (sys.boot_completed=1) in %d s' % (time.time() - t0), done)
        if done:
            time.sleep(30)   # the home screen, and gbos_sync copies the logs
            frac = screendump(os.path.join(W, 'screen.png'))
            check('the screen shows something (%.0f %% of sampled pixels lit; build/qemu-boot/screen.png)' % (frac * 100), frac > 0.05)
        stage0 = guest_file(disk, off, '/gbos/logs/boot-1/stage0-dmesg.txt')
        logcat = ''.join(guest_file(disk, off, '/gbos/logs/boot-1/logcat.txt%s' % s) for s in ('.02', '.01', ''))
        logs = os.path.join(W, 'logs')
        os.makedirs(logs, exist_ok=True)
        for n, t in (('kmsg.log', kmsg), ('stage0-dmesg.txt', stage0), ('logcat.txt', logcat)):
            open(os.path.join(logs, n), 'w').write(t)
        m = re.search(r'Linux version (\S+) .*?(#\d+)', kmsg)
        check('kernel %s %s booted' % (m.group(1), m.group(2)) if m else 'kernel version in kmsg.log', bool(m) and m.group(1) == rel)
        ps = re.search(r'PATCH-STATUS (\d+) applied, (\d+) not applied', stage0)
        check('hook: every patch bound (%s)' % (ps.group(0) if ps else 'no PATCH-STATUS line'), bool(ps) and ps.group(2) == '0')
        check('hook: software rendering with SwiftShader on virtio-gpu',
              'Vulkan driver (SwiftShader, CPU) replaced' in stage0 and 'software rendering: on' in stage0)
        # a system_server crash restarts zygote; init logs every start and exit in kmsg (logcat rotates past the start)
        n_z = kmsg.count("init: starting service 'zygote'...")
        check('zygote/system_server started once, never restarted (%d starts)' % n_z,
              n_z == 1 and "Service 'zygote' (pid" not in kmsg)
        check('no fatal exception in system_server', 'FATAL EXCEPTION IN SYSTEM PROCESS' not in logcat)
    finally:
        if not a.keep:
            subprocess.run(['docker', 'rm', '-f', NAME], capture_output=True)
    print('QEMU_BOOT_TEST_PASS' if not FAIL else 'QEMU_BOOT_TEST_FAIL')
    return 1 if FAIL else 0


if __name__ == '__main__':
    sys.exit(main())
