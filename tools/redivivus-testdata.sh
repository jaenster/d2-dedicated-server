#!/bin/sh
# The 1.14d game data gs-redivivus's tests mount at /data, taken from the published minimal set:
#
#   tools/redivivus-testdata.sh <out-dir>
#
# The minimal set is the three archives a server reads, cut down by tools/mpqmin, which recompresses
# the members it keeps with zlib. The library reads those as published since redivivus 7184713
# (Storm passed zlib's init the wrong z_stream size on 64-bit targets). Names are lower-cased:
# Linux is case-sensitive and the library asks for patch_d2.mpq.
set -eu
out=${1:?usage: tools/redivivus-testdata.sh <out-dir>}
url=${D2_MINIMAL_WINDOWS_URL:-https://files.typeguru.nl/diablo/minimal/114d/windows/d2-1.14d-minimal-windows.tgz}
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

curl -fsSL --retry 5 --retry-all-errors "$url" | tar -xz -C "$work"
mkdir -p "$out"
for name in d2data d2exp patch_d2; do
  src=$(find "$work" -maxdepth 1 -iname "$name.mpq" | head -n1)
  [ -n "$src" ] || { echo "redivivus-testdata: no $name.mpq in $url" >&2; exit 1; }
  cp "$src" "$out/$name.mpq"
done
ls -l "$out"
