#!/usr/bin/env python3
"""Check that the package's programs load with Unraid's own libraries.

usage: check_libs.py PKG_DIR STOCK_ROOT STOCK_USR

STOCK_ROOT holds Unraid's /lib64 (from bzroot), STOCK_USR its /usr/lib64
(from bzmodules). Every ELF file in the package is resolved with Unraid's own
dynamic loader (ld.so --list, which loads but doesn't run it), so a missing
library, a missing symbol version or a too new glibc all show up.
"""
import os
import re
import subprocess
import sys


def main():
    pkg, stock_root, stock_usr = (os.path.abspath(p) for p in sys.argv[1:4])
    loader = os.path.join(stock_root, "lib64/ld-linux-x86-64.so.2")
    if not os.path.exists(loader):
        sys.exit(f"Unraid's dynamic loader not found at {loader}")
    lib_dirs = [os.path.join(pkg, "usr/lib64"), os.path.join(stock_root, "lib64"),
                os.path.join(stock_usr, "lib64")]
    allowed = (pkg + "/", stock_root + "/", stock_usr + "/")

    elves = []
    for root, _, files in os.walk(pkg):
        for f in files:
            path = os.path.join(root, f)
            if os.path.islink(path) or not os.path.isfile(path):
                continue
            with open(path, "rb") as fh:
                if fh.read(4) == b"\x7fELF":
                    elves.append(path)

    failed = False
    for path in sorted(elves):
        rel = os.path.relpath(path, pkg)
        run = subprocess.run([loader, "--library-path", ":".join(lib_dirs), "--list", path],
                             capture_output=True, text=True)
        out = run.stdout + run.stderr
        problems = [line.strip() for line in out.splitlines() if "not found" in line]
        # Anything resolved outside Unraid's libraries came from the build container.
        for lib, target in re.findall(r"^\s*(\S+) => (/\S+)", out, re.M):
            if not os.path.realpath(target).startswith(allowed) and not target.startswith(allowed):
                problems.append(f"{lib} only found in the build container ({target})")
        if run.returncode != 0 and not problems:
            problems.append(out.strip() or f"loader exit code {run.returncode}")
        for p in problems:
            print(f"{rel}: {p}")
            failed = True
    print(f"checked {len(elves)} binaries with Unraid's loader and libraries")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
