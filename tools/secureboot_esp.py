#!/usr/bin/env python3
"""secureboot_esp.py EFI_DIR USB_DIR: turn a staged EFI partition into the Secure Boot chain (tools/make_gbos86_image.sh runs it
when usb/secureboot/gbos86.cer exists; builder-app/src/native/secureboot.rs does the same).

  EFI/BOOT/BOOTX64.EFI  shim, EFI/BOOT/grubx64.efi GRUB, EFI/BOOT/mmx64.efi the key tool (Debian's signed builds)
  EFI/gbos/vmlinuz.efi  our kernel, signed (tools/secureboot_sign.sh)
  EFI/gbos/menu.cpio    usb/stage0_init.sh and the touch menu
"""
import hashlib, io, lzma, os, shutil, sys, tarfile, urllib.request

MIRROR = 'https://deb.debian.org/debian'
LOADERS = [('shim-signed', 'shimx64.efi.signed', 'BOOTX64.EFI'),
           ('grub-efi-amd64-signed', 'x86_64-efi-signed/grubx64.efi.signed', 'grubx64.efi'),
           ('shim-helpers-amd64-signed', 'mmx64.efi.signed', 'mmx64.efi')]


def get(url):
    with urllib.request.urlopen(url, timeout=120) as r:
        return r.read()


def from_deb(deb, suffix):
    """A file out of a .deb (an ar archive holding data.tar.xz)."""
    at = 8
    while at + 60 <= len(deb):
        name, size = deb[at:at + 16].decode().rstrip(' /'), int(deb[at + 48:at + 58])
        if name == 'data.tar.xz':
            with tarfile.open(fileobj=io.BytesIO(lzma.decompress(deb[at + 60:at + 60 + size]))) as tar:
                return next(tar.extractfile(m).read() for m in tar if m.isfile() and m.name.endswith(suffix))
        at += 60 + size + size % 2
    raise SystemExit('no %s in the package' % suffix)


def cpio(files):
    out = b''
    for ino, (name, mode, data) in enumerate(files + [('TRAILER!!!', 0, b'')], 1):
        n = name.encode() + b'\0'
        head = b'070701' + b''.join(b'%08X' % v for v in (ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(n), 0))
        out += head + n + b'\0' * (-(len(head) + len(n)) % 4) + data + b'\0' * (-len(data) % 4)
    return out


def read(path):
    with open(path, 'rb') as f:
        return f.read()


def signed(kernel):
    """Whether the PE file carries a signature (its certificate table is not empty)."""
    pe = int.from_bytes(kernel[0x3c:0x40], 'little')
    return int.from_bytes(kernel[pe + 24 + 112 + 4 * 8 + 4:][:4], 'little') > 0


def main(efi, usb):
    boot, ours = os.path.join(efi, 'EFI', 'BOOT'), os.path.join(efi, 'EFI', 'gbos')
    kernel = read(os.path.join(usb, 'out', 'BOOTX64.EFI'))
    if not signed(kernel):
        raise SystemExit('usb/out/BOOTX64.EFI is not signed: run tools/secureboot_sign.sh')
    index = lzma.decompress(get(MIRROR + '/dists/trixie/main/binary-amd64/Packages.xz')).decode()
    loaders = {}
    for package, suffix, name in LOADERS:
        stanza = next(s for s in index.split('\n\n') if s.startswith('Package: %s\n' % package))
        field = dict(line.split(': ', 1) for line in stanza.splitlines() if ': ' in line and not line.startswith(' '))
        deb = get('%s/%s' % (MIRROR, field['Filename']))
        if hashlib.sha256(deb).hexdigest() != field['SHA256']:
            raise SystemExit('checksum mismatch for %s' % package)
        loaders[name] = from_deb(deb, suffix)
    os.makedirs(boot, exist_ok=True)
    os.makedirs(ours, exist_ok=True)
    os.makedirs(os.path.join(efi, 'EFI', 'debian'), exist_ok=True)
    for name, data in loaders.items():
        with open(os.path.join(boot, name), 'wb') as f:
            f.write(data)
    with open(os.path.join(ours, 'vmlinuz.efi'), 'wb') as f:
        f.write(kernel)
    with open(os.path.join(ours, 'menu.cpio'), 'wb') as f:
        f.write(cpio([('bin', 0o40755, b''), ('bin/gbos-menu', 0o100755, read(os.path.join(usb, 'secureboot', 'gbos-menu'))),
                      ('init', 0o100755, read(os.path.join(usb, 'stage0_init.sh')))]))
    # GRUB's signed build looks for its settings here
    shutil.copy(os.path.join(usb, 'secureboot', 'grub.cfg'), os.path.join(efi, 'EFI', 'debian', 'grub.cfg'))
    shutil.copy(os.path.join(usb, 'secureboot', 'gbos86.cer'), os.path.join(efi, 'gbos86.cer'))
    print('   Secure Boot: shim, GRUB and the signed kernel on the EFI partition')


if __name__ == '__main__':
    main(*sys.argv[1:])
