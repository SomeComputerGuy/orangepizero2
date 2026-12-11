#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On a shared build host with buildq installed: wait for a build slot, then run inside it.
[ -n "${BUILDQ_IN:-}" ] || ! command -v buildq > /dev/null || exec buildq -n build-media-debs -- "$(readlink -f "$0")" "$@"
# Rebuild Ubuntu's media and GPU packages for arm64 (Orange Pi Zero2 images) with the patches in patches/<source>/:
#   ffmpeg              V4L2 Request API (stateless decoder) hwaccels: Jernej Skrabec's v4l2request-mpeg4 series
#                       (Kwiboo's hwaccels + VC-1 + MPEG-4) 00xx, shared 01xx, ours 02xx
#                       (desktop variant only)
#   mpv                 v4l2request hwdec + DRM PRIME interop; needs our ffmpeg; playback starts its timer at the
#                       second frame when the first comes late, a late frame is dropped by the last vblank;
#                       --mlock keeps the pages mpv used in RAM (desktop variant only)
#   gst-plugins-bad1.0  v4l2codecs/kmssink fixes 00xx (patches/gstreamer) and ours 01xx:
#                       v4l2sljpegdec (cedrus JPEG) and jpegparse sampling-factors caps; 02xx: MPEG-1 D-pictures,
#                       AVS1/AVS+, AVS2, MPEG-4 Part 2, H.263 and Sorenson Spark decoders, their video packet
#                       and GOB positions for cedrus; stateless encoders on single-planar drivers; 03xx: cedrus
#                       AFBC output straight to kmssink, kmssink takes the lowest refresh rate that fits the frame
#                       rate, the picture pool grows on demand (Michael Olbrich's MR !11150), kmssink sets the
#                       plane's YCbCr encoding and range from the caps (every variant)
#   gst-plugins-good1.0 shared 00xx: v4l2transform input colorimetry, souphttpsrc HEAD probe race, no colorimetry
#                       probe for compressed OUTPUT formats, v4l2videoenc/v4l2bufferpool error buffers; ours 01xx:
#                       stateful v4l2jpegdec on cedrus: 1:4:0:0 colorimetry, system memory for an ANY peer,
#                       decode errors reported; jpegdec greyscale with sampling factors above 1; souphttpsrc
#                       wakes every waiter; v4l2object leaves caps it can't change alone
#                       (every variant)
#   gst-plugins-base1.0 urisourcebin (playbin3) reads a local file 10 s ahead of the decoders: SD reads stall
#                       seconds behind writes (every variant)
#   mesa                our Mesa fork for the Mali-G31 (panfrost/panvk/rusticl fixes, patches/mesa/README.md;
#                       every variant)
#   plymouth            upstream 0001: no spin on an incomplete CSI input sequence; 0002 (upstream MR !523):
#                       plymouthd never blocks reading the terminal (boot hang when PID 1 reads or flushes the
#                       console VT's input; server and desktop variants)
#   systemd             upstream backport (v261-stable c930a914f8): PID 1 does not send the ANSI size query to a
#                       virtual console (no reply for it to race other readers of the VT for; every variant)
#   libdrm              0001: the IN_FORMATS iterator tests format bits above 31 with a 64-bit shift (kmssink lost
#                       YUV420_8BIT AFBC on the 43-format DE33 overlay plane); debian 0001: libdrm2 takes the
#                       archive's libdrm-common (every variant)
# A build stamp makes sure an unchanged source is not rebuilt.
# Cross sources (CROSS below) build on amd64 in a persistent
# ~/.local/bin/arm64-chroot (ARM64_CHROOT_ARCH=amd64, arm64 foreign arch,
# dpkg-buildpackage -aarm64): no qemu-user. Others keep the fresh
# mmdebstrap arm64+qemu build. Rootless, no sudo.
# Verify a cross build against qemu-built debs with --verify REFDIR NEWDIR [source...]
# Usage: build-media-debs.sh [--force] [source...]   |   build-media-debs.sh --verify REFDIR NEWDIR [source...]     (default: every source below, in the SOURCES order)
# Output: out/debs-media/*.deb plus a Packages index (a flat apt repository that
#         userpatches/config-opiz2-printserver.conf installs from: every variant takes gst + mesa, the desktop
#         also ffmpeg + mpv). build.sh runs this script before every image build.
#
# patches/<dir>/*.patch are appended to debian/patches/series (upstream code,
# applied by dpkg-source); patches/<dir>/debian/*.patch change the packaging
# itself. <dir> is the source package name, except gstreamer for gst-plugins-bad1.0. The version gets "+opiz2.<rev>", so it sorts above the archive
# version it was built from, and the image pins *+opiz2* versions (etc/apt/preferences.d).
# When Ubuntu updates one of these packages, bump its version below and rebuild.
set -euo pipefail

