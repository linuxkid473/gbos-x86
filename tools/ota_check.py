#!/usr/bin/env python3
"""ota_check.py: ask Google which OTA update it offers a Googlebook build, without downloading it.

    tools/ota_check.py [--from PARTS_DIR | --fingerprint FP --timestamp UTC] [--chain] [--partitions]

By default the build is the one in lapis/parts (vendor_a.img's build.prop, read with dump.erofs in the gbos-erofs
container). The question goes to Google's device check-in service (android.googleapis.com/checkin), the same request a
Googlebook's system updater makes: the build fingerprint, its build time and the device name, plus "send me system
updates". No IMEI, MAC address, serial number or account is sent (owner's decision, 2026-12-06).

The answer names an OTA package URL and size. The package's own metadata (target build, source build for a delta,
security patch) and its payload manifest (partitions, sizes, hashes) are read with HTTP range requests, a few hundred KB.

Prints KEY=value lines on stdout (one block per step with --chain; tools/ota_apply.sh reads them), a summary on stderr.
Exit 0 with an offer, 1 when Google offers nothing (the build is current), 2 on errors.
Idea from Project Churro (tools/updater/ota-check.sh); our own code. The protobuf field numbers are Google's
(android_checkin.proto), as used by the open-source OTA probers.
"""
import argparse, gzip, io, os, shutil, struct, subprocess, sys, urllib.request, zipfile

CHECKIN = 'https://android.googleapis.com/checkin'
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


# --- minimal protobuf (varint and length-delimited fields only; that is all the check-in uses)
def varint(n):
    out = b''
    while True:
        b = n & 0x7f
        n >>= 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


def field(num, value):
    if isinstance(value, int):
        return varint(num << 3) + varint(value)
    if isinstance(value, str):
        value = value.encode()
    return varint(num << 3 | 2) + varint(len(value)) + value


def read_varint(buf, i):
    n = shift = 0
    while True:
        b = buf[i]
        i += 1
        n |= (b & 0x7f) << shift
        if not b & 0x80:
            return n, i
        shift += 7


def parse(buf):
    """-> list of (field number, value): int for varints, bytes for length-delimited, skips fixed32/64."""
    out, i = [], 0
    while i < len(buf):
        key, i = read_varint(buf, i)
        num, wt = key >> 3, key & 7
        if wt == 0:
            v, i = read_varint(buf, i)
        elif wt == 2:
            n, i = read_varint(buf, i)
            v, i = buf[i:i + n], i + n
        elif wt == 1:
            v, i = buf[i:i + 8], i + 8
        elif wt == 5:
            v, i = buf[i:i + 4], i + 4
        else:
            raise ValueError('protobuf wire type %d' % wt)
        out.append((num, v))
    return out


def checkin_request(fp, ts, device):
    # AndroidBuildProto: id(fingerprint)=1, timestamp=7, device=9
    build = field(1, fp) + field(7, ts) + field(9, device)
    # AndroidCheckinProto: build=1, lastCheckinMsec=2, roaming=8 ("WIFI::": on Wi-Fi), userNumber=9, deviceType=14
    # (2, what Googlebooks send), voiceCapable=18, unknown19 ("WIFI")
    ck = field(1, build) + field(2, 0) + field(8, 'WIFI::') + field(9, 0) + field(14, 2) + field(18, 0) + field(19, 'WIFI')
    # AndroidCheckinRequest: id=2 (0: never checked in), digest=3, checkin=4, locale=6, timeZone=12, version=14,
    # fragment=20, userSerialNumber=22, fetchSystemUpdates=29.
    # digest is the hash of the settings the client already has ("1-" + 40 hex): an all-zero one makes Google send every
    # setting, the update_* ones included; without it the answer has no settings at all (tested 2026-12-06). It is not
    # a device identifier.
    return (field(2, 0) + field(3, '1-' + '0' * 40) + field(4, ck) + field(6, 'en-US') + field(12, 'UTC') + field(14, 3)
            + field(20, 0) + field(22, 0) + field(29, 1))


