#!/usr/bin/env python3
"""ota_apply.py: turn a Google OTA package into a new partition set, instead of downloading a 7.7 GB recovery image.

    tools/ota_apply.py [PACKAGE] [--from PARTS_DIR] [--out DIR] [--partitions system,vendor,...]

PACKAGE is an OTA zip URL or a local file. Without it, tools/ota_check.py asks Google which package it offers the build
in --from, and that one is used. A delta package (~120 MB) needs --from to be exactly its source build; a full one
(~3 GB) needs no source.

  --from  source partition set (default lapis/parts: NAME_a.img files from tools/fetch_google_parts.py)
  --out   where the new set goes (default lapis/parts-<new build number>), same NAME_a.img names, so build.sh /
          port_build.sh take it like a set cut from a recovery image
  --partitions  default: system, vendor, product, system_ext, system_dlkm, vendor_dlkm (the ones gbOS86 uses)

Every partition is checked twice: the source's sha256 must be the one the delta was made from (else nothing is applied),
and the result's sha256 must be the one in the payload manifest. The package itself comes over HTTPS from Google and,
when its file name is a 40-hex SHA-1 (Google's ota-api names), that SHA-1 is checked too.

The patching is done by AOSP's own ota_extractor (update_engine's code, so every delta operation Google uses works), from
the otatools.zip of a pinned AOSP CI build (~520 MB, ci.android.com, cached in build/ota/), run in the gbos-erofs container
with no network. Idea from Project Churro (tools/updater/ota-update.sh); our own code.
"""
import argparse, hashlib, os, re, shutil, subprocess, sys, urllib.request, zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import ota_check  # noqa: E402

# AOSP CI build whose otatools.zip provides ota_extractor (aosp-android-latest-release, last known good on 2026-12-06)
OTATOOLS_BUILD = os.environ.get('OTATOOLS_BUILD', '17087704')
OTATOOLS_TARGET = 'aosp_cf_x86_64_only_phone-userdebug'
OTATOOLS_SHA256 = {'17087704': 'dc5f9b357fec4010f76190343be378c966cbda6924dec9e2576c980d0586dee1'}
DEFAULT_PARTS = ['system', 'vendor', 'product', 'system_ext', 'system_dlkm', 'vendor_dlkm']
CACHE = os.path.join(ROOT, 'build', 'ota')


def sha256_file(path, size=None):
    h, left = hashlib.sha256(), size
    with open(path, 'rb') as f:
        while left is None or left > 0:
            b = f.read(8 << 20 if left is None else min(8 << 20, left))
            if not b:
                break
            h.update(b)
            if left is not None:
                left -= len(b)
    if left:
        return None   # shorter than size
    return h.hexdigest()


def download(url, dest, sha256=None, sha1=None):
    if os.path.exists(dest):
        return dest
    tmp = dest + '.part'
    print('downloading %s' % url, file=sys.stderr)
    h256, h1, n = hashlib.sha256(), hashlib.sha1(), 0
    with urllib.request.urlopen(url, timeout=60) as r, open(tmp, 'wb') as f:
        total = int(r.headers.get('Content-Length') or 0)
        while True:
            b = r.read(8 << 20)
            if not b:
                break
            f.write(b)
            h256.update(b)
            h1.update(b)
            n += len(b)
            if total:
                print('\r  %d / %d MB' % (n >> 20, total >> 20), end='', file=sys.stderr)
    print(file=sys.stderr)
    if sha256 and h256.hexdigest() != sha256:
        os.unlink(tmp)
        sys.exit('%s: sha256 %s, expected %s' % (url, h256.hexdigest(), sha256))
    if sha1 and h1.hexdigest() != sha1:
        os.unlink(tmp)
        sys.exit('%s: sha1 %s, but the file is named after %s' % (url, h1.hexdigest(), sha1))
    os.rename(tmp, dest)
    return dest


