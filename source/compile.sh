#!/bin/bash
# Builds the Sound Driver package (kernel sound modules + ALSA userspace) for one
# Unraid release. Runs as root inside a gcc:<version> container: use build.sh.
#
# Unraid 7.x layout this relies on:
#   bzroot     cpio (microcode + compressed rootfs), holds /lib/modules/<uname>
#   bzmodules  squashfs mounted as /usr, holds /usr/src/linux-<uname> with the
#              kernel config, Unraid's patches, the md driver and System.map
set -euo pipefail
trap 'echo "ERROR: \"$BASH_COMMAND\" failed with exit code $? (compile.sh line $LINENO)" >&2' ERR

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="/build"
OUT="/out"
UNRAID_VERSION=""
BOOT_DIR=""
JOBS="$(nproc)"
CONFIG_ONLY=0
ALLOW_GCC_MISMATCH=0
OUT_OWNER=""

usage() {
  cat <<EOF
Usage: compile.sh (--unraid VERSION | --boot DIR) [options]

  --unraid VERSION      download that Unraid release (e.g. 7.4.1)
  --boot DIR            use bzroot and bzmodules from DIR (e.g. an Unraid flash drive)
  --jobs N              parallel build jobs (default: $(nproc))
  --work DIR            cache and build directory (default: /build)
  --out DIR             where the package is written (default: /out)
  --config-only         stop after the kernel config checks
  --allow-gcc-mismatch  build even if GCC differs from the one Unraid used
  --chown UID:GID       hand the output files to this owner
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --unraid) UNRAID_VERSION="$2"; shift 2 ;;
    --boot) BOOT_DIR="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --config-only) CONFIG_ONLY=1; shift ;;
    --allow-gcc-mismatch) ALLOW_GCC_MISMATCH=1; shift ;;
    --chown) OUT_OWNER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
  esac
done
if [ -z "$UNRAID_VERSION" ] && [ -z "$BOOT_DIR" ]; then usage >&2; exit 1; fi

log() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

CACHE="$WORK/cache"
IMG="$WORK/unraid"
mkdir -p "$CACHE" "$OUT"

# ---------------------------------------------------------------- toolchain
log "Installing build dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  bc bison flex libelf-dev libssl-dev cpio xz-utils zstd squashfs-tools \
  kmod python3 unzip jq curl ca-certificates patch perl file binutils pkg-config >/dev/null

# ----------------------------------------------------------- Unraid images
rm -rf "$IMG"
mkdir -p "$IMG/root" "$IMG/usr"
if [ -n "$BOOT_DIR" ]; then
  log "Using Unraid images from $BOOT_DIR"
  for f in bzroot bzmodules; do
    [ -f "$BOOT_DIR/$f" ] || die "$BOOT_DIR/$f not found"
    cp "$BOOT_DIR/$f" "$IMG/"
    [ -f "$BOOT_DIR/$f.sha256" ] && cp "$BOOT_DIR/$f.sha256" "$IMG/"
  done
else
  ZIP="$CACHE/unRAIDServer-$UNRAID_VERSION-x86_64.zip"
  if [ ! -s "$ZIP" ]; then
    log "Downloading Unraid $UNRAID_VERSION"
    URL="$(curl -fsSL https://releases.unraid.net/usb-creator \
      | jq -r --arg n "Unraid $UNRAID_VERSION" '.os_list[] | select(.name == $n) | .url' | head -1)"
    [ -n "$URL" ] && [ "$URL" != "null" ] || die "Unraid $UNRAID_VERSION is not listed on releases.unraid.net"
    curl -fL --retry 3 -o "$ZIP.part" "$URL"
    mv "$ZIP.part" "$ZIP"
  fi
  unzip -o -q "$ZIP" bzroot bzroot.sha256 bzmodules bzmodules.sha256 -d "$IMG"
fi
for f in bzroot bzmodules; do
  if [ -f "$IMG/$f.sha256" ]; then
    [ "$(sha256sum < "$IMG/$f" | cut -c1-64)" = "$(cut -c1-64 "$IMG/$f.sha256")" ] \
      || die "$f does not match $f.sha256"
  else
    warn "no $f.sha256, skipping checksum"
  fi
done

