#!/usr/bin/env python3
"""Turn a disk image into the zstd stream that the flasher writes, and
work out how to name and verify it.

Usage: prepare-image.py <image> <out.zst>

<image> may be raw, or compressed with gzip, xz, bzip2 or zstd, or a zip
holding exactly one file; the format is told by its magic bytes, not its
name. The board decompresses with zstd while writing, so a zstd image (such
as Yocto's .wic.zst) is copied as is and anything else is recompressed.

Prints one line:

    <raw-bytes> <crc32> <md5> <zst-bytes> <format> <copied|recompressed>

The CRC32 names the staged files; the MD5 is what the board checks after
reading the eMMC back. Errors go to stderr with exit status 1. Run by
stage.sh inside the bbb-flasher-server image (which has the zstd CLI; this
Python has no zstd module).
"""
import bz2
import gzip
import hashlib
import lzma
import os
import shutil
import subprocess
import sys
import zipfile
import zlib

BUF = 1 << 20
# Recompression level: much smaller than gzip -6 at a similar host speed
# with all threads. The board's decompression speed hardly depends on it.
ZSTD_LEVEL = "-10"


class Fail(Exception):
    pass


def sniff(path):
    with open(path, "rb") as f:
        head = f.read(512)
    if head[:2] == b"\x1f\x8b":
        return "gzip"
    if head[:6] == b"\xfd7zXZ\x00":
        return "xz"
    if head[:3] == b"BZh":
        return "bzip2"
    if head[:4] == b"\x28\xb5\x2f\xfd":
        return "zstd"
    if head[:4] == b"PK\x03\x04":
        return "zip"
    # Formats that are not a plain disk image: say what to do instead of
    # writing them to the eMMC as they are.
    if head[:4] == b"\x04\x22\x4d\x18":
        raise Fail("lz4 is not supported: decompress it (lz4 -d) or recompress with zstd, gzip or xz")
    if head[:4] == b"QFI\xfb":
        raise Fail("this is a qcow2 image: convert it first (qemu-img convert -O raw)")
    if head[:4] == b"KDMV":
        raise Fail("this is a VMDK image: convert it first (qemu-img convert -O raw)")
    if head[:4] == b"\xed\x26\xff\x3a":
        raise Fail("this is an Android sparse image: convert it first (simg2img)")
    if head[257:262] == b"ustar":
        raise Fail("this is a tar archive, not a disk image")
    return "raw"


class Digest:
    """Size, CRC32 and MD5 of the raw image, and its first sector."""

    def __init__(self):
        self.size = 0
        self.crc = 0
        self.md5 = hashlib.md5()
        self.head = b""

    def feed(self, data):
        if len(self.head) < 512:
            self.head += data[: 512 - len(self.head)]
        self.size += len(data)
        self.crc = zlib.crc32(data, self.crc)
        self.md5.update(data)


def zstd(args, **kw):
    try:
        return subprocess.Popen(["zstd", "-q"] + args, **kw)
    except FileNotFoundError:
        raise Fail("zstd is missing from the bbb-flasher-server image: rebuild it (docker compose build server)")


def digest_zstd(src, d):
    """Decompress a zstd file only to digest it. This also proves that the
    board's zstd can read it: same CLI, same default memory limit."""
    p = zstd(["-dcf", "--", src], stdout=subprocess.PIPE)
    try:
        while buf := p.stdout.read(BUF):
            d.feed(buf)
    finally:
        p.stdout.close()
        rc = p.wait()
    if rc != 0:
        raise Fail("zstd -d failed (exit %d): truncated or corrupt image?" % rc)


def recompress(reader, out, d):
    p = zstd(["-f", "-T0", ZSTD_LEVEL, "-o", out, "-"], stdin=subprocess.PIPE)
    try:
        while buf := reader.read(BUF):
            d.feed(buf)
            p.stdin.write(buf)
    finally:
        try:
            p.stdin.close()
        except BrokenPipeError:
            pass
        rc = p.wait()
    if rc != 0:
        raise Fail("zstd compression failed (exit %d)" % rc)


def open_zip_member(src):
    z = zipfile.ZipFile(src)
    files = [i for i in z.infolist() if not i.is_dir()]
    if len(files) != 1:
        names = ", ".join(i.filename for i in files[:5]) or "none"
        raise Fail("zip must hold exactly one file, it holds %d (%s)" % (len(files), names))
    print("Member: %s" % files[0].filename, file=sys.stderr)
    return z.open(files[0])


def main():
    if len(sys.argv) != 3:
        print(__doc__.strip().splitlines()[3], file=sys.stderr)
        return 2
    src, out = sys.argv[1:]
    fmt = sniff(src)
    d = Digest()
    if fmt == "zstd":
        digest_zstd(src, d)
        shutil.copyfile(src, out)
        how = "copied"
    else:
        # gzip.open reads every member, so multi-member gzip (pigz) is fine.
        opener = {
            "gzip": gzip.open,
            "xz": lzma.open,
            "bzip2": bz2.open,
            "zip": open_zip_member,
            "raw": lambda p: open(p, "rb"),
        }
        with opener[fmt](src) as r:
            recompress(r, out, d)
        how = "recompressed"

    if d.size == 0:
        raise Fail("image is empty")
    if d.head[510:512] != b"\x55\xaa":
        print("WARNING: no MBR boot signature in the first sector; is this a whole-disk image?",
              file=sys.stderr)

    print(d.size, "%08x" % d.crc, d.md5.hexdigest(), os.path.getsize(out), fmt, how)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Fail, OSError, EOFError, lzma.LZMAError, zlib.error, zipfile.BadZipFile) as e:
        print("prepare-image: %s" % e, file=sys.stderr)
        sys.exit(1)