def otatools():
    """-> directory with bin/ota_extractor and lib64/ (its RUNPATH finds ../lib64)."""
    d = os.path.join(CACHE, 'otatools-%s' % OTATOOLS_BUILD)
    if os.path.exists(os.path.join(d, 'bin', 'ota_extractor')):
        return d
    z = download('https://ci.android.com/builds/submitted/%s/%s/latest/raw/otatools.zip' % (OTATOOLS_BUILD, OTATOOLS_TARGET),
                 os.path.join(CACHE, 'otatools-%s.zip' % OTATOOLS_BUILD), sha256=OTATOOLS_SHA256.get(OTATOOLS_BUILD))
    if OTATOOLS_BUILD not in OTATOOLS_SHA256:
        print('NOTE: otatools build %s has no pinned sha256; add %s to OTATOOLS_SHA256' % (OTATOOLS_BUILD, sha256_file(z)),
              file=sys.stderr)
    tmp = d + '.part'
    shutil.rmtree(tmp, ignore_errors=True)
    with zipfile.ZipFile(z) as zf:
        for name in zf.namelist():
            if name == 'bin/ota_extractor' or re.fullmatch(r'lib64/[^/]+\.so[.0-9]*', name):
                zf.extract(name, tmp)
    os.chmod(os.path.join(tmp, 'bin', 'ota_extractor'), 0o755)
    os.rename(tmp, d)
    os.unlink(z)
    return d


def manifest(pkg):
    """-> (metadata dict, payload offset, {partition: (old size, old sha, new size, new sha)}) of a local OTA zip."""
    with open(pkg, 'rb') as f:
        zf = zipfile.ZipFile(f)
        meta = dict(l.partition('=')[::2] for l in zf.read('META-INF/com/android/metadata').decode().splitlines())
        off, _ = ota_check.payload_offset(zf, f)
        f.seek(off)
        head = f.read(24)
        version, msize = int.from_bytes(head[4:12], 'big'), int.from_bytes(head[12:20], 'big')
        f.seek(off + (24 if version >= 2 else 20))
        man = f.read(msize)
    parts = {}
    for num, v in ota_check.parse(man):
        if num != 13:
            continue
        pu = ota_check.parse(v)
        name = next((x for n, x in pu if n == 1), b'').decode()
        info = {n: dict(ota_check.parse(x)) for n, x in pu if n in (6, 7)}
        old, new = info.get(6, {}), info.get(7, {})
        parts[name] = (old.get(1), old.get(2, b'').hex() or None, new.get(1, 0), new.get(2, b'').hex())
    return meta, off, parts


