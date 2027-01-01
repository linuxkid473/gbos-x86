#!/usr/bin/env python3
"""CI only (it overwrites lapis/parts.sha256): build both images with small stand-ins for Google's partitions, so the
downloads, unpacking and disk writing run on every system. On Linux the file systems are also checked."""
import hashlib, os, pathlib, subprocess, sys

if not os.environ.get('CI'):
    sys.exit('ci-smoke.py changes the checkout: it only runs with CI set')
root = pathlib.Path(__file__).resolve().parent.parent
program = root / 'builder-app/target/release' / ('gbos86-builder.exe' if os.name == 'nt' else 'gbos86-builder')
work = root / 'builder-app/target/smoke'

parts = root / 'lapis/parts'
parts.mkdir(exist_ok=True)
pins = ''
for name in 'system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a'.split():
    data = os.urandom(3 << 20)
    (parts / (name + '.img')).write_bytes(data)
    pins += '%s %d %s.img\n' % (hashlib.sha256(data).hexdigest(), len(data), name)
(root / 'lapis/parts.sha256').write_text(pins)

for args in (['--standard'], ['--looper', '--data-size', '1']):
    # captured through a pipe, as the window runs it (on Windows a windowed program prints nowhere else)
    run = subprocess.run([str(program), '--build', *args, '--repo', str(root), '--work', str(work)], stdout=subprocess.PIPE)
    out = run.stdout.decode('utf-8', 'replace').replace('\r', '\n')
    print('\n'.join(line for line in out.splitlines() if '% of' not in line), flush=True)
    run.check_returncode()
    assert 'GBOS_IMAGE=' in out, 'the window would not learn where the image is'
    if (root / 'usb/secureboot/gbos86.cer').is_file():
        assert 'Secure Boot:' in out, 'built without the Secure Boot files'
    image = max((work / 'dist').glob('*.img'), key=os.path.getmtime)
    if sys.platform == 'linux':
        with open(image, 'rb') as f:
            f.seek(1024)
            table = f.read(128 * 128)
        for i in range(128):
            entry = table[i * 128:(i + 1) * 128]
            if entry[:16] == bytes(16):
                break
            first, last = (int.from_bytes(entry[a:a + 8], 'little') for a in (32, 40))
            label = entry[56:128].decode('utf-16-le').rstrip('\0')
            part = work / 'part'
            subprocess.run(['dd', 'if=%s' % image, 'of=%s' % part, 'bs=512', 'skip=%d' % first, 'count=%d' % (last - first + 1),
                            'conv=sparse', 'status=none'], check=True)
            check = ['e2fsck', '-fn'] if label in ('GBOS_META', 'GBOS_DATA') else ['fsck.fat', '-n']
            print('==', label, flush=True)
            subprocess.run([*check, str(part)], check=True)
            part.unlink()
    print('smoke ok:', args[0], image.name, flush=True)
    image.unlink()
