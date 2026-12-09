#!/usr/bin/env python3
"""test_ota_tools.py: offline tests for tools/ota_check.py and tools/ota_apply.py (no network, no docker).

Builds a small synthetic OTA zip (META-INF/com/android/metadata + a stored payload.bin with a CrAU header and a
DeltaArchiveManifest), then checks: the protobuf encoder/decoder round trip, that the check-in request carries no IMEI,
MAC address or serial number (fields 1, 9, 16, 10, 17) and does ask for system updates (29), the payload offset and
manifest parsing, and that ota_apply.py refuses a source that is not the delta's source build (wrong bytes, too short)
before writing anything. Prints OTA_TOOLS_TEST_PASS.
"""
import hashlib, io, os, struct, subprocess, sys, tempfile, zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import ota_check  # noqa: E402
import ota_apply  # noqa: E402

F = ota_check.field
FAIL = []


def check(name, cond, detail=''):
    print('%s %s%s' % ('ok  ' if cond else 'FAIL', name, (' (%s)' % detail) if detail and not cond else ''))
    if not cond:
        FAIL.append(name)


# --- protobuf round trip
msg = F(1, 'abc') + F(7, 1796059079) + F(2, F(1, 'nested')) + F(29, 1)
p = ota_check.parse(msg)
check('protobuf round trip', p == [(1, b'abc'), (7, 1796059079), (2, F(1, 'nested')), (29, 1)], p)
check('varint of 300', ota_check.varint(300) == b'\xac\x02')

# --- the check-in request sends no device identifiers
req = ota_check.parse(ota_check.checkin_request('ASUS/lapis/lapis:17/X/1:user/release-keys', 1, 'lapis'))
nums = [n for n, _ in req]
for n, what in ((1, 'IMEI'), (9, 'MAC address'), (10, 'MEID'), (16, 'serial number'), (17, 'ESN'), (13, 'security token')):
    check('check-in sends no %s (field %d)' % (what, n), n not in nums, nums)
check('check-in asks for system updates (field 29 = 1)', (29, 1) in req)
ck = dict(ota_check.parse(dict(req)[4]))
build = dict(ota_check.parse(ck[1]))
check('build fingerprint, time and device are sent', build == {1: b'ASUS/lapis/lapis:17/X/1:user/release-keys', 7: 1, 9: b'lapis'}, build)

# --- a synthetic OTA package
T = tempfile.mkdtemp()
src_sys = os.urandom(8192)
new_sys, new_ven = os.urandom(12288), os.urandom(4096)
sha = lambda b: hashlib.sha256(b).digest()


def pinfo(data):
    return F(1, len(data)) + F(2, sha(data))


man = (F(13, F(1, 'system') + F(6, pinfo(src_sys)) + F(7, pinfo(new_sys)))
       + F(13, F(1, 'vendor') + F(7, pinfo(new_ven))))
payload = b'CrAU' + struct.pack('>QQI', 2, len(man), 0) + man
pkg = os.path.join(T, 'ota.zip')
with zipfile.ZipFile(pkg, 'w') as z:
    z.writestr('META-INF/com/android/metadata', 'ota-type=AB\npost-build=B/d/d:17/Y/200:user/k\npost-timestamp=5\n'
               'pre-build=B/d/d:17/X/100:user/k\n', compress_type=zipfile.ZIP_DEFLATED)
    z.writestr('payload.bin', payload, compress_type=zipfile.ZIP_STORED)

meta, off, parts = ota_apply.manifest(pkg)
with open(pkg, 'rb') as f:
    f.seek(off)
    check('payload offset points at CrAU', f.read(4) == b'CrAU')
check('metadata read', meta.get('pre-build') == 'B/d/d:17/X/100:user/k' and meta.get('post-timestamp') == '5', meta)
check('delta partition parsed', parts.get('system') == (8192, sha(src_sys).hex(), 12288, sha(new_sys).hex()), parts.get('system'))
check('full partition parsed (no source)', parts.get('vendor') == (None, None, 4096, sha(new_ven).hex()), parts.get('vendor'))
check('build number from fingerprint', ota_apply.build_number('B/d/d:17/Y/200:user/k') == '200')

# remote reading uses the same parser over HTTP ranges: the same functions on a file object
with open(pkg, 'rb') as f:
    zf = zipfile.ZipFile(f)
    roff, rsize = ota_check.payload_offset(zf, f)
    rparts = ota_check.payload_manifest(f, roff)
check('ota_check manifest (as read over HTTP)', rparts == [('system', 12288, sha(new_sys).hex(), 8192), ('vendor', 4096, sha(new_ven).hex(), None)]
      and rsize == len(payload), rparts)


# --- ota_apply.py refuses a wrong source before writing anything (exits before docker / otatools are needed)
def apply(src_bytes):
    s = os.path.join(T, 'src'); os.makedirs(s, exist_ok=True)
    if src_bytes is not None:
        with open(os.path.join(s, 'system_a.img'), 'wb') as f:
            f.write(src_bytes)
    out = os.path.join(T, 'out')
    r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'ota_apply.py'), pkg, '--from', s, '--out', out,
                        '--partitions', 'system'], capture_output=True, text=True)
    return r.returncode, r.stderr, os.path.exists(out)


rc, err, wrote = apply(os.urandom(8192))
check('wrong source refused', rc != 0 and 'is not the source this delta was made for' in err and not wrote, err[-300:])
rc, err, wrote = apply(src_sys[:4096])
check('short source refused', rc != 0 and 'is shorter than' in err and not wrote, err[-300:])
os.unlink(os.path.join(T, 'src', 'system_a.img'))
rc, err, wrote = apply(None)
check('missing source refused', rc != 0 and 'a delta needs the source build' in err and not wrote, err[-300:])
r = subprocess.run([sys.executable, '-I', os.path.join(HERE, 'ota_apply.py'), pkg, '--from', T, '--partitions', 'boot'],
                   capture_output=True, text=True)
check('partition not in the package refused', r.returncode != 0 and 'not in this package: boot' in r.stderr, r.stderr[-300:])

print('OTA_TOOLS_TEST_PASS' if not FAIL else 'OTA_TOOLS_TEST_FAIL')
sys.exit(1 if FAIL else 0)
