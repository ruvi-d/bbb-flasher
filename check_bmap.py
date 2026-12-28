#!/usr/bin/env python3
"""Checks a raw disk image against its bmap, and prints what the flash script
needs to know about both. Run by dhcp-tftp/stage-inner.sh, in the toolbox
container.

Usage: zstd -dcq <image> | check_bmap.py <bmap>

Prints one <key>=<value> per line:
  size    of the raw image, in bytes
  crc32   of the raw image; it names the staged files
  mbr     1 if the first sector has an MBR boot signature, or 0
  block   the bmap's block size, in bytes
  blocks  the number of blocks in the image
  mapped  the number of those that the bmap maps
  md5     of the mapped blocks, which the board checks after writing
  ranges  the ranges of mapped blocks, as <first block>:<count>, space-separated

The board zeroes the blocks that aren't mapped and never compares them with
the image, so this checks that they are zeros. If they aren't, or if bmaptool
would refuse the bmap, it prints only bad=<reason>, and still exits with
0. It does so only once it has read all of the image, so that zstd gets to
report a corrupt image as such.
"""
import hashlib, re, sys, zlib
import xml.etree.ElementTree as ET

def load_bmap(path):
    raw = open(path, "rb").read()
    xml = ET.fromstring(raw)
    text = lambda tag: xml.find(tag).text.strip()
    if xml.get("version") != "2.0":
        raise ValueError("format version %s, not 2.0" % xml.get("version"))
    want = text("BmapFileChecksum")
    zeroed = raw.replace(want.encode(), b"0" * len(want), 1)
    if hashlib.new(text("ChecksumType"), zeroed).hexdigest() != want:
        raise ValueError("its own checksum is wrong")
    size, block, blocks = int(text("ImageSize")), int(text("BlockSize")), int(text("BlocksCount"))
    ranges, end = [], 0
    for r in xml.find("BlockMap").findall("Range"):
        first, last = re.fullmatch(r"(\d+)(?:\s*-\s*(\d+))?", r.text.strip()).groups()
        first, last = int(first), int(last or first)
        if not end <= first <= last < blocks:
            raise ValueError("bad or unsorted range %d-%d" % (first, last))
        ranges.append((first, last - first + 1))
        end = last + 1
    if block < 512 or block % 512 or blocks != -(-size // block):
        raise ValueError("inconsistent sizes")
    if not ranges or sum(n for _, n in ranges) != int(text("MappedBlocksCount")):
        raise ValueError("wrong number of mapped blocks")
    return size, block, blocks, ranges

size = crc = 0
mapped_md5 = hashlib.md5()
mbr = b""

def read(n):
    "Yields the next n bytes of the image, or fewer at its end."
    global size, crc, mbr
    while n > 0 and (buf := sys.stdin.buffer.read(min(n, 1 << 20))):
        if size < 512:
            mbr = (mbr + buf)[:512]
        size += len(buf)
        crc = zlib.crc32(buf, crc)
        n -= len(buf)
        yield buf

bmap, problem = None, ""
try:
    bmap = load_bmap(sys.argv[1])
except Exception as e:
    problem = "it is not a valid bmap (%s)" % e
if bmap:
    bmap_size, block, blocks, ranges = bmap
    for first, n in ranges + [(blocks, 0)]:
        for buf in read(first * block - size):
            if buf.count(0) != len(buf):
                problem = "blocks that it leaves out are not zeros"
        for buf in read(n * block):
            mapped_md5.update(buf)
for buf in read(1 << 62):
    pass
if bmap:
    if size != bmap_size:
        problem = "it is for an image of %d bytes, not %d" % (bmap_size, size)
    # The board reads whole blocks.
    if sum(ranges[-1]) == blocks:
        mapped_md5.update(bytes(blocks * block - size if size < blocks * block else 0))
if problem:
    print("bad=%s" % problem)
else:
    print("size=%d" % size)
    print("crc32=%08x" % crc)
    print("mbr=%d" % (mbr[510:512] == b"\x55\xaa"))
    print("block=%d" % block)
    print("blocks=%d" % blocks)
    print("mapped=%d" % sum(n for _, n in ranges))
    print("md5=%s" % mapped_md5.hexdigest())
    print("ranges=%s" % " ".join("%d:%d" % r for r in ranges))
