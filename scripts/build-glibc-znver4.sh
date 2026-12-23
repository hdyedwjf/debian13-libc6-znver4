#!/usr/bin/env bash
# Build Debian's glibc binary packages with the compiler targeting AMD Zen 4.
#
# Intended to be run as root inside a Debian trixie (13) container/VM:
#   bash scripts/build-glibc-znver4.sh
#
# Environment overrides:
#   ARCH_FLAGS       default: "-march=znver4 -mtune=znver4 -msahf -mmovbe"
#   VERSION_SUFFIX   default: "+znver4" (empty string keeps the Debian version)
#   GITHUB_WORKSPACE default: current directory

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

WORKDIR="${GITHUB_WORKSPACE:-$(pwd)}"
# -msahf / -mmovbe are already part of znver4; they are listed explicitly
# because glibc's configure detects LAHF/SAHF and MOVBE support by grepping
# `gcc -fverbose-asm` output for -msahf/-mmovbe (or -march=x86-64-vN).
ARCH_FLAGS="${ARCH_FLAGS:--march=znver4 -mtune=znver4 -msahf -mmovbe}"
VERSION_SUFFIX="${VERSION_SUFFIX-+znver4}"
OUTDIR="$WORKDIR/artifacts"

log() { printf '\n==> %s\n' "$*"; }

if [ "$(id -u)" -ne 0 ]; then
  echo "error: this script must run as root (e.g. inside the Debian container)" >&2
  exit 1
fi

cd "$WORKDIR"

# ---------------------------------------------------------------------------
# 1. Dependencies and Debian source package
# ---------------------------------------------------------------------------
log "Enable deb-src and install build dependencies"
if [ -f /etc/apt/sources.list.d/debian.sources ]; then
  if ! grep -qE '^Types:.*deb-src' /etc/apt/sources.list.d/debian.sources; then
    sed -i -E 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/debian.sources
  fi
elif [ -f /etc/apt/sources.list ]; then
  if ! grep -qE '^[[:space:]]*deb-src[[:space:]]' /etc/apt/sources.list; then
    echo 'deb-src http://deb.debian.org/debian trixie main' > /etc/apt/sources.list.d/debian-src.list
  fi
fi

apt-get update
apt-get install -y --no-install-recommends \
  build-essential ca-certificates dpkg-dev fakeroot python3
# Build profile "noudeb" skips installer udebs; biarch (i386/x32) packages are
# enabled so the build-profiles below don't trigger "nobiarch" dependencies.
export DEB_BUILD_PROFILES="noudeb"
apt-get build-dep -y glibc

