#!/usr/bin/env python3
"""Turn a disk image into what netflash writes, and work out how to verify it.

Usage: prepare-image.py <image> <out.gz> <verify.cmd>

<image> may be raw, or compressed with gzip, xz, bzip2 or zstd, or a zip
holding exactly one file; the format is told by its magic bytes, not its
name. U-Boot's gzwrite takes a single gzip member, so a single-member gzip
is copied as is and anything else is recompressed into one.

Writes <out.gz>, and <verify.cmd>: the U-Boot lines that read the eMMC back
in parts of CHUNK bytes and check each part's CRC32 (netflash.cmd.in has
them at @VERIFY@). Prints one line:

    <raw-bytes> <crc32> <gz-bytes> <parts> <format> <copied|recompressed>

Errors go to stderr with exit status 1. Run by stage.sh inside the
bbb-flasher-server image.
"""
import bz2
import gzip
import lzma
import os
import subprocess
import sys
import zipfile
import zlib

# Read-back size for the verify. A multiple of 512 that fits in RAM at
# ${loadaddr} (0x82000000) below the relocated U-Boot.
CHUNK = 256 << 20
# The compressed image is fetched whole to ${loadaddr} before gzwrite.
GZ_MAX = 400 << 20
BUF = 1 << 20


class Fail(Exception):
    pass


def mib(n):
    return "%.1f MiB" % (n / (1 << 20))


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
        raise Fail("lz4 is not supported: decompress it (lz4 -d) or recompress with gzip or xz")
    if head[:4] == b"QFI\xfb":
        raise Fail("this is a qcow2 image: convert it first (qemu-img convert -O raw)")
    if head[:4] == b"KDMV":
        raise Fail("this is a VMDK image: convert it first (qemu-img convert -O raw)")
    if head[:4] == b"\xed\x26\xff\x3a":
        raise Fail("this is an Android sparse image: convert it first (simg2img)")
    if head[257:262] == b"ustar":
        raise Fail("this is a tar archive, not a disk image")
    return "raw"


class Verify:
    """CRC32 of the whole raw image and of each CHUNK-sized part of it."""

    def __init__(self):
        self.size = 0
        self.crc = 0
        self.head = b""
        self.parts = []
        self._crc = 0
        self._len = 0

    def feed(self, data):
        if len(self.head) < 512:
            self.head += data[: 512 - len(self.head)]
        self.size += len(data)
        self.crc = zlib.crc32(data, self.crc)
        mv = memoryview(data)
        while mv:
            n = min(len(mv), CHUNK - self._len)
            self._crc = zlib.crc32(mv[:n], self._crc)
            self._len += n
            mv = mv[n:]
            if self._len == CHUNK:
                self.close()

    def close(self):
        if self._len:
            self.parts.append((self._len, self._crc))
        self._crc = self._len = 0

    def lines(self):
        out, off = [], 0
        for length, crc in self.parts:
            out.append(
                'if test "${nf_ok}" = 1; then '
                "mmc read ${loadaddr} %x %x && crc32 -v ${loadaddr} %x %08x || setenv nf_ok 0; fi"
                % (off // 512, (length + 511) // 512, length, crc)
            )
            off += length
        return out


def copy_gzip(src, out, v):
    """Copy a gzip file unchanged, feeding its contents to v.

    Returns False if it is not exactly one member with nothing after it:
    the caller then recompresses it."""
    d = zlib.decompressobj(16 + zlib.MAX_WBITS)
    single = True
    with open(src, "rb") as f, open(out, "wb") as o:
        while buf := f.read(BUF):
            o.write(buf)
            if d.eof:
                single = False
                continue
            data = buf
            while True:
                chunk = d.decompress(data, BUF)
                v.feed(chunk)
                data = d.unconsumed_tail
                if d.eof or (not data and len(chunk) < BUF):
                    break
            if d.eof and d.unused_data:
                single = False
    if not d.eof:
        raise Fail("gzip stream is truncated or corrupt")
    return single


def recompress(reader, out, v):
    with open(out, "wb") as o:
        with gzip.GzipFile(filename="", mode="wb", fileobj=o, compresslevel=6, mtime=0) as g:
            while buf := reader.read(BUF):
                v.feed(buf)
                g.write(buf)
                if o.tell() > GZ_MAX:
                    raise Fail(
                        "compressed image passed %s after %s of raw data; netflash fetches it "
                        "whole into RAM and takes at most %s" % (mib(GZ_MAX), mib(v.size), mib(GZ_MAX))
                    )


def open_zip_member(src):
    z = zipfile.ZipFile(src)
    files = [i for i in z.infolist() if not i.is_dir()]
    if len(files) != 1:
        names = ", ".join(i.filename for i in files[:5]) or "none"
        raise Fail("zip must hold exactly one file, it holds %d (%s)" % (len(files), names))
    print("Member: %s" % files[0].filename, file=sys.stderr)
    return z.open(files[0])


def recompress_zstd(src, out, v):
    try:
        p = subprocess.Popen(["zstd", "-dcq", "--", src], stdout=subprocess.PIPE)
    except FileNotFoundError:
        raise Fail("zstd is missing from the bbb-flasher-server image: rebuild it (docker compose build server)")
    try:
        recompress(p.stdout, out, v)
    finally:
        p.stdout.close()
        rc = p.wait()
    if rc != 0:
        raise Fail("zstd -d failed (exit %d)" % rc)


def main():
    if len(sys.argv) != 4:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    src, out, verify = sys.argv[1:]
    fmt = sniff(src)
    v = Verify()
    how = "recompressed"
    if fmt == "gzip":
        if os.path.getsize(src) > GZ_MAX:
            raise Fail(
                "compressed image is %s; netflash fetches it whole into RAM and takes at most %s"
                % (mib(os.path.getsize(src)), mib(GZ_MAX))
            )
        if copy_gzip(src, out, v):
            how = "copied"
        else:
            print("Several gzip members (or trailing data): recompressing as one", file=sys.stderr)
            v = Verify()
            with gzip.open(src, "rb") as r:
                recompress(r, out, v)
    elif fmt == "zstd":
        recompress_zstd(src, out, v)
    else:
        opener = {"xz": lzma.open, "bzip2": bz2.open, "zip": open_zip_member, "raw": lambda p: open(p, "rb")}
        with opener[fmt](src) as r:
            recompress(r, out, v)
    v.close()

    if v.size == 0:
        raise Fail("image is empty")
    gz = os.path.getsize(out)
    if gz > GZ_MAX:
        raise Fail("compressed image is %s; netflash takes at most %s" % (mib(gz), mib(GZ_MAX)))
    if v.head[510:512] != b"\x55\xaa":
        print("WARNING: no MBR boot signature in the first sector; is this a whole-disk image?",
              file=sys.stderr)

    with open(verify, "w") as f:
        f.write("\n".join(v.lines()) + "\n")
    print(v.size, "%08x" % v.crc, gz, len(v.parts), fmt, how)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Fail, OSError, EOFError, lzma.LZMAError, zlib.error, zipfile.BadZipFile) as e:
        print("prepare-image: %s" % e, file=sys.stderr)
        sys.exit(1)