def build_number(fp):
    m = re.search(r'/(\d+):', fp or '')
    return m.group(1) if m else 'new'


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('package', nargs='?', help='OTA zip URL or file (default: what Google offers the --from build)')
    ap.add_argument('--from', dest='src', default=os.path.join(ROOT, 'lapis', 'parts'))
    ap.add_argument('--out')
    ap.add_argument('--partitions', default=','.join(DEFAULT_PARTS))
    a = ap.parse_args()
    os.makedirs(CACHE, exist_ok=True)

    pkg = a.package
    if not pkg:
        r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'ota_check.py'), '--from', a.src],
                           capture_output=True, text=True)
        sys.stderr.write(r.stderr)
        if r.returncode:
            return r.returncode
        pkg = dict(l.split('=', 1) for l in r.stdout.splitlines() if '=' in l)['OTA_URL']
    if '://' in pkg:
        base = pkg.rsplit('/', 1)[-1]
        stem = base[:-4] if base.endswith('.zip') else base
        pkg = download(pkg, os.path.join(CACHE, 'pkg-' + base), sha1=stem if re.fullmatch(r'[0-9a-f]{40}', stem) else None)

    meta, off, parts = manifest(pkg)
    pre, post = meta.get('pre-build', ''), meta.get('post-build', '')
    print('%s package: %s -> %s' % ('delta' if pre else 'full', pre or '(any)', post), file=sys.stderr)
    want = [p for p in a.partitions.split(',') if p]
    missing = [p for p in want if p not in parts]
    if missing:
        sys.exit('not in this package: %s (it has %s)' % (', '.join(missing), ', '.join(sorted(parts))))
    out = os.path.abspath(a.out or os.path.join(ROOT, 'lapis', 'parts-' + build_number(post)))
    src = os.path.abspath(a.src)

    # 1. every source must be exactly the build the delta was made from (checked before anything is written)
    for p in want:
        osize, osha, _, _ = parts[p]
        if osize is None:
            continue   # full partition: no source needed
        s = os.path.join(src, p + '_a.img')
        if not os.path.exists(s):
            sys.exit('%s missing: a delta needs the source build %s' % (s, pre))
        got = sha256_file(s, osize)
        if got is None:
            sys.exit('%s is shorter than the %d bytes the delta expects: not its source build %s' % (s, osize, pre))
        if got != osha:
            sys.exit('%s is not the source this delta was made for (first %d bytes: sha256 %s, expected %s; source build %s)'
                     % (s, osize, got, osha, pre))
    print('sources match the delta\'s source build' if pre else 'full package: no source needed', file=sys.stderr)

    # 2. apply, one partition at a time, in the container with no network
    ot = otatools()
    work = os.path.join(CACHE, 'work')
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(os.path.join(work, 'in'))
    os.makedirs(os.path.join(work, 'out'))
    os.makedirs(out, exist_ok=True)
    Z = ''
    try:
        if subprocess.run(['getenforce'], capture_output=True, text=True).stdout.strip() == 'Enforcing':
            Z = ',z'
    except FileNotFoundError:
        pass
    for p in want:
        osize, _, nsize, nsha = parts[p]
        inp = os.path.join(work, 'in', p + '.img')
        if osize is not None:
            # ota_extractor reads NAME.img; the source is cut to the size the delta expects
            with open(os.path.join(src, p + '_a.img'), 'rb') as fi, open(inp, 'wb') as fo:
                left = osize
                while left:
                    b = fi.read(min(8 << 20, left))
                    fo.write(b)
                    left -= len(b)
        print('applying %s ...' % p, file=sys.stderr)
        uid = '%d:%d' % (os.getuid(), os.getgid())
        r = subprocess.run(['docker', 'run', '--rm', '--network', 'none', '-u', uid,
                            '-v', '%s:/ot:ro%s' % (ot, Z), '-v', '%s:/pkg.zip:ro%s' % (os.path.abspath(pkg), Z),
                            '-v', '%s:/w%s' % (work, Z), 'gbos-erofs',
                            '/ot/bin/ota_extractor', '--payload', '/pkg.zip', '--payload_offset', str(off),
                            '--input_dir', '/w/in', '--output_dir', '/w/out', '--partitions', p],
                           capture_output=True, text=True)
        res = os.path.join(work, 'out', p + '.img')
        if r.returncode or not os.path.exists(res):
            sys.stderr.write('\n'.join(l for l in (r.stdout + r.stderr).splitlines() if 'INFO:' not in l)[-3000:] + '\n')
            sys.exit('ota_extractor failed on %s (exit %d)' % (p, r.returncode))
        got = sha256_file(res, nsize)
        if got != nsha:
            sys.exit('%s: result sha256 %s, the payload says %s' % (p, got, nsha))
        os.replace(res, os.path.join(out, p + '_a.img'))
        if os.path.exists(inp):
            os.unlink(inp)
        print('OK    %s_a.img %d bytes, sha256 %s (as in the payload)' % (p, nsize, nsha[:16]), file=sys.stderr)
    shutil.rmtree(work, ignore_errors=True)
    with open(os.path.join(out, 'OTA-INFO.txt'), 'w') as f:
        f.write('post-build=%s\npre-build=%s\npost-timestamp=%s\npost-security-patch-level=%s\npackage=%s\nsource=%s\n'
                % (post, pre, meta.get('post-timestamp', ''), meta.get('post-security-patch-level', ''),
                   a.package or os.path.basename(pkg), src if pre else ''))
    print('wrote %s (%s)' % (out, post), file=sys.stderr)
    print('OTA_APPLY_DONE %s' % out)
    return 0


if __name__ == '__main__':
    sys.exit(main())