def ask_google(fp, ts, device, release, build_id):
    body = gzip.compress(checkin_request(fp, ts, device))
    req = urllib.request.Request(CHECKIN, data=body, method='POST', headers={
        'Content-Type': 'application/x-protobuffer', 'Content-Encoding': 'gzip',
        'User-Agent': 'Dalvik/2.1.0 (Linux; U; Android %s; %s Build/%s)' % (release, device, build_id)})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
    if data[:2] == b'\x1f\x8b':
        data = gzip.decompress(data)
    settings = {}
    for num, v in parse(data):
        if num == 5 and isinstance(v, bytes):   # AndroidCheckinResponse.setting: GservicesSetting{name=1, value=2}
            s = dict(parse(v))
            settings[s.get(1, b'').decode(errors='replace')] = s.get(2, b'').decode(errors='replace')
    return settings


# --- a remote zip read through HTTP range requests
class HttpFile(io.RawIOBase):
    def __init__(self, url):
        self.url, self.pos, self.fetched = url, 0, 0
        req = urllib.request.Request(url, method='HEAD')
        with urllib.request.urlopen(req, timeout=30) as r:
            self.size = int(r.headers['Content-Length'])

    def seekable(self):
        return True

    def readable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, off, whence=0):
        self.pos = {0: off, 1: self.pos + off, 2: self.size + off}[whence]
        return self.pos

    def readinto(self, b):
        if self.pos >= self.size:
            return 0
        end = min(self.pos + len(b), self.size) - 1
        req = urllib.request.Request(self.url, headers={'Range': 'bytes=%d-%d' % (self.pos, end)})
        with urllib.request.urlopen(req, timeout=60) as r:
            data = r.read()
        b[:len(data)] = data
        self.pos += len(data)
        self.fetched += len(data)
        return len(data)


def payload_offset(zf, f):
    """Byte offset of payload.bin's data inside the zip (it is stored, not compressed: update_engine streams it)."""
    zi = zf.getinfo('payload.bin')
    if zi.compress_type != zipfile.ZIP_STORED:
        raise ValueError('payload.bin is compressed')
    f.seek(zi.header_offset)
    hdr = f.read(30)
    name_len, extra_len = struct.unpack('<HH', hdr[26:30])
    return zi.header_offset + 30 + name_len + extra_len, zi.file_size


def payload_manifest(f, off):
    """-> [(partition, new size, new sha256 hex, old size or None)] from the payload's DeltaArchiveManifest."""
    f.seek(off)
    head = f.read(24)
    if head[:4] != b'CrAU':
        raise ValueError('payload.bin has no CrAU magic')
    version, msize = struct.unpack('>QQ', head[4:20])
    hlen = 24 if version >= 2 else 20
    f.seek(off + hlen)
    man = f.read(msize)
    parts = []
    for num, v in parse(man):
        if num != 13:   # DeltaArchiveManifest.partitions (PartitionUpdate)
            continue
        pu = parse(v)
        name = next((x for n, x in pu if n == 1), b'').decode()
        info = {n: dict(parse(x)) for n, x in pu if n in (6, 7)}   # old_partition_info=6, new_partition_info=7 {size=1, hash=2}
        new, old = info.get(7, {}), info.get(6)
        parts.append((name, new.get(1, 0), new.get(2, b'').hex(), old.get(1) if old else None))
    return parts


def package_info(url, want_parts):
    f = HttpFile(url)
    zf = zipfile.ZipFile(io.BufferedReader(f, 1 << 16))
    meta = {}
    for line in zf.read('META-INF/com/android/metadata').decode().splitlines():
        k, _, v = line.partition('=')
        meta[k] = v
    off, size = payload_offset(zf, f)
    parts = payload_manifest(f, off) if want_parts else []
    return meta, off, size, parts, f.size, f.fetched


