# remorix-firmware

Generate local, independent, empty Debian packages on the **running iOS device**.
This is the refurbished and improved implementation of `/usr/libexec/firmware` which commonly used by graphic APT frontends like Cydia and Zebra.

## Build and stage

Use an iPhoneOS SDK with Clang and GNU make. Both targets build arm64 code.
The package architecture selects the bootstrap layout and deployment floor.

| DEB_HOST_ARCH | Minimum iOS | Command |
| --- | --- | --- |
| `iphoneos-arm` (default) | 12.0 (backport welcomed) | `/usr/libexec/remorix-firmware` |
| `iphoneos-arm64` | 15.0 | `/var/jb/usr/libexec/remorix-firmware` |

For a new bootstrap without a generator, `make install` stages the command
(0755) and its [manual page](remorix-firmware.8) (0644) under `DESTDIR`.
Use the Debian package below to replace an installed generator (you should not actually do `make install` to your managed rootfs if you aims to be a good repo maintainer, see packaging section below).

```sh
make CC=clang SDKROOT="$SDKROOT" DEB_HOST_ARCH=iphoneos-arm64
make DEB_HOST_ARCH=iphoneos-arm64 DESTDIR="$stage" install
```

Full discovery needs runtime
access to MobileGestalt, including any protected keys permitted by that system.

## Package the generator

Use a new absolute staging path, the same build settings, and a Debian version.

```sh
make CC=clang SDKROOT="$SDKROOT" DEB_HOST_ARCH=iphoneos-arm64 \
    VERSION="$version" DESTDIR="$package_stage" stage-deb
# Sign the command and all three native DEBIAN executables for the target.
dpkg-deb --root-owner-group --build "$package_stage" "$output_deb"
```

