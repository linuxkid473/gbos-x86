#!/usr/bin/env python3
"""httpengine_replace.py ORIGINAL OUT [--ours=usb/patched/libcrypto_httpengine.so]

port_build.py's patcher for Cronet's BoringSSL (the tethering APEX's lib64/libcrypto_httpengine.so, which libhttpengine.so loads for
every download over TLS). Google builds it for Panther Lake: AES-GCM runs VAES/VPCLMULQDQ, hashing GFNI and SHA-NI unconditionally, and
the kernel emulates every one of those instructions (about 59 million in the first two minutes of a first boot, with the laptop
frozen and the fan at full speed). Our source-built BoringSSL for Haswell and newer picks its code paths by CPUID instead
(tools/boringssl-android/build.sh with BORINGSSL_FLAVOR=httpengine).

OUT is a copy of ours when ours can stand in for ORIGINAL (tools/boringssl-android/compare_exports.py: every export with the same type,
object size and symbol version, same SONAME, nothing extra NEEDED). Otherwise nothing is written and the exit status is 3: there is no
fallback. The first output line is "replaced".
"""
import os, shutil, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))

def main(argv):
    args = [a for a in argv[1:] if not a.startswith('--ours=')]
    ours = next((a.split('=', 1)[1] for a in argv[1:] if a.startswith('--ours=')),
                os.path.join(HERE, '..', 'usb', 'patched', 'libcrypto_httpengine.so'))
    if len(args) != 2:
        print(__doc__); return 2
    src, dst = args
    if not os.path.isfile(ours):
        print('no %s (tools/boringssl-android/build.sh with BORINGSSL_FLAVOR=httpengine builds it)' % ours); return 3
    r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'boringssl-android', 'compare_exports.py'), src, ours],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print('our libcrypto_httpengine.so cannot replace this copy: ' + '; '.join(l.strip() for l in r.stdout.splitlines()[1:6])); return 3
    shutil.copyfile(ours, dst)
    print('replaced: source-built BoringSSL (httpengine), %s' % r.stdout.strip().splitlines()[0])
    return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv))
