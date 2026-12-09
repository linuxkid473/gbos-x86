#!/usr/bin/env python3
"""boringssl_replace.py ORIGINAL OUT [--ours usb/patched/libcrypto.so]

port_build.py's libcrypto patcher. When our source-built BoringSSL (tools/boringssl-android/build.sh, shipped as
usb/patched/libcrypto.so) can stand in for ORIGINAL -- every export of ORIGINAL present in ours with the same type and object
size, nothing extra NEEDED, same SONAME (tools/boringssl-android/compare_exports.py) -- OUT is a copy of ours. Otherwise (Google
moved to a newer BoringSSL than our pinned AOSP tag) it falls back to tools/sha_redirect.py, the SHA-NI binary patch, and says so.
The first output line is "replaced" or "sha_redirect"; exit status 0 when OUT was written.
"""
import os, shutil, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))

def main(argv):
    args = [a for a in argv[1:] if not a.startswith('--ours')]
    ours = next((a.split('=', 1)[1] for a in argv[1:] if a.startswith('--ours=')),
                os.path.join(HERE, '..', 'usb', 'patched', 'libcrypto.so'))
    if len(args) != 2:
        print(__doc__); return 2
    src, dst = args
    why = 'no %s' % ours
    if os.path.isfile(ours):
        r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'boringssl-android', 'compare_exports.py'), src, ours],
                           capture_output=True, text=True)
        if r.returncode == 0:
            shutil.copyfile(ours, dst)
            print('replaced: source-built BoringSSL, %s' % r.stdout.strip().splitlines()[0])
            return 0
        why = 'exports differ: ' + '; '.join(l.strip() for l in r.stdout.splitlines()[1:6])
    r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'sha_redirect.py'), src, dst], capture_output=True, text=True)
    print('sha_redirect: our BoringSSL cannot replace this copy (%s)' % why)
    sys.stdout.write(r.stdout)
    return r.returncode

if __name__ == '__main__':
    sys.exit(main(sys.argv))