The [binary package](packaging/control.in) provides and conflicts with
`firmware-generator` so only one participating implementation can be installed
([Debian Policy §7.5](https://www.debian.org/doc/debian-policy/ch-relationships.html#virtual-packages-provides)).
Legacy packages bundle unrelated tools, so the [native dpkg hooks](packaging/divert.c)
redirect only the generator entry points. They require dpkg 1.21.0 or later
and never generate capabilities. Only the device supplies the versioned
`firmware` package. Installing the generator does not satisfy this dependency.

## Run

Invoke the program by its full path. On a rootless installation, use
`/var/jb/usr/libexec/remorix-firmware` in the examples below.

```sh
/usr/libexec/remorix-firmware --firmware-only
/usr/libexec/remorix-firmware --firmware-only --apply "$token"
```

Omit `--firmware-only` for full discovery. The short path reads the product
version without loading MobileGestalt or collecting CPU, kernel or model facts.
The full path adds `cy+os.iphoneos`, hardware CPU names at version 0, model,
Darwin kernel, CoreFoundation, and all discoverable gestalt keys. iPads get `gsc.ipad` and `gsc.wildcat`. On rooted arm64, both
`armv7` and `Allow32BitApps` must affirm support to add `cy+cpu.arm`.

| Package | Name |
| --- | --- |
| `firmware` | iOS Firmware |
| `cy+os.iphoneos` | iOS Platform |
| `cy+kernel.darwin` | Darwin Kernel |
| `cy+lib.corefoundation` | Core Foundation |
| `cy+cpu.arm` | 32-bit ARM Support |
| `cy+cpu.arm64` | arm64 CPU Architecture |
| `cy+cpu.<subtype>` | `<subtype> CPU Subtype`, such as `arm64e CPU Subtype` |
| `cy+model.<family>` | iPhone Model, iPad Model, iPod touch Model or `<family> Model` with the original family spelling |

Each MobileGestalt package uses the exact query key as its display name. For example,
`gsc.allow32-bit-apps` has `Name: Allow32BitApps`.
Normalization affects only the package identifier.

The generator and the local packages omit `Multi-Arch`. The generator's
paths and hooks depend on the target architecture. Within each bootstrap,
dpkg treats `Architecture: all` capability packages as native for ordinary
dependencies. Marking them `foreign` would also satisfy unqualified
dependencies from other architectures in that database. The supported
layouts do not require that behavior.

Tools come from the running bootstrap, even for a private installation root.
Set `DPKG_BINDIR` and `DPKG_CONFIGDIR` at build time if the suite or its
compiled-in configuration directory differs. Use matching dpkg, dpkg-query
and dpkg-deb. Keep the database, tools and configuration trusted. Child
processes get explicit paths and a fresh environment. The command rejects
invoke hooks, force options and other unrecognized dpkg configuration. It
defers triggers to avoid processing unrelated pending work.

## Switch generators

Check the active bootstrap before switching. Paths below omit its prefix.

| Package | Entry point and caller |
| --- | --- |
| Classic `cydia` (Bingner 1.1.41) | The launch daemon runs [startup](https://github.com/Torrekie/Cydia/blob/8c346d337c4b10013d1c81c39e4f3d526e9d3049/Library/startup#L5-L9), which calls `usr/libexec/cydia/firmware.sh`. |
| [Zebra](https://github.com/zbrateam/Zebra/blob/e2f3c2725db8f98989ffd892c5913a58fb34fa70/control#L1-L5) | The app depends on `firmware`. The [standalone generator](https://github.com/zbrateam/Firmware/blob/c6c0485c8f575a1e470767e3cb29fdf8e2de0e5e/Makefile#L30-L39) ships separately. |
| [Procursus darwintools 1.6](https://github.com/ProcursusTeam/Procursus/blob/b6185221bf1ce3dda8b4baeee61e75e3f7c7d399/makefiles/darwintools.mk#L5-L30) | Bootstrap preparation calls `usr/libexec/firmware`. The post-install script queues `usr/libexec/firmware-wrapper`. |

1. Stop running generators and queued jobs. Some replace status directly
   and ignore the frontend lock. Check the current bootstrap's diversions
   and links. Review any custom callers before changing packages.
2. Install and configure the built Debian package through the package
   manager. This selects the generator without changing capability records.
   Never unpack the staging tree directly over a running system.
3. Run `/usr/libexec/remorix-firmware --migrate`. Review the target, takeovers,
   downgrades, removals and retained rows. Confirm with
   `/usr/libexec/remorix-firmware --migrate --apply "$token"` using identical options.
   The parent creates `lock-frontend` if needed and holds its fcntl lock
   while repeating discovery, comparing the SHA-256 review token, running
   dpkg and checking results.
4. Preview again without `--migrate`. Inspect remaining providers with
   `dpkg-query --admindir="$db" --status PACKAGE`. Resolve conflicting
   generators, package states or dependent packages through their maintainers
   or package manager before reviewing another switch.

### Entry points and removal

The package uses `dpkg-divert --rename` to preserve other packages' copies
of `usr/libexec/firmware`, `usr/libexec/firmware.sh` and
`usr/libexec/cydia/firmware.sh` with the suffix `.remorix-distrib`.
All three names lead to `usr/libexec/remorix-firmware`. The Procursus wrapper
can keep calling `firmware`. Legacy calls without arguments only print a
review notice. Do not schedule or run diverted originals.

Bingner `darwintools` 1.1-1 and
[Procursus 1.4](https://github.com/ProcursusTeam/Procursus/blob/e5085520f621466914ed496949efc84b402737c9/build_info/darwintools.preinst#L7-L19)
can already divert Cydia's script to `firmware.sh.distrib`. The hooks keep
that diversion and its link to `../firmware.sh` or `../firmware`, redirecting
the destination instead. Other diversions require manual review. A file
trigger rechecks Cydia's entry point after package changes. Apply refuses
conflicting providers or inconsistent links. Finish pending configuration
and triggers before retrying.

Removing the tool restores only its own diversions. Old callers may resume
writing immediately. Stop them before removal and review ownership with
the next generator. Removal does not reverse capability changes.

## Source notes

- The key inventory adapts Zebra Team's [MobileGestalt.m](https://github.com/zbrateam/Firmware/blob/c6c0485c8f575a1e470767e3cb29fdf8e2de0e5e/src/MobileGestalt.m)
  into a static array. See [COPYING](COPYING) for the upstream GNU GPL v3.
  [Procursus darwintools](https://github.com/ProcursusTeam/Procursus/blob/b6185221bf1ce3dda8b4baeee61e75e3f7c7d399/makefiles/darwintools.mk)
  pins that revision and supplies its own maintainer.
- Compatibility references include Torrekie's [Cydia collector](https://github.com/Torrekie/Cydia/blob/6c300e3e1282dde1865ede4d9639bd6da5255297/firmware-discovery.mm)
  and Library/firmware.sh (modified work copyright 2026 Torrekie,
  GPL-3.0-or-later). Historical templates were checked at 8c346d3,
  cfe1070, 21bc889, f7849e0, 50ed40e and 6c300e3.
