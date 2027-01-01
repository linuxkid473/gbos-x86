"""aml.py -- just enough of an ACPI compiler to give QEMU an extra table (-acpitable file=...), so a test needs no iasl.
ACPI 6.5 chapter 20. Names are 4 characters, padded with "_". Paths: "\\_SB.PCI0" (absolute) or "DSB0" (relative)."""
import struct


def _seg(s):
    return s.ljust(4, '_').encode()


def name(path):
    root = b'\\' if path.startswith('\\') else b''
    segs = [_seg(s) for s in path.lstrip('\\').split('.') if s]
    if not segs:
        return root + b'\0'
    if len(segs) == 1:
        return root + segs[0]
    if len(segs) == 2:
        return root + b'\x2e' + b''.join(segs)
    return root + b'\x2f' + bytes([len(segs)]) + b''.join(segs)


def _pkg(body):
    """PkgLength counts itself."""
    for extra in range(4):
        n = len(body) + 1 + extra
        if extra == 0 and n < 0x40:
            return bytes([n]) + body
        if extra and n < 1 << (4 + 8 * extra):
            return bytes([extra << 6 | n & 15]) + bytes(n >> (4 + 8 * i) & 0xff for i in range(extra)) + body
    raise ValueError('package too long')


def integer(v):
    if v in (0, 1):
        return bytes([v])
    if v < 1 << 8:
        return b'\x0a' + bytes([v])
    if v < 1 << 16:
        return b'\x0b' + struct.pack('<H', v)
    return b'\x0c' + struct.pack('<I', v)


def string(s):
    return b'\x0d' + s.encode() + b'\0'


def eisaid(s):
    """EisaId("PNP0C0D")"""
    a, b, c = (ord(x) - 0x40 for x in s[:3])
    v = (a << 26 | b << 21 | c << 16 | int(s[3:], 16))
    return b'\x0c' + struct.pack('>I', v)


def scope(path, *body):
    return b'\x10' + _pkg(name(path) + b''.join(body))


def device(path, *body):
    return b'\x5b\x82' + _pkg(name(path) + b''.join(body))


def define(path, value):
    return b'\x08' + name(path) + value


def method(path, args, *body):
    return b'\x14' + _pkg(name(path) + bytes([args | 8]) + b''.join(body))      # 8 = Serialized


def debug(text):
    """Store (text, Debug): printed by the kernel with acpi.aml_debug_output=1."""
    return b'\x70' + string(text) + b'\x5b\x31'


def sleep(ms):
    return b'\x5b\x22' + integer(ms)


def store(value, path):
    return b'\x70' + value + name(path)


def ret(value):
    return b'\xa4' + value


ARG0 = b'\x68'


def io_byte(region, field, port):
    """OperationRegion (region, SystemIO, port, 1) with one field of 8 bits."""
    return b'\x5b\x80' + name(region) + b'\x01' + integer(port) + integer(1) + b'\x5b\x81' + _pkg(name(region) + b'\x01' + _seg(field) + b'\x08')


def if_zero(path, *body):
    """If (!path) {body}"""
    return b'\xa0' + _pkg(b'\x92' + name(path) + b''.join(body))


def table(*body, oem_id='GBOS', table_id='T2TEST'):
    """An SSDT."""
    data = b''.join(body)
    head = b'SSDT' + struct.pack('<IBB', 36 + len(data), 2, 0) + oem_id.ljust(6).encode() + table_id.ljust(8).encode() \
        + struct.pack('<I4sI', 1, b'GBOS', 1)
    raw = bytearray(head + data)
    raw[9] = -sum(raw) & 0xff
    return bytes(raw)