log "Download and unpack glibc source package"
rm -rf glibc-[0-9]* glibc_*.dsc glibc_*.tar.*
rm -f "$WORKDIR"/*.deb "$WORKDIR"/*.changes "$WORKDIR"/*.buildinfo
apt-get source glibc

SRCDIR="$(find "$WORKDIR" -maxdepth 1 -type d -name 'glibc-[0-9]*' | sort | head -n 1)"
if [ -z "$SRCDIR" ]; then
  echo "error: glibc source directory not found" >&2
  exit 1
fi
echo "Source directory: $SRCDIR"

# ---------------------------------------------------------------------------
# 2. Patch Debian packaging
#    - pass the Zen 4 flags through CC/CXX so configure *and* make see them
#      (same approach Debian uses for architecture-specific flags)
#    - bump the version so the local build is distinguishable
#    - skip locales-all (slow, and it runs freshly built binaries); keep the
#      small C.utf8 locale (needed by libc-bin), generated with the host tool
#    - use the host's iconvconfig/localedef instead of the freshly built
#      ld.so: freshly built binaries may contain Zen 4 instructions that the
#      GitHub-hosted runner CPU does not understand
#    - force glibc into cross-compile mode so its install rules never execute
#      the freshly built target binaries (e.g. built ld.so + iconvconfig)
# ---------------------------------------------------------------------------
log "Patch packaging: CC/CXX flags, version, packaging steps"
ARCH_FLAGS="$ARCH_FLAGS" VERSION_SUFFIX="$VERSION_SUFFIX" python3 - "$SRCDIR" <<'PY'
import os
import re
import sys
from email.utils import formatdate

srcdir = sys.argv[1]
arch_flags = os.environ["ARCH_FLAGS"].split()
suffix = os.environ["VERSION_SUFFIX"]


def edit(relpath, transform):
    path = os.path.join(srcdir, relpath)
    with open(path, encoding="utf-8") as f:
        old = f.read()
    new = transform(old)
    if new == old:
        raise SystemExit(f"error: patch did not change {relpath}")
    with open(path, "w", encoding="utf-8") as f:
        f.write(new)


def add_flags(line):
    missing = [flag for flag in arch_flags if flag not in line.split()]
    return line + (" " + " ".join(missing) if missing else "")


def patch_amd64_mk(text):
    for var in ("CC", "CXX"):
        pattern = re.compile(rf"^({var} = .*)$", re.M)
        match = pattern.search(text)
        if not match:
            raise SystemExit(f"error: {var} assignment not found in debian/sysdeps/amd64.mk")
        text = text[:match.start()] + add_flags(match.group(1)) + text[match.end():]
    return text


def patch_changelog(text):
    if not suffix:
        return text
    match = re.match(r"^glibc \(([^)]+)\) ([^;]+); urgency=(\w+)\n", text)
    if not match:
        raise SystemExit("error: unexpected debian/changelog header")
    version, distribution, urgency = match.groups()
    if version.endswith(suffix):
        return text
    new_version = version + suffix
    date = formatdate(localtime=True)
    entry = (
        f"glibc ({new_version}) {distribution}; urgency={urgency}\n"
        f"\n"
        f"  * Local rebuild for AMD Zen 4 ({' '.join(arch_flags)}).\n"
        f"\n"
        f" -- Zen4 Builder <zen4-builder@localhost>  {date}\n"
        f"\n"
    )
    return entry + text


def patch_rules(text):
    # Do not build locales-all in the libc6 pass.
    text, count = re.subn(
        r"^[ \t]*DEB_ARCH_REGULAR_PACKAGES \+= locales-all[ \t]*\n",
        "",
        text,
        flags=re.M,
    )
    if count != 1:
        raise SystemExit("error: could not remove locales-all from DEB_ARCH_REGULAR_PACKAGES")

    # Do not run the locales-all build target (it executes the freshly built
    # ld.so + localedef, which is unsafe on a non-Zen4 runner). C.utf8 is kept
    # because libc-bin ships it; it is generated with the host localedef.
    pattern = re.compile(
        r"ifeq \(\$\(filter stage1,\$\(DEB_BUILD_PROFILES\)\),\)\n"
        r"build-arch: \$\(stamp\)build_C\.utf8 \\\n"
        r"\t\$\(stamp\)build_locales-all\n"
        r"endif\n"
    )
    text, count = pattern.subn(
        "ifeq ($(filter stage1,$(DEB_BUILD_PROFILES)),)\n"
        "build-arch: $(stamp)build_C.utf8\n"
        "endif\n",
        text,
    )
    if count != 1:
        raise SystemExit("error: could not disable the locales-all build target")

    # Pretend to cross-compile (build triplet != host triplet) so glibc's
    # build/install rules skip every step that would execute the target
    # binaries. Debian's cross-compilation path is designed for this.
    old_build = "configure_build := $(DEB_BUILD_GNU_TYPE)\n"
    new_build = (
        "# Forced by the znver4 rebuild script: skip running target binaries.\n"
        "configure_build := x86_64-dummy-linux-gnu\n"
    )
    if old_build not in text:
        raise SystemExit("error: could not find configure_build in debian/rules")
    return text.replace(old_build, new_build, 1)


def patch_build_mk(text):
    # Use the host's iconvconfig/localedef (same glibc version as the source
    # package in the Debian container) rather than executing the newly built
    # target binaries during installation.
    iconv_pattern = re.compile(
        r"ifeq \(\$\(DEB_BUILD_ARCH\),\$\(DEB_HOST_ARCH\)\)\n"
        r"ICONVCONFIG = .*?\n"
        r"else\n"
        r"ICONVCONFIG = /usr/sbin/iconvconfig\n"
        r"endif\n",
        re.S,
    )
    text, count = iconv_pattern.subn("ICONVCONFIG = /usr/sbin/iconvconfig\n", text, count=1)
    if count != 1:
        raise SystemExit("error: could not patch ICONVCONFIG in debian/rules.d/build.mk")

    localedef_pattern = re.compile(
        r"ifeq \(\$\(DEB_BUILD_ARCH\),\$\(DEB_HOST_ARCH\)\)\n"
        r"LOCALEDEF = .*?\n"
        r"else\n"
        r"LOCALEDEF = .*?\n"
        r"endif\n",
        re.S,
    )
    # No GCONV_PATH: use the host's own gconv modules instead of target ones.
    text, count = localedef_pattern.subn(
        "LOCALEDEF = I18NPATH=$(CURDIR)/localedata \\\n"
        "\t    LC_ALL=C \\\n"
        "\t    localedef --little-endian\n",
        text,
        count=1,
    )
    if count != 1:
        raise SystemExit("error: could not patch LOCALEDEF in debian/rules.d/build.mk")
    return text


edit("debian/sysdeps/amd64.mk", patch_amd64_mk)
edit("debian/rules", patch_rules)
edit("debian/rules.d/build.mk", patch_build_mk)
if suffix:
    edit("debian/changelog", patch_changelog)

print("Packaging patched successfully.")
PY

# ---------------------------------------------------------------------------
# 3. Build all binary packages: amd64 + biarch (i386, x32), no tests
#    (locales-all and the arch:all data packages are not needed to replace
#    libc6 and its dependent packages, so they stay skipped)
# ---------------------------------------------------------------------------
log "Build glibc packages with: $ARCH_FLAGS"
export DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)"
export DEB_BUILD_PROFILES="noudeb"

cd "$SRCDIR"
BUILD_LOG="$WORKDIR/build.log"
if ! dpkg-buildpackage -B -uc -us >"$BUILD_LOG" 2>&1; then
  echo "error: dpkg-buildpackage failed; last 200 lines of $BUILD_LOG:" >&2
  tail -n 200 "$BUILD_LOG" >&2
  exit 1
fi
echo "Full build log saved to $BUILD_LOG"

# Sanity check: make sure the flags and cross-compile mode really took effect
# for every pass (main amd64, i386 multilib, x32 multilib).
log "Verify build configuration"
for spec in "amd64:amd64-libc" "i386:amd64-i386" "x32:amd64-x32"; do
  pass="${spec%%:*}"
  dir="${spec#*:}"
  CONFIG_MAKE="build-tree/${dir}/config.make"
  CONFIG_H="build-tree/${dir}/config.h"
  echo "--- $pass ($dir)"
  grep -m1 '^CC = ' "$CONFIG_MAKE"
  grep -m1 '^cross-compiling = ' "$CONFIG_MAKE"
  grep -m1 'MINIMUM_X86_ISA_LEVEL' "$CONFIG_H"
  if ! grep -q '^CC = .*znver4' "$CONFIG_MAKE"; then
    echo "error: -march=znver4 was not propagated to the $pass pass" >&2
    exit 1
  fi
  if ! grep -q '^cross-compiling = yes' "$CONFIG_MAKE"; then
    echo "error: $pass pass was not configured in cross-compile mode" >&2
    exit 1
  fi
  if ! grep -q '^#define MINIMUM_X86_ISA_LEVEL 4$' "$CONFIG_H"; then
    echo "error: $pass pass was not built for x86-64 ISA level 4" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# 4. Collect artifacts
# ---------------------------------------------------------------------------
cd "$WORKDIR"
rm -rf "$OUTDIR"
mkdir -p "$OUTDIR"
shopt -s nullglob
debs=( "$WORKDIR"/*.deb )
if [ "${#debs[@]}" -eq 0 ]; then
  echo "error: no .deb files were produced" >&2
  exit 1
fi
mv "${debs[@]}" "$OUTDIR"/
chmod -R a+rX "$OUTDIR"

log "Built packages"
ls -lh "$OUTDIR"