log "Extracting bzroot (stock modules) and bzmodules (/usr: kernel source, libraries)"
# bzroot starts with an uncompressed microcode cpio, followed by the compressed rootfs.
if [ "$(head -c 6 "$IMG/bzroot")" = "070701" ]; then
  BLOCKS="$(cpio -ivt -H newc < "$IMG/bzroot" 2>&1 >/dev/null | awk '/blocks?$/ {n = $1} END {print n}')"
  dd if="$IMG/bzroot" of="$IMG/rootfs.z" bs=512 skip="$BLOCKS" status=none
else
  cp "$IMG/bzroot" "$IMG/rootfs.z"
fi
case "$(head -c 4 "$IMG/rootfs.z" | od -An -tx1 | tr -d ' \n')" in
  28b52ffd) zstd -dc "$IMG/rootfs.z" > "$IMG/rootfs.cpio" ;;
  fd377a58) xz -dc "$IMG/rootfs.z" > "$IMG/rootfs.cpio" ;;
  1f8b*) gzip -dc "$IMG/rootfs.z" > "$IMG/rootfs.cpio" ;;
  *) die "unknown bzroot compression" ;;
esac
# The rootfs is several concatenated cpio archives; extract_cpio.py reads all of them.
python3 "$SRC/extract_cpio.py" "$IMG/rootfs.cpio" "$IMG/root" lib/modules/ lib64/ etc/unraid-version var/log/packages var/lib/pkgtools/packages/
rm -f "$IMG/rootfs.z" "$IMG/rootfs.cpio"
# /usr/src for the kernel, /usr/lib64 to check the ALSA tools against Unraid's libraries
unsquashfs -q -n -d "$IMG/usr" "$IMG/bzmodules" 'src/*' 'lib64/*.so*' >/dev/null

STOCK_SRC="$(ls -d "$IMG"/usr/src/linux-*-Unraid 2>/dev/null | head -1)"
[ -n "$STOCK_SRC" ] || die "no /usr/src/linux-*-Unraid in bzmodules"
UNAME="${STOCK_SRC##*/linux-}"
KV="${UNAME%%-*}"
STOCK_MODS="$IMG/root/lib/modules/$UNAME"
[ -d "$STOCK_MODS/kernel" ] || die "bzroot has no /lib/modules/$UNAME"
echo "Unraid $(cut -d'"' -f2 "$IMG/root/etc/unraid-version"), kernel $UNAME"

STOCK_GCC="$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"/\1/p' "$STOCK_SRC/config")"
OUR_GCC="$(gcc --version | head -1)"
echo "Unraid kernel compiler: $STOCK_GCC"
echo "Container compiler:     $OUR_GCC"
if [ "${STOCK_GCC##* }" != "${OUR_GCC##* }" ]; then
  MSG="GCC ${OUR_GCC##* } differs from ${STOCK_GCC##* }, which built the Unraid kernel. Rerun build.sh with --gcc-image gcc:${STOCK_GCC##* }"
  if [ "$ALLOW_GCC_MISMATCH" = 1 ]; then warn "$MSG"; else die "$MSG"; fi
fi

# ----------------------------------------------------------- kernel source
TARBALL="$CACHE/linux-$KV.tar.xz"
if [ ! -s "$TARBALL" ]; then
  log "Downloading Linux $KV"
  curl -fL --retry 3 -o "$TARBALL.part" "https://cdn.kernel.org/pub/linux/kernel/v${KV%%.*}.x/linux-$KV.tar.xz"
  mv "$TARBALL.part" "$TARBALL"
fi
curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v${KV%%.*}.x/sha256sums.asc" > "$CACHE/sha256sums.asc"
EXPECTED="$(awk -v f="linux-$KV.tar.xz" '$2 == f {print $1}' "$CACHE/sha256sums.asc")"
[ -n "$EXPECTED" ] || die "linux-$KV.tar.xz is not listed in kernel.org sha256sums.asc"
[ "$(sha256sum < "$TARBALL" | cut -c1-64)" = "$EXPECTED" ] || { rm -f "$TARBALL"; die "linux-$KV.tar.xz checksum mismatch, removed it, rerun"; }

