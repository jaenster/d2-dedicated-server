#!/bin/sh
# The 1.14d game data gs-redivivus's tests mount at /data, made from the published minimal set:
#
#   tools/redivivus-testdata.sh <out-dir>
#
# The minimal set is the three archives a server reads, cut down by tools/mpqmin, which recompresses
# the members it keeps with zlib. libredivivus_server cannot read those (its data load halts at
# "line 1002"), so d2data.mpq and d2exp.mpq are repacked with `mpqmin --pkware`, which keeps every
# member and implodes it the way the retail archives are. Patch_D2.mpq was never rebuilt and goes
# in as it is. Names are lower-cased: Linux is case-sensitive and the library asks for patch_d2.mpq.
#
# Needs zig (0.16). StormLib comes from Homebrew on macOS (brew install stormlib); elsewhere it is
# built here from its v9.30 release (cmake and a C++ compiler), because the distribution packages
# are not usable for writing: Ubuntu 24.04's StormLib 9.22 aborts in SFileAddFile on an assertion
# about its own hash state.
set -eu
out=${1:?usage: tools/redivivus-testdata.sh <out-dir>}
url=${D2_MINIMAL_WINDOWS_URL:-https://files.typeguru.nl/diablo/minimal/114d/windows/d2-1.14d-minimal-windows.tgz}
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

if [ -d /opt/homebrew/opt/stormlib ]; then
  libdir=/opt/homebrew/opt/stormlib/lib
else
  curl -fsSL --retry 5 --retry-all-errors https://github.com/ladislav-zezula/StormLib/archive/refs/tags/v9.30.tar.gz \
    | tar -xz -C "$work"
  cmake -S "$work/StormLib-9.30" -B "$work/stormlib-build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON >/dev/null
  cmake --build "$work/stormlib-build" -j4 >/dev/null
  libdir=$work/stormlib-build
fi
sl="-L$libdir"
# shellcheck disable=SC2086  # $sl is deliberately several words or none
zig build-exe "$root/tools/mpqmin/mpqmin.zig" -O ReleaseSafe -lc -lstorm -lz -lbz2 $sl \
  -femit-bin="$work/mpqmin" --cache-dir "$work/cache"

curl -fsSL --retry 5 --retry-all-errors "$url" | tar -xz -C "$work"
mkdir -p "$out"
for name in d2data d2exp; do
  src=$(find "$work" -maxdepth 1 -iname "$name.mpq" | head -n1)
  [ -n "$src" ] || { echo "redivivus-testdata: no $name.mpq in $url" >&2; exit 1; }
  LD_LIBRARY_PATH=$libdir DYLD_LIBRARY_PATH=$libdir "$work/mpqmin" --pkware "$src" "$out/$name.mpq"
done
patch=$(find "$work" -maxdepth 1 -iname patch_d2.mpq | head -n1)
[ -n "$patch" ] || { echo "redivivus-testdata: no Patch_D2.mpq in $url" >&2; exit 1; }
cp "$patch" "$out/patch_d2.mpq"
ls -l "$out"