def build_props(parts_dir):
    """vendor build.prop of PARTS_DIR/vendor_a.img (fingerprint, build time) via dump.erofs: the local one, else the
    gbos-erofs container's."""
    cmd = ['dump.erofs', '--cat', '--path=/build.prop']
    img = os.path.join(os.path.abspath(parts_dir), 'vendor_a.img')
    if shutil.which('dump.erofs'):
        out = subprocess.run(cmd + [img], capture_output=True, text=True)
    else:
        out = None
    if out is None or out.returncode or not out.stdout:  # an older dump.erofs has no --cat
        try:
            Z = ',z' if subprocess.run(['getenforce'], capture_output=True, text=True).stdout.strip() == 'Enforcing' else ''
        except FileNotFoundError:
            Z = ''
        out = subprocess.run(['docker', 'run', '--rm', '-v', '%s:/p:ro%s' % (os.path.abspath(parts_dir), Z), 'gbos-erofs']
                             + cmd + ['/p/vendor_a.img'], capture_output=True, text=True, check=True)
    p = dict(l.split('=', 1) for l in out.stdout.splitlines() if '=' in l and not l.startswith('#'))
    return p['ro.vendor.build.fingerprint'], int(p['ro.vendor.build.date.utc'])


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--from', dest='parts', default=os.path.join(ROOT, 'lapis', 'parts'), help='partition set (default lapis/parts)')
    ap.add_argument('--fingerprint', help='ro.vendor.build.fingerprint (instead of --from)')
    ap.add_argument('--timestamp', type=int, help='ro.vendor.build.date.utc (with --fingerprint)')
    ap.add_argument('--chain', action='store_true', help='follow each offer to the next one, up to the newest build')
    ap.add_argument('--partitions', action='store_true', help='also print each partition in the payload (PART= lines)')
    a = ap.parse_args()
    if a.fingerprint:
        if not a.timestamp:
            ap.error('--fingerprint needs --timestamp (without it Google may offer an older build)')
        fp, ts = a.fingerprint, a.timestamp
    else:
        try:  # exit 2, not Python's 1: 1 means "Google offers no update"
            fp, ts = build_props(a.parts)
        except Exception as e:
            print('cannot read build.prop from %s/vendor_a.img: %s' % (a.parts, e), file=sys.stderr)
            return 2
    step = 0
    while True:
        # fingerprint: BRAND/product/device:release/build id/incremental:type/tags
        try:
            _, rest = fp.split('/', 1)
            product, rest = rest.split('/', 1)
            device, rest = rest.split(':', 1)
            release, build_id, rest = rest.split('/', 2)
        except ValueError:
            print('not a build fingerprint: %s' % fp, file=sys.stderr)
            return 2
        try:
            s = ask_google(fp, ts, device, release, build_id)
        except Exception as e:
            print('check-in failed: %s' % e, file=sys.stderr)
            return 2
        url = s.get('update_url')
        if not url:
            if step == 0:
                print('Google offers no update for %s (current)' % fp, file=sys.stderr)
                return 1
            return 0
        try:
            meta, off, psize, parts, zsize, fetched = package_info(url, a.partitions)
        except Exception as e:
            print('cannot read the offered package %s: %s' % (url, e), file=sys.stderr)
            return 2
        pre, post = meta.get('pre-build', ''), meta.get('post-build', '')
        kind = 'delta' if pre else 'full'
        print('STEP=%d' % step)
        print('FROM=%s' % fp)
        print('OTA_TYPE=%s' % kind)
        print('OTA_URL=%s' % url)
        print('OTA_SIZE=%d' % zsize)
        print('OTA_PRE=%s' % pre)
        print('OTA_POST=%s' % post)
        print('OTA_POST_TIMESTAMP=%s' % meta.get('post-timestamp', ''))
        print('OTA_PATCH=%s' % meta.get('post-security-patch-level', ''))
        print('OTA_PAYLOAD_OFFSET=%d' % off)
        print('OTA_PAYLOAD_SIZE=%d' % psize)
        for name, nsize, nhash, osize in parts:
            print('PART=%s %d %s %s' % (name, nsize, nhash, 'delta' if osize else 'full'))
        print('%s %s -> %s, %.1f MB (%s, read %d KB of it)' % (kind, fp.split('/')[4].split(':')[0], post.split('/')[4].split(':')[0]
              if post.count('/') >= 4 else post, zsize / 1e6, url.rsplit('/', 1)[-1], fetched // 1024), file=sys.stderr)
        if kind == 'delta' and pre != fp:
            print('WARNING: the delta is for %s, not %s' % (pre, fp), file=sys.stderr)
        if not a.chain or not post or post == fp or not meta.get('post-timestamp'):
            return 0
        fp, ts, step = post, int(meta['post-timestamp']), step + 1
        if step > 20:
            return 0


if __name__ == '__main__':
    sys.exit(main())