KSRC="$WORK/linux-$UNAME"
# A tree prepared from the same sources, patches and compiler is reused, so a
# rerun only rebuilds what the config change affects.
kernel_inputs() {
  echo "linux-$KV.tar.xz $EXPECTED"
  gcc --version | head -1
  (cd "$STOCK_SRC" && find . -type f ! -name System.map -exec sha256sum {} + | LC_ALL=C sort)
}
INPUTS="$(kernel_inputs | sha256sum | cut -c1-64)"
if [ -f "$KSRC/.sound-driver-inputs" ] && [ "$(cat "$KSRC/.sound-driver-inputs")" = "$INPUTS" ]; then
  log "Reusing the kernel tree from an earlier run (same sources, patches and compiler)"
else
  log "Preparing Linux $UNAME with Unraid's patches"
  rm -rf "$KSRC"
  tar -C "$WORK" -xf "$TARBALL"
  mv "$WORK/linux-$KV" "$KSRC"
  cp -a "$STOCK_SRC/drivers/." "$KSRC/drivers/"
  for p in "$STOCK_SRC"/*.patch; do
    echo "applying ${p##*/}"
    patch -d "$KSRC" -p1 --batch --forward --no-backup-if-mismatch < "$p" >/dev/null \
      || die "patch ${p##*/} failed"
  done
  echo "$INPUTS" > "$KSRC/.sound-driver-inputs"
fi

# ------------------------------------------------------------ kernel config
log "Configuring kernel: stock Unraid config + source/sound.config"
cd "$KSRC"
cp "$STOCK_SRC/config" .config
cp "$STOCK_SRC/config" "$WORK/config.stock"
scripts/kconfig/merge_config.sh -m -O . .config "$SRC/sound.config" > "$WORK/merge_config.log"
make -s LOCALVERSION= olddefconfig
cp .config "$WORK/config.new"

# Everything outside the sound subsystem must stay exactly as Unraid built it,
# otherwise the modules would not match the stock kernel image they load into.
python3 "$SRC/check_config.py" "$WORK/config.stock" "$WORK/config.new" "$SRC/sound.config" "$KSRC" \
  "$WORK/outside-c-refs.txt" || die "kernel config check failed (see above)"

RELEASE="$(make -s LOCALVERSION= kernelrelease)"
[ "$RELEASE" = "$UNAME" ] || die "kernel release is $RELEASE, expected $UNAME"

if [ "$CONFIG_ONLY" = 1 ]; then
  log "Config checks passed (--config-only, stopping here)"
  exit 0
fi

# ---------------------------------------------------------------- build
log "Building kernel and modules with $JOBS jobs (this takes a while)"
make -j"$JOBS" LOCALVERSION= > "$WORK/kernel-build.log" 2>&1 \
  || { tail -50 "$WORK/kernel-build.log"; die "kernel build failed, full log in $WORK/kernel-build.log"; }

log "Comparing the built kernel with Unraid's System.map"
# Same config + same compiler must give the same global kernel symbols.
diff <(awk '$2 ~ /^[A-Z]$/ {print $2, $3}' "$STOCK_SRC/System.map" | sort -u) \
     <(awk '$2 ~ /^[A-Z]$/ {print $2, $3}' System.map | sort -u) > "$WORK/system-map.diff" || true
if [ -s "$WORK/system-map.diff" ]; then
  head -40 "$WORK/system-map.diff"
  die "built kernel exports different symbols than Unraid's kernel ($(grep -c '^[<>]' "$WORK/system-map.diff") lines differ, see $WORK/system-map.diff)"
fi
echo "global symbols identical"

# C files outside sound/ that test a changed sound option must not have been
# compiled, or they would differ from the stock objects (see check_config.py).
COMPILED_REFS=""
while read -r f; do
  [ -n "$f" ] && [ -f "${f%.c}.o" ] && COMPILED_REFS="$COMPILED_REFS $f"
done < "$WORK/outside-c-refs.txt"
[ -z "$COMPILED_REFS" ] || die "code outside sound/ was built with changed sound options:$COMPILED_REFS"

STAGE="$WORK/stage"
rm -rf "$STAGE"
make -s LOCALVERSION= INSTALL_MOD_PATH="$STAGE" INSTALL_MOD_STRIP=1 modules_install > /dev/null
OUR_MODS="$STAGE/lib/modules/$UNAME"

SAMPLE=""
while read -r m; do
  if [ -f "$STOCK_MODS/$m" ]; then SAMPLE="$m"; break; fi