# --- build recipe begin (this block and the mmdebstrap call below are part of every source's build stamp)
if [ "${1:-}" = --in-chroot ]; then
  # Runs inside the build chroot (as the unshared root user): fetch, patch, build.
  src=$2 ver=$3 rev=$4 jobs=$5 pdir_name=${6:-$2} build=${7:-any} debfrom=${8:-} maint=$9 mode=${10:-qemu} pockets=${11:-}
  export DEBIAN_FRONTEND=noninteractive
  mkdir -p /build/debs && cd /build
  if [ "$mode" = cross ]; then
    # amd64 chroot building arm64: add the foreign arch and its ports pockets
    # (the chroot's own deb-src on archive.ubuntu.com serves apt-get source).
    dpkg --print-foreign-architectures | grep -qx arm64 || dpkg --add-architecture arm64
    : > /etc/apt/sources.list.d/zz-arm64-ports.list
    for pk in stonking $pockets; do
      echo "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports $pk main restricted universe multiverse" >> /etc/apt/sources.list.d/zz-arm64-ports.list   # ports has no amd64 index
      echo "deb-src http://ports.ubuntu.com/ubuntu-ports $pk main restricted universe multiverse" >> /etc/apt/sources.list.d/zz-arm64-ports.list
      echo "deb [arch=amd64] http://archive.ubuntu.com/ubuntu $pk main restricted universe multiverse" >> /etc/apt/sources.list.d/zz-arm64-ports.list   # same pockets for amd64: Multi-Arch:same libs (libc6, zlib1g...) must match versions across arches, else the arm64 updates candidate Breaks-conflicts with the installed amd64 main one
    done
  fi
  apt-get update -q
  if [ -n "$debfrom" ]; then
    # A newer upstream release than the archive's: debian/ comes from the archive source package $debfrom,
    # the source from the tarballs listed in /tmp/opiz2-upstream/MANIFEST ("file directory" per line)
    apt-get source -q --only-source "$src=$debfrom"
    old=$(find . -maxdepth 1 -mindepth 1 -type d -name "${src}-*" | head -1)
    dir=./$src-${ver%%-*}
    mkdir "$dir"
    while read -r tb sub; do
      mkdir -p "$dir/$sub"
      tar -C "$dir/$sub" --strip-components=1 -xf "/tmp/opiz2-upstream/$tb"
    done < /tmp/opiz2-upstream/MANIFEST
    mv "$old/debian" "$dir/"
    rm -rf "$old"
  else
    apt-get source -q --only-source "$src=$ver"
    dir=$(find . -maxdepth 1 -mindepth 1 -type d -name "${src}-*" | head -1)
  fi
  cd "$dir"
  mkdir -p debian/patches; touch debian/patches/series
  for p in /tmp/opiz2-patches/*.patch; do
    [ -e "$p" ] || continue
    cp "$p" "debian/patches/opiz2-$(basename "$p")"
    echo "opiz2-$(basename "$p")" >> debian/patches/series
  done
  for p in /tmp/opiz2-patches/debian/*.patch; do
    [ -e "$p" ] || continue
    patch -p1 --no-backup-if-mismatch < "$p"
  done
  {
    echo "$src ($ver+opiz2.$rev) $(dpkg-parsechangelog -S Distribution); urgency=medium"
    echo
    echo "  * Orange Pi Zero2 (H616) rebuild with the orangepizero2 build's patches/$pdir_name:"
    for p in /tmp/opiz2-patches/*.patch /tmp/opiz2-patches/debian/*.patch; do
      [ -e "$p" ] || continue
      echo "    - $(sed -n 's/^Subject: \(\[PATCH[^]]*\] \)\{0,1\}//p' "$p" | head -1)"
    done
    echo
    echo " -- $maint  $(date -R)"
    echo
    cat debian/changelog
  } > debian/changelog.new
  mv debian/changelog.new debian/changelog
  # any: the arm64 packages (-B); all: an Architecture: all source (-A)
  if [ "$build" = all ]; then bd=--indep-only bt=-A; else bd=--arch-only bt=-B; fi
  if [ "$mode" = cross ]; then
    # apt-get build-dep -a arm64 fails on these controls (unqualified tools
    # like clang/nasm would be installed for arm64 and clash with the native
    # ones, e.g. binutils:arm64 vs binutils:amd64). So: native build-deps for
    # the tools, then the arm64 library deps parsed from debian/control.
    arm64parsed=$(perl -e '
      local $/; open(F, "debian/control") or die; $c = <F>;
      ($para) = split(/\n\n/, $c);
      %f = (); $cur = "";
      for $l (split(/\n/, $para)) { if ($l =~ /^([A-Za-z0-9-]+):\s*(.*)$/) { $cur = $1; $f{$cur} = $2; } elsif ($l =~ /^\s+/ && $cur) { $f{$cur} .= $l; } }
      $bdv = $f{"Build-Depends-Arch"} // $f{"Build-Depends"} // "";
      for $d (split(/,/, $bdv)) {
        $d =~ s/^\s+//; $d =~ s/\s+$//; next unless $d;
        @alt = split(/\|/, $d); $d = $alt[0]; $d =~ s/^\s+//; $d =~ s/\s+$//;
        next if $d =~ /<!nocheck>/;
        $nat = ($d =~ /:native\b/) ? 1 : 0;
        if ($d =~ /\[([^\]]+)\]/) { $a = $1; next if $a !~ /^!/ && $a !~ /(^|\s)(arm64|any|linux-any)(\s|$)/; }
        $d =~ s/:any\b//; $d =~ s/:arm64\b//; $d =~ s/:native\b//; $d =~ s/\s*<[^>]*>//g; $d =~ s/\s*\[[^\]]*\]//; $d =~ s/\s*\([^)]*\)//; $d =~ s/\s+$//;
        next unless $d =~ /^[a-z0-9][a-z0-9+.-]*$/;
        if ($d eq "glslang-dev") { print "A:$d\n"; next; }   # library for the cross link; glslangValidator binary comes from native glslang-tools
        if ($d eq "gobject-introspection") { print "N:$d\nA:$d\n"; next; }   # native g-ir-* binaries + arm64 copy for the cross .pc (Multi-Arch: same, co-installs)
        if ($nat || $d =~ /^(debhelper|dh-sequence-|dpkg-dev|build-essential|meson|ninja-build|pkgconf|pkg-config|gobject-introspection|clang|llvm|nasm|texinfo|cmake|extra-cmake|doxygen|gettext|intltool|gtk-doc|python3-docutils|glslc|glslang-tools|ladspa-sdk|xvfb|xauth|qt6-shader-baker|qtchooser|qmake|qt5-qmake|qt6-qmake|po-debconf|flex|bison|swig|vala|iso-codes|opencv-data|dh-)/) { print "N:$d\n"; }
        else { print "A:$d\n"; }
      }' debian/control 2>/dev/null || true)
    nativedeps=$(echo "$arm64parsed" | sed -n 's/^N://p')
    arm64deps=$(echo "$arm64parsed" | sed -n 's/^A://p')
    echo "cross native tools: $nativedeps"
    triple=$(dpkg-architecture -aarm64 -qDEB_HOST_GNU_TYPE)
    for try in 1 2; do apt-get install -q -y --no-install-recommends build-essential "gcc-$triple" "g++-$triple" $nativedeps && break; echo "WARN native tool install failed (try $try)"; done
    command -v "$triple-gcc" >/dev/null || { echo "cross compiler $triple-gcc missing after install"; exit 1; }
    echo "cross arm64 build-deps: $(echo $arm64deps | wc -w) packages"
    # A native (amd64) copy of a library at a different version blocks the
    # arm64 one (Multi-Arch: same needs one version; e.g. our +opiz2 libav*-dev
    # vs an amd64 one left by an earlier native build-dep install).
    for d in $arm64deps; do
      [ "$(dpkg-query -W -f='${Architecture}' "$d:amd64" 2>/dev/null)" = amd64 ] && apt-get remove -q -y "$d:amd64" || true
    done
    if ! apt-get install -q -y --no-install-recommends $(for d in $arm64deps; do echo "$d:arm64"; done); then
      echo "cross: bulk arm64 dep install failed; upgrading native packages to the pocket versions, then retrying"
      apt-get install -q -y --only-upgrade $(dpkg-query -W -f='${Package}\n' | tr '\n' ' ') || true
      if ! apt-get install -q -y --no-install-recommends $(for d in $arm64deps; do echo "$d:arm64"; done); then
        echo "cross: bulk arm64 dep install failed, retrying per package"
        for d in $arm64deps; do apt-get install -q -y --no-install-recommends "$d:arm64" || echo "WARN arm64 dep failed: $d"; done
      fi
    fi
  else apt-get build-dep -q -y $bd -Pnocheck ./; fi
  # ccache (installed and seeded by the host side, see below): compilers of this
  # name in /usr/lib/ccache come first in PATH. Sources are always unpacked at
  # /build, so hits carry over between runs. Cache size is capped to keep the
  # copy in/out cheap.
  if [ -d /usr/lib/ccache ] && [ -d /build/opiz2-media-ccache ]; then
    export PATH=/usr/lib/ccache:$PATH CCACHE_DIR=/build/opiz2-media-ccache CCACHE_BASEDIR=/build CCACHE_MAXSIZE=3G
  fi
  archarg=; [ "$mode" = cross ] && archarg="-aarm64 -d"   # -d: deps installed above (native tools + arm64 libs); checkbuilddeps would demand e.g. clang:arm64
  DEB_BUILD_OPTIONS="nocheck noautodbgsym parallel=$jobs" \
    dpkg-buildpackage $archarg $bt -us -uc -Pnocheck
  mv ../*.deb /build/debs/
  exit 0
fi
# --- build recipe end

# Drop inherited fds >2 (this script uses none): mmdebstrap hands apt its
# download-status pipe as "cat >&$fd" in the chroot's dash, which rejects
# fd>=10 ("Bad fd number"); buildq's scope payload inherits buildq's lock and
# slot fds (8/9), pushing that pipe to fd>=10. buildq keeps its own copies.
for p in /proc/self/fd/*; do
  n=${p##*/}
  case $n in 0|1|2) ;; *) eval "exec $n>&-" ;; esac
