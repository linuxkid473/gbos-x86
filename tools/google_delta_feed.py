#!/usr/bin/env python3
"""google_delta_feed.py: make, check and sign gbos86-google-delta.feed, the list the Updater app reads to build a new Google
build's super.img from Google's delta OTA (~120 MB) instead of the whole recovery image (7.7 GB). See GoogleDelta.java.

    tools/google_delta_feed.py --key KEY.pem --to lapis/parts-17068098 --from lapis/parts [--from DIR ...]
                               [--package URL_OR_ZIP ...] [--out FILE] [--upload OWNER/NAME]

  --to       the new build's partition set (NAME_a.img; the one the published update's google_part lines come from)
  --from     a partition set of an older build laptops may run; one delta line per --from
  --package  the delta for the --from of the same position (default: what Google's check-in offers that build, tools/ota_check.py)
  --out      where the signed list goes (default build/releases/gbos86-google-delta.feed)
  --upload   replace gbos86-google-delta.feed in the release sysupdate-feed of OWNER/NAME (gh), after asking

Nothing is listed unless it will work on a laptop: every partition the app uses must, in the package, start from exactly the
--from set's bytes and end at exactly the --to set's bytes (sizes and sha256). The package's sha256 and size are signed with the
update key (the same as publish_system_update.sh's), and the app checks them after the download.
"""
import argparse, hashlib, os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import ota_apply  # noqa: E402
import ota_check  # noqa: E402

PARTS = ['system', 'vendor', 'product', 'system_ext', 'system_dlkm', 'vendor_dlkm']
URL = re.compile(r'https://ota\.googlezip\.net/packages/ota-api/package/[0-9a-f]{40}\.zip')


def build_of(parts_dir):
    info = os.path.join(parts_dir, 'OTA-INFO.txt')
    if os.path.exists(info):
        for l in open(info):
            if l.startswith('post-build='):
                return int(ota_apply.build_number(l.split('=', 1)[1].strip()))
    return int(ota_apply.build_number(ota_check.build_props(parts_dir)[0]))


def offer(parts_dir):
    r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'ota_check.py'), '--from', parts_dir], capture_output=True, text=True)
    if r.returncode:
        sys.exit('Google offers no update for %s:\n%s' % (parts_dir, r.stderr[-800:]))
    kv = dict(l.split('=', 1) for l in r.stdout.splitlines() if '=' in l)
    return kv['OTA_URL'], kv.get('OTA_TYPE', '')


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--key', required=True)
    ap.add_argument('--to', required=True)
    ap.add_argument('--from', dest='src', action='append', required=True)
    ap.add_argument('--package', action='append', default=[])
    ap.add_argument('--out', default=os.path.join(ROOT, 'build', 'releases', 'gbos86-google-delta.feed'))
    ap.add_argument('--upload')
    a = ap.parse_args()
    to = build_of(a.to)
    print('target: Google build %d (%s)' % (to, a.to))
    lines = []
    for i, src in enumerate(a.src):
        frm = build_of(src)
        pkg = a.package[i] if i < len(a.package) else None
        if not pkg:
            pkg, kind = offer(src)
            print('Google offers build %d: %s (%s)' % (frm, pkg, kind))
        url = pkg if '://' in pkg else None
        if url:
            if not URL.fullmatch(url):
                sys.exit('%s is not a Google OTA package address the app accepts' % url)
            os.makedirs(ota_apply.CACHE, exist_ok=True)
            stem = url.rsplit('/', 1)[-1][:-4]
            pkg = ota_apply.download(url, os.path.join(ota_apply.CACHE, 'pkg-%s.zip' % stem), sha1=stem)
        else:
            m = re.fullmatch(r'(?:pkg-)?([0-9a-f]{40})\.zip', os.path.basename(pkg))
            if not m:
                sys.exit('%s: a local package must keep Google\'s name (<sha1>.zip or pkg-<sha1>.zip) to know its address' % pkg)
            url = 'https://ota.googlezip.net/packages/ota-api/package/%s.zip' % m.group(1)
        meta, _, parts = ota_apply.manifest(pkg)
        if not meta.get('pre-build'):
            sys.exit('%s is a full package, not a delta' % url)
        if int(ota_apply.build_number(meta.get('post-build'))) != to:
            sys.exit('%s makes build %s, not %d' % (url, ota_apply.build_number(meta.get('post-build')), to))
        if int(ota_apply.build_number(meta.get('pre-build'))) != frm:
            sys.exit('%s starts from build %s, not %d (%s)' % (url, ota_apply.build_number(meta.get('pre-build')), frm, src))
        for p in PARTS:
            if p not in parts:
                sys.exit('%s has no %s' % (url, p))
            osize, osha, nsize, nsha = parts[p]
            if not osize:
                sys.exit('%s has a full %s, not a delta: the app wants deltas only' % (url, p))
            s, t = os.path.join(src, p + '_a.img'), os.path.join(a.to, p + '_a.img')
            if ota_apply.sha256_file(s, osize) != osha:
                sys.exit('%s: %s is not the source of this delta' % (url, s))
            if os.path.getsize(t) != nsize or ota_apply.sha256_file(t) != nsha:
                sys.exit('%s: the delta does not make %s (size or sha256 differ)' % (url, t))
            print('  ok %-12s %d -> %d bytes' % (p, osize, nsize))
        h = hashlib.sha256()
        with open(pkg, 'rb') as f:
            for b in iter(lambda: f.read(8 << 20), b''):
                h.update(b)
        lines.append('delta %d %s %d %s' % (frm, url, os.path.getsize(pkg), h.hexdigest()))
        print('delta %d -> %d: %s (%d MB)' % (frm, to, url, os.path.getsize(pkg) >> 20))
    if len({l.split()[1] for l in lines}) != len(lines):
        sys.exit('two --from sets of the same build')

    body = 'gbos86-google-delta 1\nto %d\n%s\n' % (to, '\n'.join(lines))
    body += 'end %d\n' % len(body.splitlines())
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    with tempfile.TemporaryDirectory() as td:
        bf, sf, pub = os.path.join(td, 'body'), os.path.join(td, 'sig'), os.path.join(td, 'pub.pem')
        open(bf, 'w').write(body)
        subprocess.run(['openssl', 'dgst', '-sha256', '-sign', a.key, '-out', sf, bf], check=True)
        subprocess.run(['openssl', 'rsa', '-in', a.key, '-pubout', '-out', pub], check=True, capture_output=True)
        subprocess.run(['openssl', 'dgst', '-sha256', '-verify', pub, '-signature', sf, bf], check=True, capture_output=True)
        sig = open(sf, 'rb').read().hex()
    if len(sig) != 768:
        sys.exit('the key is not RSA-3072')
    with open(a.out, 'w') as f:
        f.write(body + 'rsa3072-sha256 %s\n' % sig)
    print('wrote %s:\n%s' % (a.out, body.rstrip()))
    if a.upload:
        if input('replace gbos86-google-delta.feed in %s release sysupdate-feed? [yes/no] ' % a.upload).strip() != 'yes':
            print('not uploaded')
            return 0
        subprocess.run(['gh', 'release', 'upload', 'sysupdate-feed', '--repo', a.upload, '--clobber', a.out], check=True)
        print('uploaded')
    return 0


if __name__ == '__main__':
    sys.exit(main())
