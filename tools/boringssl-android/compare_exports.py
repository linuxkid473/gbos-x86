#!/usr/bin/env python3
"""compare_exports.py GOOGLE_LIBCRYPTO OUR_LIBCRYPTO

Can OUR_LIBCRYPTO replace GOOGLE_LIBCRYPTO? Checks, with readelf (binutils):
  * every symbol Google's copy exports (defined, global/weak, in .dynsym) is exported by ours, with the same type (FUNC/OBJECT)
    and, for objects, the same size (a different size means a different struct layout: a different BoringSSL);
  * ours needs no library Google's does not (NEEDED) and has the same SONAME;
  * a symbol Google exports under a version (name@@VERSION; Cronet's libcrypto_httpengine.so uses INTERSECTED_SYMBOLS, which
    libhttpengine.so's version need names) is exported under the same version by ours.
Extra exports in ours are only listed; compiler markers (IGNORE) are skipped. Prints EXPORTS_MATCH and exits 0, or EXPORTS_DIFFER with the differences and exits 1.
"""
import subprocess, sys

# Markers the compiler adds, not part of BoringSSL (Google builds with AutoFDO flow-sensitive discriminators); nothing imports them.
IGNORE = {'__llvm_fs_discriminator__'}

def dynsyms(path):
    out = subprocess.run(['readelf', '--dyn-syms', '-W', path], capture_output=True, text=True, check=True).stdout
    syms = {}
    for line in out.splitlines():
        f = line.split()
        # Num: Value Size Type Bind Vis Ndx Name
        if len(f) < 8 or not f[0].rstrip(':').isdigit() or f[6] == 'UND' or f[4] not in ('GLOBAL', 'WEAK'):
            continue
        if f[7].split('@')[0] in IGNORE:
            continue
        syms[f[7].split('@')[0]] = (f[3], int(f[2], 0) if f[2].startswith('0x') else int(f[2]))
    return syms

def dynvers(path):
    """{symbol: version} for the defined global/weak symbols that carry one (readelf prints name@VERSION or name@@VERSION)."""
    out = subprocess.run(['readelf', '--dyn-syms', '-W', path], capture_output=True, text=True, check=True).stdout
    vers = {}
    for line in out.splitlines():
        f = line.split()
        if len(f) < 8 or not f[0].rstrip(':').isdigit() or f[6] == 'UND' or f[4] not in ('GLOBAL', 'WEAK') or '@' not in f[7]:
            continue
        name, ver = f[7].split('@', 1)
        vers[name] = ver.lstrip('@')
    return vers

def dyn(path, tag):
    out = subprocess.run(['readelf', '-d', '-W', path], capture_output=True, text=True, check=True).stdout
    return sorted(l.split('[', 1)[1].rstrip(']') for l in out.splitlines() if '(%s)' % tag in l)

def main(argv):
    if len(argv) != 3:
        print(__doc__); return 2
    g, o = dynsyms(argv[1]), dynsyms(argv[2])
    bad = []
    for name, (typ, size) in sorted(g.items()):
        if name not in o:
            bad.append('missing  %s (%s)' % (name, typ))
        elif o[name][0] != typ:
            bad.append('type     %s: Google %s, ours %s' % (name, typ, o[name][0]))
        elif typ == 'OBJECT' and o[name][1] != size:
            bad.append('size     %s: Google %d, ours %d' % (name, size, o[name][1]))
    gv, ov = dynvers(argv[1]), dynvers(argv[2])
    for name, ver in sorted(gv.items()):
        if name in o and ov.get(name) != ver:
            bad.append('version  %s: Google @%s, ours %s' % (name, ver, ('@' + ov[name]) if name in ov else 'none'))
    gn, on = dyn(argv[1], 'NEEDED'), dyn(argv[2], 'NEEDED')
    extra_needed = [n for n in on if n not in gn]
    if extra_needed:
        bad.append('NEEDED   ours also needs %s' % ', '.join(extra_needed))
    if dyn(argv[1], 'SONAME') != dyn(argv[2], 'SONAME'):
        bad.append('SONAME   Google %s, ours %s' % (dyn(argv[1], 'SONAME'), dyn(argv[2], 'SONAME')))
    extra = sorted(set(o) - set(g))
    print('Google exports %d, ours %d (%d extra in ours)' % (len(g), len(o), len(extra)))
    for n in extra[:20]:
        print('  extra    %s' % n)
    if bad:
        for b in bad:
            print('  ' + b)
        print('EXPORTS_DIFFER (%d)' % len(bad)); return 1
    print('EXPORTS_MATCH'); return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv))