done

[ "$(id -u)" -ne 0 ] || { echo "run as your normal user (rootless build)"; exit 1; }
SELF=$(readlink -f "$0")
TOP=$(cd "$(dirname "$SELF")/.." && pwd)
REPO=${OPIZ2_MEDIA_OUT:-$TOP/out/debs-media}   # scratch override for cross-build testing
WORK=$TOP/build/media
SUITE=stonking
MIRROR=http://ports.ubuntu.com/ubuntu-ports
COMPONENTS="main restricted universe multiverse"
# mmdebstrap's chroot lives in $TMPDIR: the full ffmpeg build needs ~20 GB there. /tmp is a shared tmpfs on
# this host, so default to /var/tmp (disk, world-traversable for the unshared root).
export TMPDIR=${OPIZ2_MEDIA_TMPDIR:-/var/tmp}
JOBS=${MEDIA_JOBS:-${BUILDQ_JOBS:-10}}         # the host is shared; qemu-user runs one CPU per job
MAINT=${OPIZ2_DEB_MAINT:-Orange Pi Zero2 build <opiz2@localhost>}   # changelog entry author, "Name <address>"
# Archive version each patch set was made for, and our revision of it
declare -A VERSION=(
  [ffmpeg]=7:8.1.2-2ubuntu2
  [mpv]=0.41.0-2ubuntu5
  [gst-plugins-bad1.0]=1.28.6-1ubuntu1
  [gst-plugins-good1.0]=1.28.7-1ubuntu0.1
  [gst-plugins-base1.0]=1.28.7-1ubuntu0.2
  [mesa]=26.3.0-0ubuntu1
  [plymouth]=24.004.60+git20250831.4a3c171d-0ubuntu10
  [systemd]=261.3-0ubuntu3
  [libdrm]=2.4.134-3
)
declare -A REV=([ffmpeg]=21 [mpv]=8 [gst-plugins-bad1.0]=13 [gst-plugins-good1.0]=7 [gst-plugins-base1.0]=1 [mesa]=3 [plymouth]=1 [systemd]=1 [libdrm]=1)
# Sources built from a newer upstream release than the archive has: the archive source package whose debian/
# directory is used (patches/<dir>/debian/*.patch adapt it), and the upstream tarballs unpacked in place of its
# source ("file sha256 directory url" per tarball; directory relative to the source tree)
declare -A DEBIAN_FROM=([mesa]=26.2.4-1ubuntu1)
declare -A UPSTREAM=([mesa]="mesa-26.3.0.tar.xz 91d729aa68bb89e4ec857841300bbe922bcb3e52b1f97566ca83930d3b28343a . https://archive.mesa3d.org/mesa-26.3.0.tar.xz
venus-protocol-v1.1.3.tar.gz c5a362ca28e0a35042db1baeadaf9183500b216841e49d72714b80bae50b4445 subprojects/venus-protocol-1.1.3 https://gitlab.freedesktop.org/virgl/venus-protocol/-/archive/v1.1.3/venus-protocol-v1.1.3.tar.gz")
DL=$TOP/build/media-dl         # download cache of the upstream tarballs
declare -A PDIR=([ffmpeg]=ffmpeg [mpv]=mpv [gst-plugins-bad1.0]=gstreamer [gst-plugins-good1.0]=gst-plugins-good1.0 [gst-plugins-base1.0]=gst-plugins-base1.0 [mesa]=mesa [plymouth]=plymouth [systemd]=systemd [libdrm]=libdrm)
# Architecture: all sources (built with -A); the rest build their arm64 packages
declare -A BUILD=()
# Extra archive pockets a source needs (its VERSION is only there, e.g. a security update); they are added to that
# source's build chroot only and are part of its build stamp, so sources without them keep their stamps
declare -A POCKETS=([gst-plugins-good1.0]="$SUITE-updates $SUITE-security" [gst-plugins-base1.0]="$SUITE-updates $SUITE-security")
# Cross build (amd64 arm64-chroot, -aarm64) per source; absent/0 = qemu mmdebstrap.
# Flip a source back to 0 here when --verify shows any diff for it (qemu fallback).
# OPIZ2_MEDIA_CROSS=all|none|<comma list of sources> overrides this table.
declare -A CROSS=([ffmpeg]=1 [mpv]=1 [gst-plugins-bad1.0]=1 [gst-plugins-good1.0]=1 [gst-plugins-base1.0]=1)
CHROOT_TOOL=${OPIZ2_MEDIA_CHROOT_TOOL:-$HOME/.local/bin/arm64-chroot}
mode_of() {
  case "${OPIZ2_MEDIA_CROSS:-}" in
    "") [ "${CROSS[$1]:-0}" = 1 ] && echo cross || echo qemu ;;
    all) echo cross ;;
    none) echo qemu ;;
    *,*) case ",${OPIZ2_MEDIA_CROSS}," in *",$1,"*) echo cross ;; *) echo qemu ;; esac ;;
    *) [ "$OPIZ2_MEDIA_CROSS" = "$1" ] && echo cross || echo qemu ;;
  esac
}

