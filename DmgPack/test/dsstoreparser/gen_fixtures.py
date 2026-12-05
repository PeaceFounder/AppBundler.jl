"""Generate .DS_Store fixtures for the Julia test suite.

The files are written by a small spec-following writer (bulk-loaded B-tree,
so the tree depth can be forced) and are then read back with the independent
`ds_store` Python package to confirm they are valid.

Requires `pip install ds-store mac_alias` (ds_store is used only to verify the
output; mac_alias writes the alias fixtures).

Usage (from the package root): python3 test/gen_fixtures.py test/fixtures
"""
import datetime
import math
import os
import plistlib
import struct
import sys

BLOCK_LOG2 = 12  # bookkeeping + DSDB blocks: 4096 bytes
BLOCK_SIZE = 1 << BLOCK_LOG2


def utf16be(s):
    b = s.encode("utf-16-be")
    return struct.pack(">I", len(b) // 2) + b


def encode_record(filename, code, typ, value):
    out = utf16be(filename) + code + typ
    if typ == b"bool":
        out += struct.pack(">?", value)
    elif typ in (b"long", b"shor"):
        out += struct.pack(">I", value)
    elif typ == b"type":
        out += value
    elif typ == b"ustr":
        out += utf16be(value)
    elif typ == b"blob":
        out += struct.pack(">I", len(value)) + value
    elif typ in (b"comp", b"dutc"):
        out += struct.pack(">Q", value)
    else:
        raise ValueError(typ)
    return out


def sort_key(rec):
    return (rec[0].lower(), rec[1])


def split_even(n, parts):
    """Sizes of `parts` chunks that add up to n, as even as possible."""
    q, r = divmod(n, parts)
    return [q + (1 if i < r else 0) for i in range(parts)]


def write_dsstore(path, records, fanout, node_log2=12):
    """Write records into a .DS_Store whose B-tree nodes hold at most `fanout` records."""
    NODE_LOG2 = node_log2
    NODE_SIZE = 1 << node_log2
    records = sorted(records, key=sort_key)
    blocks = []  # node payloads; block id = index + 2 (0 = bookkeeping, 1 = DSDB header)

    def new_block(payload):
        assert len(payload) <= NODE_SIZE, "node too large"
        blocks.append(payload)
        return len(blocks) + 1

    def leaf(recs):
        return new_block(struct.pack(">II", 0, len(recs)) + b"".join(encode_record(*r) for r in recs))

    def node(children, seps):
        body = b"".join(struct.pack(">I", c) + encode_record(*s) for c, s in zip(children, seps))
        return new_block(struct.pack(">II", children[-1], len(seps)) + body)

    # Leaves: n records -> L leaves separated by L-1 records pulled up.
    n = len(records)
    nleaves = max(1, math.ceil((n + 1) / (fanout + 1)))
    children, seps, i = [], [], 0
    for k, size in enumerate(split_even(n - (nleaves - 1), nleaves)):
        children.append(leaf(records[i:i + size]))
        i += size
        if k < nleaves - 1:
            seps.append(records[i])
            i += 1
    levels = 0
    # Internal levels.
    while len(children) > 1:
        m = len(children)
        ngroups = max(1, math.ceil(m / (fanout + 1)))
        new_children, new_seps, ci = [], [], 0
        for g, size in enumerate(split_even(m, ngroups)):
            new_children.append(node(children[ci:ci + size], seps[ci:ci + size - 1]))
            ci += size
            if g < ngroups - 1:
                new_seps.append(seps[ci - 1])
        children, seps = new_children, new_seps
        levels += 1
    root_node = children[0]
    nnodes = len(blocks)

    dsdb = struct.pack(">IIIII", root_node, levels, n, nnodes, 0x1000)

    # Block 0 (bookkeeping) at 1*BLOCK_SIZE, DSDB at 2*BLOCK_SIZE, nodes from 3*BLOCK_SIZE.
    nblocks = 2 + len(blocks)
    offs = [BLOCK_SIZE, 2 * BLOCK_SIZE] + [3 * BLOCK_SIZE + k * NODE_SIZE for k in range(len(blocks))]
    addrs = [BLOCK_SIZE | BLOCK_LOG2, 2 * BLOCK_SIZE | BLOCK_LOG2] + [o | NODE_LOG2 for o in offs[2:]]
    root = struct.pack(">II", nblocks, 0)
    root += b"".join(struct.pack(">I", a) for a in addrs)
    root += b"\0" * (4 * ((-nblocks) % 256))
    root += struct.pack(">I", 1) + bytes([4]) + b"DSDB" + struct.pack(">I", 1)
    root += struct.pack(">I", 0) * 32  # empty free list
    assert len(root) <= BLOCK_SIZE

    body = bytearray(3 * BLOCK_SIZE + NODE_SIZE * len(blocks))
    hdr = b"Bud1" + struct.pack(">III", BLOCK_SIZE, BLOCK_SIZE, BLOCK_SIZE) + b"\0" * 16
    body[0:len(hdr)] = hdr
    for off, payload in zip(offs, [root, dsdb] + blocks):
        body[off:off + len(payload)] = payload
    with open(path, "wb") as f:
        f.write(b"\0\0\0\1" + bytes(body))
    return levels, nnodes


def plist(d):
    return plistlib.dumps(d, fmt=plistlib.FMT_BINARY)


def mactime_ticks(dt):
    return int((dt - datetime.datetime(1904, 1, 1)).total_seconds()) * 65536


def make_aliases():
    """v2 and v3 alias records written by the independent mac_alias package."""
    from mac_alias import Alias, TargetInfo, VolumeInfo
    from mac_alias.utils import mac_epoch

    def date(*args, us=0):
        dt = datetime.datetime(*args, microsecond=us)
        return mac_epoch + (dt - datetime.datetime(1904, 1, 1))

    dmg = Alias(
        version=2,
        volume=VolumeInfo("Macintosh HD", date(2020, 1, 1), b"H+", 0, 0x4880, b"\0\0",
                          posix_path="/"),
        target=TargetInfo(0, "Disk.dmg", 100, 101, date(2026, 1, 2, 3, 4, 5), b"\0" * 4, b"\0" * 4,
                          posix_path="/Users/me/Disk.dmg"),
    )
    v2 = Alias(
        version=2,
        volume=VolumeInfo("Ünïcödé Vol", date(2026, 11, 5, 7, 15, 50, us=500000), b"H+", 5, 3330,
                          b"\0\0", driver_name="drv", posix_path="/Volumes/Ünïcödé Vol",
                          disk_image_alias=dmg),
        target=TargetInfo(0, "bg 😀.png", 18, 19, date(2026, 11, 12, 12, 0, 0, us=250000),
                          b"8BIM", b"PNGf", folder_name=".background", cnid_path=[2, 18],
                          carbon_path="Ünïcödé Vol:.background:bg 😀.png",
                          posix_path="/.background/bg 😀.png", user_home_prefix_len=3),
        extra=[(99, b"\x01\x02\x03")],
    )
    v3 = Alias(
        version=3,
        volume=VolumeInfo("Data", date(2025, 6, 1, 8, 0, 0), b"H+\0\0", 0, 0x80, b"\0\0",
                          posix_path="/System/Volumes/Data"),
        target=TargetInfo(1, "Pictures", 2, 4242, date(2025, 6, 2, 9, 30, 0, us=750000),
                          b"\0" * 4, b"\0" * 4, posix_path="/Users/me/Pictures"),
    )
    out = {}
    for name, a in (("v2", v2), ("v3", v3)):
        b = a.to_bytes()
        if a.version == 2:  # mac_alias's reader mis-sizes the v3 fixed part, so check v2 only
            back = Alias.from_bytes(b)
            assert back.target.filename == a.target.filename and back.volume.name == a.volume.name
        out[name] = b
    return out


ALIASES = make_aliases()


def iloc(x, y):
    return struct.pack(">II", x, y) + b"\xff" * 6 + b"\0\0"


SMALL = [
    (".", b"bwsp", b"blob", plist({"ShowStatusBar": False, "WindowBounds": "{{200, 120}, {600, 360}}",
                                   "SidebarWidth": 180, "ShowToolbar": True})),
    (".", b"icvp", b"blob", plist({"iconSize": 128.0, "arrangeBy": "none", "labelOnBottom": True,
                                   "backgroundType": 2, "backgroundImageAlias": ALIASES["v2"]})),
    (".", b"pict", b"blob", ALIASES["v3"]),
    (".", b"vSrn", b"long", 1),
    (".", b"icvl", b"type", b"icnv"),
    ("Applications", b"Iloc", b"blob", iloc(450, 170)),
    ("App.app", b"Iloc", b"blob", iloc(150, 170)),
    ("App.app", b"cmmt", b"ustr", "Ünïcödé comment ✓ 😀"),
    ("App.app", b"dscl", b"bool", True),
    ("App.app", b"ICVO", b"bool", False),
    ("App.app", b"fwvh", b"shor", 300),
    ("App.app", b"logS", b"comp", 1234567890123),
    ("App.app", b"modD", b"dutc", mactime_ticks(datetime.datetime(2026, 11, 12, 12, 0, 0))),
    ("App.app", b"pict", b"blob", b"\x01\x02\x03"),
    ("Ünïcödé 😀.txt", b"Iloc", b"blob", iloc(10, 20)),
]

N_LARGE = 500


def large_records():
    return [(f"file{i:05d}.txt", b"Iloc", b"blob", iloc(i, 2 * i)) for i in range(1, N_LARGE + 1)]


def verify(path, expected_count):
    """Read back with the independent ds_store package."""
    from ds_store import DSStore
    with DSStore.open(path, "r") as d:
        entries = list(d)
    assert len(entries) == expected_count, (path, len(entries), expected_count)
    return entries


def write_plists(testdir):
    # test.bplist is read by plist-test.jl
    with open(os.path.join(testdir, "test.bplist"), "wb") as f:
        f.write(plist({"TestString": "Hello World", "TestArray": [1, 2, 3], "TestDict": {"Nested": False}}))
    rich = {
        "unicode": "Ünïcödé ✓ 😀",
        "neg": -42,
        "big": 2**40,
        "maxint": 2**63 - 1,
        "minint": -(2**63),
        "u64max": 2**64 - 1,          # written as a 16-byte integer
        "float": 3.25,
        "date": datetime.datetime(2026, 11, 12, 12, 0, 0),
        "data": b"\x00\x01\xff",
        "yes": True,
        "no": False,
        "nested": {"list": [1, "two", 3.0, [True]]},
        "long_list": list(range(300)),  # > 255 objects: 2-byte object refs
        "long_string": "x" * 100,       # length > 14: extended length marker
    }
    with open(os.path.join(testdir, "fixtures", "rich.bplist"), "wb") as f:
        f.write(plist(rich))
    for name, b in ALIASES.items():
        with open(os.path.join(testdir, "fixtures", f"{name}.alias"), "wb") as f:
            f.write(b)


if __name__ == "__main__":
    outdir = sys.argv[1]
    os.makedirs(outdir, exist_ok=True)
    write_plists(os.path.dirname(os.path.abspath(outdir)))

    p = os.path.join(outdir, "small.DS_Store")
    print("small (levels, nodes)", write_dsstore(p, SMALL, fanout=16))
    for e in verify(p, len(SMALL)):
        print("  ", e.filename, e.code, e.type, e.value)

    p = os.path.join(outdir, "small_tree.DS_Store")
    print("small_tree (levels, nodes)", write_dsstore(p, SMALL, fanout=3))
    assert [(e.filename, e.code) for e in verify(p, len(SMALL))] == \
        [(f, c) for f, c, *_ in sorted(SMALL, key=sort_key)]

    p = os.path.join(outdir, "empty.DS_Store")
    print("empty (levels, nodes)", write_dsstore(p, [], fanout=64))
    verify(p, 0)

    p = os.path.join(outdir, "large.DS_Store")
    print("large (levels, nodes)", write_dsstore(p, large_records(), fanout=4, node_log2=9))
    entries = verify(p, N_LARGE)
    assert [e.filename for e in entries] == [f"file{i:05d}.txt" for i in range(1, N_LARGE + 1)]
    assert all(e.value == (i, 2 * i) for i, e in enumerate(entries, 1))
    print("  ds_store reads all", len(entries), "records in order")