done < <(cd "$OUR_MODS" && find kernel -name '*.ko*' | sort)
[ -n "$SAMPLE" ] || die "no module was built that Unraid also ships, can't compare vermagic"
STOCK_MAGIC="$(modinfo -F vermagic "$STOCK_MODS/$SAMPLE")"
OUR_MAGIC="$(modinfo -F vermagic "$OUR_MODS/$SAMPLE")"
[ "$STOCK_MAGIC" = "$OUR_MAGIC" ] || die "vermagic '$OUR_MAGIC' does not match Unraid's '$STOCK_MAGIC'"
echo "vermagic matches: $OUR_MAGIC"

# ---------------------------------------------------------- pick modules
log "Selecting modules for the package"
PKG="$WORK/pkg"
rm -rf "$PKG"
mkdir -p "$PKG"
(cd "$STOCK_MODS" && find kernel $([ -d extra ] && echo extra) -name '*.ko*' | sort) > "$WORK/stock-modules.txt"
(cd "$OUR_MODS" && find kernel -name '*.ko*' | sort) > "$WORK/our-modules.txt"

# The whole sound tree is replaced: stock sound modules are rebuilt with the
# extra options, so all of them have to come from this build.
MISSING_STOCK="$(grep '^kernel/sound/' "$WORK/stock-modules.txt" | comm -23 - "$WORK/our-modules.txt")"
[ -z "$MISSING_STOCK" ] || die "these stock sound modules were not rebuilt: $MISSING_STOCK"
# Stock modules outside sound/ that depend on a sound module would load against
# the replaced ones, so they have to be rebuilt and shipped too.
DEPENDENTS="$(awk -F: '$1 !~ /^kernel\/sound\// && $2 ~ /kernel\/sound\// {print $1}' "$STOCK_MODS/modules.dep" | sort)"
NEW_OTHER="$(grep -v '^kernel/sound/' "$WORK/our-modules.txt" | comm -23 - "$WORK/stock-modules.txt" || true)"
[ -z "$NEW_OTHER" ] || warn "new modules outside sound/ are shipped too: $NEW_OTHER"
{
  grep '^kernel/sound/' "$WORK/our-modules.txt"
  printf '%s\n' $DEPENDENTS $NEW_OTHER
} | sort -u | grep -v '^$' > "$WORK/pkg-modules.txt"
while read -r m; do
  [ -f "$OUR_MODS/$m" ] || die "$m was not built"
  install -D -m 644 "$OUR_MODS/$m" "$PKG/lib/modules/$UNAME/$m"
done < "$WORK/pkg-modules.txt"
echo "$(wc -l < "$WORK/pkg-modules.txt") modules ($(grep -c '^kernel/sound/' "$WORK/stock-modules.txt") replace stock ones)"

sed -E 's#^kernel/##; s#\.ko(\.[a-z]+)?$##' "$WORK/pkg-modules.txt" | sort > "$WORK/pkg-modules.short"
MISSING_EXPECTED="$(grep -v -e '^#' -e '^$' "$SRC/expected-modules.txt" | sort | comm -23 - "$WORK/pkg-modules.short")"
[ -z "$MISSING_EXPECTED" ] || die "modules listed in expected-modules.txt were not built:
$MISSING_EXPECTED"

log "Checking that every module resolves against the stock kernel"
TESTROOT="$WORK/depmod-test"
rm -rf "$TESTROOT"
mkdir -p "$TESTROOT/lib/modules"
cp -a "$STOCK_MODS" "$TESTROOT/lib/modules/"
rm -rf "$TESTROOT/lib/modules/$UNAME/kernel/sound"
cp -a "$PKG/lib/modules/$UNAME/." "$TESTROOT/lib/modules/$UNAME/"
depmod -b "$TESTROOT" -e -F "$STOCK_SRC/System.map" "$UNAME" 2> "$WORK/depmod.log" || true
if grep -q 'unknown symbol' "$WORK/depmod.log"; then
  grep 'unknown symbol' "$WORK/depmod.log" | head -20
  die "modules need symbols the stock kernel doesn't have"
fi
echo "all symbols resolve"

