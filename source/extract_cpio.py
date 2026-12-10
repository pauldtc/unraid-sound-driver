#!/usr/bin/env python3
"""Extract paths from a file of concatenated newc cpio archives.

Unraid's rootfs is several cpio archives back to back; GNU cpio stops at the
first TRAILER!!!, so this walks all of them.

usage: extract_cpio.py ARCHIVE DEST PREFIX...
"""
import os
import stat
import sys


def main():
    archive, dest, prefixes = sys.argv[1], sys.argv[2], sys.argv[3:]
    data = open(archive, "rb").read()
    pos, count = 0, 0
    links = {}  # inode -> earlier names of a hard-linked file (newc stores its data last)

    def wanted(name):
        return any(name == p.rstrip("/") or name.startswith(p) for p in prefixes)

    while pos < len(data):
        if data[pos:pos + 6] not in (b"070701", b"070702"):
            pos += 1  # zero padding between archives
            continue
        fields = [int(data[pos + 6 + i * 8:pos + 14 + i * 8], 16) for i in range(13)]
        ino, mode, nlink, filesize, namesize = fields[0], fields[1], fields[4], fields[6], fields[11]
        name = data[pos + 110:pos + 110 + namesize - 1].decode()
        pos = (pos + 110 + namesize + 3) & ~3
        body = data[pos:pos + filesize]
        pos = (pos + filesize + 3) & ~3
        if name.startswith("./"):
            name = name[2:]
        name = name.lstrip("/")
        if name == "TRAILER!!!":
            links.clear()  # inode numbers start over in the next archive
            continue
        if not name or not wanted(name):
            continue
        target = os.path.join(dest, name)
        if stat.S_ISDIR(mode):
            os.makedirs(target, exist_ok=True)
            os.chmod(target, stat.S_IMODE(mode))
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        if os.path.lexists(target):
            os.remove(target)
        if stat.S_ISLNK(mode):
            os.symlink(body.decode(), target)
        elif stat.S_ISREG(mode):
            with open(target, "wb") as f:
                f.write(body)
            os.chmod(target, stat.S_IMODE(mode))
            if nlink > 1:
                if filesize == 0:
                    links.setdefault(ino, []).append(target)
                else:
                    for other in links.pop(ino, []):
                        os.remove(other)
                        os.link(target, other)
        count += 1
    print(f"extracted {count} entries")


if __name__ == "__main__":
    main()
