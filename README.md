# Unraid Sound Driver plugin

Sound drivers and ALSA tools for Unraid. This is a continuation of
[ich777's plugin](https://github.com/ich777/unraid-sound-driver), whose
repository is archived; its last package was built for kernel 6.18.45.

Please use the issue tracker here on GitHub to report issues.

## How it works

`sound-driver.plg` downloads the package for the running kernel from this
repository's GitHub release tagged with `uname -r` (e.g. `6.18.64-Unraid`),
installs it and restores the mixer settings. The package contains:

- the kernel sound modules: Unraid's own sound modules rebuilt together with
  the extra drivers, so they replace the stock ones (the plugin unloads the
  stock modules first);
- `alsa-utils` (alsactl, aplay, amixer, speaker-test, ...) and the
  `/usr/share/alsa` configuration, built for the `libasound` that Unraid ships.
  Unraid's `libasound` itself is left alone because QEMU uses it.

There is one package per kernel, so every Unraid release with a new kernel
needs a new build.

## Building a package

Requires Docker (Docker Desktop works, from Git Bash too).

```sh
source/build.sh 7.4.1              # download Unraid 7.4.1 and build for its kernel
source/build.sh --boot /boot       # on an Unraid server: build for the release on the flash drive
source/build.sh 7.4.1 --config-only   # only check the kernel config
```

The result lands in `build-output/`: `sound-<date>-<kernel>-1.txz` and its
`.md5`. Publish both as assets of a GitHub release tagged with the kernel
version (`6.18.64-Unraid`).

What the build does (`source/compile.sh`):

1. Takes the kernel config, Unraid's patches and `System.map` from the release
   (`/usr/src/linux-<kernel>` inside `bzmodules`) and the stock modules from
   `bzroot`.
2. Builds that kernel from kernel.org sources with the same GCC (the container
   image, `gcc:16.2.0` for Unraid 7.4.1; the build stops and names the right
   image if it differs).
3. Adds `source/sound.config` and checks that nothing outside the sound
   subsystem changes, that the built kernel exports the same symbols as
   Unraid's, that every module in `source/expected-modules.txt` was built and
   that all modules resolve against the stock kernel.
4. Builds `alsa-lib` (for its configuration only) and `alsa-utils` matching the
   `libasound` version in the release (`alsamixer` is linked against an ncurses
   built like Unraid's), then loads every binary with Unraid's own dynamic
   loader and libraries to make sure they run there.

Versions are taken from the release; override them with `ALSA_LIB_VERSION`,
`ALSA_UTILS_VERSION` or `NCURSES_VERSION` in the environment if a matching
source release doesn't exist. Downloads and the compiled kernel tree are cached
in the Docker volume `unraid-sound-build`, so a rebuild with only
`sound.config` changes is quick; `docker volume rm unraid-sound-build` frees
the space.

### For a new Unraid release

`source/build.sh <version>`. If the kernel series changed, the config check may
report options that no longer apply, or modules from `expected-modules.txt`
may be missing (drivers get renamed or split); update `sound.config` and
`expected-modules.txt` then. If Unraid switched compilers, the build stops and
names the `--gcc-image` to use. Unraid 6.x releases use a different image
layout and are not supported.

## Other files

- `source/makepkg-unraid.sh` packs the plugin's web page
  (`packages/sound-driver-<version>.txz`) on an Unraid server.