FORCE=0
if [ "${1:-}" = --force ]; then FORCE=1; shift; fi
if [ $# -gt 0 ]; then
  SOURCES=("$@")
else
  SOURCES=(ffmpeg mpv gst-plugins-bad1.0 gst-plugins-good1.0 gst-plugins-base1.0 mesa plymouth systemd libdrm)
fi

# apt cache: apt-cacher-ng on 127.0.0.1:3142 is used if it is listening
# (OPIZ2_APT_PROXY=http://host:port overrides, OPIZ2_APT_PROXY=none disables). Only
# http is proxied; https sources go direct. The option lands in the build chroot's
# /etc/apt/apt.conf.d/99mmdebstrap (the chroot is thrown away).
APT_PROXY=${OPIZ2_APT_PROXY:-}
if [ -z "$APT_PROXY" ] && (exec 3<>/dev/tcp/127.0.0.1/3142) 2>/dev/null; then
  APT_PROXY=http://127.0.0.1:3142
fi
APT_PROXY_OPTS=()
if [ -n "$APT_PROXY" ] && [ "$APT_PROXY" != none ]; then
  APT_PROXY_OPTS=(--aptopt="Acquire::http::Proxy \"$APT_PROXY\"" --aptopt='Acquire::https::Proxy "DIRECT"')
  echo "apt cache: using $APT_PROXY"
else
  echo "apt cache: not used (nothing on 127.0.0.1:3142, or OPIZ2_APT_PROXY=none)"
fi

# ccache for the compiles inside the chroot (OPIZ2_MEDIA_CCACHE=0 disables). The
# cache lives on the host in $CCACHE_HOST and is copied into each build chroot and
# synced back out afterwards (bind mounts aren't permitted in the user namespace).
# The synced-out copy replaces the host cache, so evicted entries don't pile up; a
# failed build doesn't sync its cache back. Only the cache is exchanged: nothing
# of it ends up in the debs.
CCACHE_HOST=$HOME/.cache/opiz2-media-ccache   # basename must stay opiz2-media-ccache
CCACHE_OPTS=() CCACHE_SYNC=()
if [ "${OPIZ2_MEDIA_CCACHE:-1}" != 0 ]; then
  rm -rf "${CCACHE_HOST:?}.new"
  mkdir -p "$CCACHE_HOST"
  CCACHE_OPTS=(--include=ccache
    --customize-hook='mkdir -p "$1/build"'
    --customize-hook="copy-in '$CCACHE_HOST' /build")
  CCACHE_SYNC=(--customize-hook="sync-out /build/opiz2-media-ccache '$CCACHE_HOST.new'")
  echo "ccache: build chroot uses $CCACHE_HOST"
else
  echo "ccache: not used (OPI5_MEDIA_CCACHE=0)"
fi
mkdir -p "$REPO" "$WORK"
# Build stamp: version, revision, every patch file and this script's build recipe (the marked blocks: the in-chroot
# build and the mmdebstrap call). An unchanged source is not rebuilt; comments and the source list elsewhere in
# this script do not count.
stamp_of() {
  { echo "${VERSION[$1]} ${REV[$1]} mode=$(mode_of "$1")${DEBIAN_FROM[$1]:+ ${DEBIAN_FROM[$1]} ${UPSTREAM[$1]}}${POCKETS[$1]:+ pockets ${POCKETS[$1]}}"; sed -n '/^ *# --- build recipe begin/,/^ *# --- build recipe end/p' "$SELF" | sha256sum;
    (cd "$TOP/patches/${PDIR[$1]}" && find . -type f -print0 | sort -z | xargs -0 sha256sum); } | sha256sum | cut -c1-16
}
index_repo() {
  (cd "$REPO" && dpkg-scanpackages --multiversion . /dev/null > Packages 2>/dev/null)
}
# Gate: one deb vs its qemu-built reference (same Package name, any version):
# identical file list, Depends/Pre-Depends/Provides and exported symbols;
# every ELF must be AArch64. Prints PASS/FAIL <pkg>; returns 1 on any diff.
verify_one() {
  local ref=$1 new=$2 pkg fails=0 f a b d1 d2 bad
  pkg=$(dpkg-deb -f "$new" Package) || return 1
  diff <(dpkg-deb --fsys-tarfile "$ref" 2>/dev/null | tar -t 2>/dev/null | sort) \
       <(dpkg-deb --fsys-tarfile "$new" 2>/dev/null | tar -t 2>/dev/null | sort) >/dev/null || { echo "FAIL $pkg file-list"; fails=1; }
  for f in Depends Pre-Depends Provides; do
    a=$(dpkg-deb -f "$ref" $f 2>/dev/null | sed 's/+opiz2\.[0-9][0-9]*/+opiz2.N/g' | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' | sort)
    b=$(dpkg-deb -f "$new" $f 2>/dev/null | sed 's/+opiz2\.[0-9][0-9]*/+opiz2.N/g' | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' | sort)   # normalize our rev: ref may be an older +opiz2.N
    [ "$a" = "$b" ] || { echo "FAIL $pkg $f"; echo "  ref: $a" | head -5; echo "  new: $b" | head -5; fails=1; }
  done
  d1=$(mktemp -d); d2=$(mktemp -d)
  dpkg-deb -x "$ref" "$d1"; dpkg-deb -x "$new" "$d2"
  syms() { (cd "$1" && find . -type f | sort | while read -r x; do
             file "$x" | grep -q ELF && { echo "== $x"; nm -D --defined-only "$x" 2>/dev/null | awk '{print $NF}' | sort -u; }
           done); }
  diff <(syms "$d1") <(syms "$d2") >/dev/null || { echo "FAIL $pkg symbols"; fails=1; }
  bad=$(cd "$d2" && find . -type f | while read -r x; do file "$x"; done | grep ELF | grep -v 'ARM aarch64' || true)
  [ -z "$bad" ] || { echo "FAIL $pkg non-AArch64 ELF: $bad"; fails=1; }
  rm -rf "$d1" "$d2"
  [ $fails = 0 ] && echo "PASS $pkg" || echo "FAIL $pkg (see above)"
  return $fails
}
if [ "${1:-}" = --verify ]; then
  refdir=$2; newdir=$3; shift 3
  vfail=0; vcount=0
  for new in "$newdir"/*.deb; do
    [ -e "$new" ] || continue
    if [ $# -gt 0 ]; then s=$(dpkg-deb -f "$new" Source 2>/dev/null); s=${s%% *}; [ -n "$s" ] || s=$(dpkg-deb -f "$new" Package)
      skip=1; for want in "$@"; do [ "$want" = "$s" ] && skip=0; done; [ $skip = 0 ] || continue; fi
    pkg=$(dpkg-deb -f "$new" Package); ref=$(ls "$refdir/${pkg}_"*_arm64.deb 2>/dev/null | head -1 || true)
    if [ -z "$ref" ]; then echo "FAIL $pkg no reference deb in $refdir"; vfail=1; continue; fi
    vcount=$((vcount+1)); verify_one "$ref" "$new" || vfail=1
  done
  echo "verify: $vcount debs checked, fail=$vfail"
  exit $vfail
fi
index_repo
# apt runs as the unshared root (a subordinate uid), which can't read $HOME, so
# the local repository is served from a world-readable copy
STAGE=$(mktemp -d /tmp/opiz2-media-repo.XXXXXX)   # small; the chroot sees it at the same path
UPSTAGE=$(mktemp -d "${TMPDIR:-/var/tmp}/opiz2-upstream.XXXXXX")   # upstream tarballs (~100 MB for mesa), not on the tmpfs
trap 'rm -rf "$STAGE" "$UPSTAGE"' EXIT
chmod 755 "$STAGE"

for src in "${SOURCES[@]}"; do
  [ -n "${VERSION[$src]:-}" ] || { echo "unknown source package $src"; exit 1; }
  pdir=$TOP/patches/${PDIR[$src]}
  [ -d "$pdir" ] || { echo "missing $pdir"; exit 1; }
  ver=${VERSION[$src]} rev=${REV[$src]}
  st=$(stamp_of "$src")
  if [ "$FORCE" = 0 ] && [ "$(cat "$REPO/.stamp-$src" 2>/dev/null)" = "$st" ] &&
     ls "$REPO"/*_"${ver#*:}+opiz2.${rev}"_*.deb > /dev/null 2>&1; then
    echo "==> $src $ver+opiz2.$rev: up to date (stamp $st), not rebuilt"
    continue
  fi
  # A fresh work directory per run: an interrupted run's mmdebstrap may still finish
  # and sync its debs out later
  w=$(mktemp -d "$WORK/$src.XXXXXX")
  chmod 755 "$w"   # mktemp makes 700: the cross chroot subuid must traverse it for binds
  echo "==> $src $ver+opiz2.$rev (log: $w/build.log)"
  rm -f "$STAGE"/*
  cp "$REPO"/Packages "$STAGE"/
  for d in "$REPO"/*.deb; do if [ -e "$d" ]; then cp "$d" "$STAGE"/; fi; done
  chmod -R a+rX "$STAGE"
  # Upstream tarballs (sha256-checked, cached in $DL), copied into the chroot as /tmp/opiz2-upstream
  rm -rf "$UPSTAGE"; mkdir -p "$UPSTAGE" "$DL"
  if [ -n "${UPSTREAM[$src]:-}" ]; then
    while read -r tb sum sub url; do
      [ -n "$tb" ] || continue
      if ! echo "$sum  $DL/$tb" | sha256sum -c --quiet 2>/dev/null; then
        curl -fsSL -o "$DL/$tb.part" "$url" && mv "$DL/$tb.part" "$DL/$tb"
        echo "$sum  $DL/$tb" | sha256sum -c --quiet || { echo "$tb: sha256 mismatch"; exit 1; }
      fi
      cp "$DL/$tb" "$UPSTAGE/"
      echo "$tb $sub" >> "$UPSTAGE/MANIFEST"
    done <<< "${UPSTREAM[$src]}"
  fi
  chmod -R a+rX "$UPSTAGE"
  EXTRA_APT=()
  for pk in ${POCKETS[$src]:-}; do EXTRA_APT+=("deb $MIRROR $pk $COMPONENTS" "deb-src $MIRROR $pk $COMPONENTS"); done
  # --- build recipe begin
  # The local repository is a file:// mirror, so mpv's build-deps resolve to our
  # libav*-dev rather than Ubuntu's. The outer apt reads it at $STAGE on the host,
  # apt inside the chroot at the same path in the chroot (copy-in; bind mounts
  # aren't permitted in the user namespace).
  mode=$(mode_of "$src")
  t0=$(date +%s)
  if [ "$mode" = cross ]; then
    [ -x "$CHROOT_TOOL" ] || { echo "cross build needs $CHROOT_TOOL (OPIZ2_MEDIA_CHROOT_TOOL)"; exit 1; }
    chroot_name=stonking-amd64-cross-$src
    ARM64_CHROOT_ARCH=amd64 ARM64_CHROOT_MIRROR=http://archive.ubuntu.com/ubuntu \
      "$CHROOT_TOOL" ensure "$chroot_name" --include ccache > "$w/ensure.log" 2>&1 || { echo "$src cross ensure failed; see $w/ensure.log"; tail -20 "$w/ensure.log"; exit 1; }
    mkdir -p "$w/debs"
    RUN_OPTS=(--scratch /build
      --bind "$pdir:/tmp/opiz2-patches"
      --bind "$UPSTAGE:/tmp/opiz2-upstream"
      --bind "$SELF:/tmp/$(basename "$SELF")"
      --local-repo "$STAGE"
      --bind-rw "$w/debs:/build/debs")
    cxcache=
    if [ "${OPIZ2_MEDIA_CCACHE:-1}" != 0 ]; then
      # writable copy of the host cache for the chroot subuid, merged back after
      cxcache=$w/ccache; mkdir -p "$cxcache"; cp -a "$CCACHE_HOST"/. "$cxcache"/ 2>/dev/null || true
      chmod -R a+rwX "$cxcache"; RUN_OPTS+=(--bind-rw "$cxcache:/build/opiz2-media-ccache")
    fi
    "$CHROOT_TOOL" run "${RUN_OPTS[@]}" "$chroot_name" -- /bin/bash "/tmp/$(basename "$SELF")" \
      --in-chroot "$src" "$ver" "$rev" "$JOBS" "${PDIR[$src]}" "${BUILD[$src]:-any}" "${DEBIAN_FROM[$src]:-}" "$MAINT" cross "${POCKETS[$src]:-}" \
      > "$w/build.log" 2>&1 || cxfail=1
    if [ -n "$cxcache" ]; then cp -r "$cxcache"/. "$CCACHE_HOST"/ 2>/dev/null || true; rm -rf "$cxcache"; fi
    [ -z "${cxfail:-}" ] || { echo "$src (cross) failed; see $w/build.log"; tail -30 "$w/build.log"; exit 1; }
  else
  mmdebstrap --mode=unshare --arch=arm64 --variant=buildd \
    --keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg \
    --aptopt='APT::Install-Recommends "false"' \
    --dpkgopt=force-unsafe-io \
    "${APT_PROXY_OPTS[@]}" \
    --include=ca-certificates \
    --setup-hook="mkdir -p \"\$1/tmp\"" \
    --setup-hook="copy-in '$STAGE' /tmp" \
    --customize-hook="copy-in '$pdir' /tmp" \
    --customize-hook="mv \"\$1/tmp/${PDIR[$src]}\" \"\$1/tmp/opiz2-patches\"" \
    --customize-hook="copy-in '$SELF' /tmp" \
    --customize-hook="copy-in '$UPSTAGE' /tmp" \
    --customize-hook="mv \"\$1/tmp/$(basename "$UPSTAGE")\" \"\$1/tmp/opiz2-upstream\"" \
    "${CCACHE_OPTS[@]}" \
    --customize-hook="chroot \"\$1\" /bin/bash /tmp/$(basename "$SELF") --in-chroot '$src' '$ver' '$rev' '$JOBS' '${PDIR[$src]}' '${BUILD[$src]:-any}' '${DEBIAN_FROM[$src]:-}' '$MAINT'" \
    --customize-hook="sync-out /build/debs '$w/debs'" \
    "${CCACHE_SYNC[@]}" \
    "$SUITE" /dev/null \
    "deb $MIRROR $SUITE $COMPONENTS" \
    "deb-src $MIRROR $SUITE $COMPONENTS" \
    "${EXTRA_APT[@]}" \
    "deb [trusted=yes] file://$STAGE ./" \
    > "$w/build.log" 2>&1 || { echo "$src failed; see $w/build.log"; tail -20 "$w/build.log"; exit 1; }
  fi
  echo "    build took $(( $(date +%s) - t0 ))s ($mode)"
  # --- build recipe end
  if [ -d "$CCACHE_HOST.new" ]; then rm -rf "$CCACHE_HOST"; mv "$CCACHE_HOST.new" "$CCACHE_HOST"; fi
  # Replace the previous build of this source in the repository
  for d in "$REPO"/*.deb; do
    [ -e "$d" ] || continue
    s=$(dpkg-deb -f "$d" Source); s=${s%% *}
    [ -n "$s" ] || s=$(dpkg-deb -f "$d" Package)
    if [ "$s" = "$src" ]; then rm -f "$d"; fi
  done
  mv "$w"/debs/*.deb "$REPO/"
  rm -rf "$w"
  chmod 644 "$REPO"/*.deb 2>/dev/null || true   # cross debs are subuid-owned (bind-rw); already 644
  index_repo
  echo "$st" > "$REPO/.stamp-$src"
  ls -1 "$REPO" | grep -c '\.deb$' | xargs echo "    repository now has debs:"
done
echo "Done: $REPO"