# ------------------------------------------------------------- ALSA userspace
# Unraid ships libasound (QEMU links it) but no ALSA tools and no
# /usr/share/alsa config, so build alsa-utils and the config for that version
# and leave Unraid's own libasound in place.
STOCK_ALSA="$(strings "$IMG/usr/lib64/libasound.so.2.0.0" 2>/dev/null | grep -m1 -E '^1\.[0-9]+\.[0-9]+(\.[0-9]+)?$' || true)"
[ -n "$STOCK_ALSA" ] || die "can't find Unraid's libasound version"
ALSA_LIB_VERSION="${ALSA_LIB_VERSION:-$STOCK_ALSA}"
ALSA_UTILS_VERSION="${ALSA_UTILS_VERSION:-$(echo "$ALSA_LIB_VERSION" | cut -d. -f1-3)}"
# alsamixer is linked against an ncurses built like Unraid's (no versioned
# symbols); Debian's would add symbol versions Unraid's libraries don't define.
NCURSES_VERSION="${NCURSES_VERSION:-$(ls "$IMG/root/var/lib/pkgtools/packages" | sed -n 's/^ncurses-\([0-9.]*\)-.*/\1/p' | head -1)}"
[ -n "$NCURSES_VERSION" ] || die "can't find Unraid's ncurses version, set NCURSES_VERSION"
log "Building alsa-lib $ALSA_LIB_VERSION config and alsa-utils $ALSA_UTILS_VERSION (Unraid has libasound $STOCK_ALSA, ncurses $NCURSES_VERSION)"
fetch() { # fetch URL FILE
  if [ ! -s "$CACHE/$2" ]; then
    curl -fsSL --retry 3 -o "$CACHE/$2.part" "$1" || die "can't download $1"
    mv "$CACHE/$2.part" "$CACHE/$2"
  fi
  echo "$2 sha256 $(sha256sum < "$CACHE/$2" | cut -c1-64)"
}
fetch "https://www.alsa-project.org/files/pub/lib/alsa-lib-$ALSA_LIB_VERSION.tar.bz2" "alsa-lib-$ALSA_LIB_VERSION.tar.bz2"
fetch "https://www.alsa-project.org/files/pub/utils/alsa-utils-$ALSA_UTILS_VERSION.tar.bz2" "alsa-utils-$ALSA_UTILS_VERSION.tar.bz2"
fetch "https://ftp.gnu.org/gnu/ncurses/ncurses-$NCURSES_VERSION.tar.gz" "ncurses-$NCURSES_VERSION.tar.gz"
ALSA_BUILD="$WORK/alsa"
ALSA_DEV="$WORK/alsa-dev"
ALSA_PKG="$WORK/alsa-pkg"
NC_DEV="$WORK/ncurses-dev"
rm -rf "$ALSA_BUILD" "$ALSA_DEV" "$ALSA_PKG" "$NC_DEV"
mkdir -p "$ALSA_BUILD"
tar -C "$ALSA_BUILD" -xjf "$CACHE/alsa-lib-$ALSA_LIB_VERSION.tar.bz2"
tar -C "$ALSA_BUILD" -xjf "$CACHE/alsa-utils-$ALSA_UTILS_VERSION.tar.bz2"
tar -C "$ALSA_BUILD" -xzf "$CACHE/ncurses-$NCURSES_VERSION.tar.gz"
(
  cd "$ALSA_BUILD/ncurses-$NCURSES_VERSION"
  ./configure --prefix=/usr --libdir=/usr/lib64 --with-shared --without-normal \
    --without-debug --without-cxx --without-cxx-binding --without-ada --without-tests \
    --without-progs --without-manpages --enable-widec --with-termlib=tinfo \
    --without-versioned-syms --disable-pc-files > "$WORK/ncurses.log" 2>&1
  make -j"$JOBS" >> "$WORK/ncurses.log" 2>&1
  make DESTDIR="$NC_DEV" install >> "$WORK/ncurses.log" 2>&1
) || die "ncurses build failed, see $WORK/ncurses.log"
(
  cd "$ALSA_BUILD/alsa-lib-$ALSA_LIB_VERSION"
  ./configure --prefix=/usr --libdir=/usr/lib64 --sysconfdir=/etc \
    --disable-static --disable-python --disable-topology --without-debug > "$WORK/alsa-lib.log" 2>&1
  make -j"$JOBS" >> "$WORK/alsa-lib.log" 2>&1
  make DESTDIR="$ALSA_DEV" install >> "$WORK/alsa-lib.log" 2>&1
  # libtool would follow the .la files to /usr/lib64, where nothing is installed
  find "$ALSA_DEV" -name '*.la' -delete
) || die "alsa-lib build failed, see $WORK/alsa-lib.log"
(
  cd "$ALSA_BUILD/alsa-utils-$ALSA_UTILS_VERSION"
  CPPFLAGS="-I$NC_DEV/usr/include/ncursesw -I$NC_DEV/usr/include" \
  LDFLAGS="-L$NC_DEV/usr/lib64 -Wl,-rpath-link,$NC_DEV/usr/lib64" \
  ./configure --prefix=/usr --libdir=/usr/lib64 --sysconfdir=/etc --with-curses=ncursesw \
    --with-alsa-prefix="$ALSA_DEV/usr/lib64" --with-alsa-inc-prefix="$ALSA_DEV/usr/include" \
    --with-udev-rules-dir=/lib/udev/rules.d --with-systemdsystemunitdir=no \
    --with-asound-state-dir=/var/lib/alsa \
    --disable-xmlto --disable-rst2man --disable-bat --disable-nls > "$WORK/alsa-utils.log" 2>&1
  make -j"$JOBS" >> "$WORK/alsa-utils.log" 2>&1
  make DESTDIR="$ALSA_PKG" install >> "$WORK/alsa-utils.log" 2>&1
) || die "alsa-utils build failed, see $WORK/alsa-utils.log"

