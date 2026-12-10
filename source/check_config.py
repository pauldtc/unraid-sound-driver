#!/usr/bin/env python3
"""Check that adding the sound options left the rest of Unraid's kernel config alone.

usage: check_config.py STOCK_CONFIG NEW_CONFIG FRAGMENT KERNEL_SOURCE C_REFS_OUT

Fails if
  - an option outside sound/ changed, other than n -> m (a new module that is
    shipped too); anything else would no longer match the stock kernel image,
  - a changed sound option is tested in a header outside the sound tree.
C files outside the sound tree that test a changed sound option are written to
C_REFS_OUT; compile.sh fails after the build if any of them was compiled.
Warns about options from the fragment that did not end up as requested.
"""
import os
import re
import sys

# Derived from the compiler and binutils, not chosen: they may differ if the
# toolchain is not exactly Unraid's (build.sh --allow-gcc-mismatch).
TOOLCHAIN = re.compile(
    r"^(CC_|GCC_|CLANG_|AS_|LD_|LLD_|RUSTC_|RUST_|BINDGEN_|PAHOLE_|TOOLS_SUPPORT_|"
    r"ARCH_HAS_CC_|ARCH_SUPPORTS_.*_CC|HAVE_.*CC)"
)
# Directories whose code only ends up in sound modules.
SOUND_DIRS = ("sound/", "include/sound/", "include/uapi/sound/")


def read_config(path):
    values = {}
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"^CONFIG_(\w+)=(.*)$", line)
        if m:
            values[m.group(1)] = m.group(2)
            continue
        m = re.match(r"^# CONFIG_(\w+) is not set", line)
        if m:
            values[m.group(1)] = "n"
    return values


def sound_symbols(ksrc):
    names = set()
    for root, _, files in os.walk(os.path.join(ksrc, "sound")):
        for f in files:
            if f.startswith("Kconfig"):
                for line in open(os.path.join(root, f), encoding="utf-8", errors="replace"):
                    m = re.match(r"\s*(?:menu)?config\s+(\w+)", line)
                    if m:
                        names.add(m.group(1))
    return names


def used_outside_sound(ksrc, symbols):
    """Map symbol -> files outside the sound tree that test CONFIG_<symbol>."""
    if not symbols:
        return {}
    pattern = re.compile(r"CONFIG_(" + "|".join(sorted(symbols)) + r")\b")
    hits = {}
    for top in ("arch", "block", "crypto", "drivers", "fs", "include", "init", "io_uring",
                "ipc", "kernel", "lib", "mm", "net", "security", "virt"):
        for root, _, files in os.walk(os.path.join(ksrc, top)):
            rel_root = os.path.relpath(root, ksrc).replace(os.sep, "/") + "/"
            if rel_root.startswith(SOUND_DIRS) or rel_root.startswith("include/generated/"):
                continue
            for f in files:
                if not (f.endswith((".c", ".h")) or f in ("Makefile", "Kbuild")):
                    continue
                path = os.path.join(root, f)
                try:
                    text = open(path, encoding="utf-8", errors="replace").read()
                except OSError:
                    continue
                for m in set(pattern.findall(text)):
                    hits.setdefault(m, []).append(rel_root + f)
    return hits


def main():
    stock_path, new_path, fragment_path, ksrc, c_refs_out = sys.argv[1:6]
    stock, new, fragment = read_config(stock_path), read_config(new_path), read_config(fragment_path)
    sound = sound_symbols(ksrc)

    bad, toolchain, new_modules, sound_changed = [], [], [], []
    for sym in sorted(set(stock) | set(new)):
        old, cur = stock.get(sym, "n"), new.get(sym, "n")
        if old == cur:
            continue
        if sym in sound:
            sound_changed.append(sym)
        elif TOOLCHAIN.match(sym):
            toolchain.append(f"{sym}: {old} -> {cur}")
        elif old == "n" and cur == "m":
            new_modules.append(sym)
        else:
            bad.append(f"CONFIG_{sym}: {old} -> {cur}")

    print(f"{len(sound_changed)} sound options changed")
    for line in toolchain:
        print(f"WARNING: toolchain option changed: {line}")
    for sym in new_modules:
        print(f"WARNING: new module outside sound/, it is shipped too: CONFIG_{sym}=m")

    not_applied = [f"CONFIG_{s}={v} (got {new.get(s, 'n')})"
                   for s, v in fragment.items() if new.get(s, "n") != v]
    for line in not_applied:
        print(f"WARNING: not applied, check its dependencies: {line}")

    failed = False
    if bad:
        failed = True
        print("\nOptions outside sound/ changed; remove the sound options that select them:")
        for line in bad:
            print(f"  {line}")

    outside = used_outside_sound(ksrc, set(sound_changed))
    c_refs, other_refs = set(), []
    for sym, files in sorted(outside.items()):
        for f in files:
            if f.endswith(".c"):
                c_refs.add(f)
            elif f.endswith(".h"):
                other_refs.append(f"CONFIG_{sym}: {f}")
            else:
                print(f"WARNING: CONFIG_{sym} is used in {f}, any module it adds is shipped too")
    with open(c_refs_out, "w") as out:
        out.writelines(f + "\n" for f in sorted(c_refs))
    if c_refs:
        print(f"{len(c_refs)} C files outside sound/ test changed sound options; checked after the build")
    if other_refs:
        failed = True
        print("\nChanged sound options are tested in headers outside the sound tree:")
        for line in other_refs:
            print(f"  {line}")

    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