# alsa-lib: only its config and mixer plugins; Unraid already has the library.
mkdir -p "$PKG/usr/share" "$PKG/usr/lib64"
cp -a "$ALSA_DEV/usr/share/alsa" "$PKG/usr/share/"
[ -d "$ALSA_DEV/usr/lib64/alsa-lib" ] && cp -a "$ALSA_DEV/usr/lib64/alsa-lib" "$PKG/usr/lib64/"
find "$PKG/usr/lib64" -name '*.la' -delete
# alsa-utils: tools, alsactl init data, test sounds and the restore udev rule.
for d in usr/bin usr/sbin usr/share/alsa usr/share/sounds lib/udev; do
  [ -d "$ALSA_PKG/$d" ] && mkdir -p "$PKG/$d" && cp -a "$ALSA_PKG/$d/." "$PKG/$d/"
done
mkdir -p "$PKG/var/lib/alsa"
find "$PKG/usr/bin" "$PKG/usr/sbin" "$PKG/usr/lib64" -type f -exec sh -c 'file -b "$1" | grep -q ELF && strip --strip-unneeded "$1"' _ {} \;

log "Checking that the ALSA tools load with Unraid's libraries"
python3 "$SRC/check_libs.py" "$PKG" "$IMG/root" "$IMG/usr" \
  || die "ALSA tools don't load with Unraid's libraries"

# --------------------------------------------------------------- package
log "Creating package"
mkdir -p "$PKG/install"
cat > "$PKG/install/slack-desc" <<EOF
       |-----handy-ruler------------------------------------------------------|
sound: sound drivers
sound:
sound: Sound drivers and ALSA tools for Unraid
sound:
sound: Kernel modules for Linux $UNAME
sound: alsa-utils $ALSA_UTILS_VERSION, alsa-lib $ALSA_LIB_VERSION configuration
sound:
EOF
find "$PKG" -type d -exec chmod 755 {} +
PKGNAME="sound-$(date +%Y%m%d)-$UNAME-1.txz"
(cd "$PKG" && tar --owner=0 --group=0 --numeric-owner -cf - . | xz -9 -T0 > "$OUT/$PKGNAME")
md5sum "$OUT/$PKGNAME" | awk '{print $1}' > "$OUT/$PKGNAME.md5"
cp "$WORK/pkg-modules.txt" "$OUT/$PKGNAME.modules.txt"
[ -z "$OUT_OWNER" ] || chown "$OUT_OWNER" "$OUT/$PKGNAME" "$OUT/$PKGNAME.md5" "$OUT/$PKGNAME.modules.txt"

log "Done"
ls -la "$OUT/$PKGNAME" "$OUT/$PKGNAME.md5"
cat <<EOF

Publish it as a GitHub release tagged '$UNAME' in the plugin's repository,
with both files as assets:
  $PKGNAME
  $PKGNAME.md5
EOF
