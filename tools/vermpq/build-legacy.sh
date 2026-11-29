#!/bin/bash
# Rebuild IX86ver1.mpq for pre-1.09 clients: build DLL -> pack+weak-sign (MPQ v1, uncompressed).
# No Authenticode step: these clients only check the weak MPQ signature.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=../..
SL="${STORMLIB:-/opt/homebrew/opt/stormlib}"
( cd "$ROOT" && zig build )                                   # -> IX86ver1.dll
cp "$ROOT/zig-out/bin/IX86ver1.dll" IX86ver1.dll
zig build-exe make_vermpq.zig -O ReleaseSafe -femit-bin=make_vermpq \
  -lc -lstorm -lz -lbz2 -I"$SL/include" -L"$SL/lib"
DYLD_LIBRARY_PATH="$SL/lib" LD_LIBRARY_PATH="$SL/lib" ./make_vermpq --legacy IX86ver1.mpq IX86ver1.dll "IX86ver1.dll"
mkdir -p "${1:-/tmp/rd-live}/bnftp"
cp IX86ver1.mpq "${1:-/tmp/rd-live}/bnftp/IX86ver1.mpq"
echo "deployed IX86ver1.mpq to ${1:-/tmp/rd-live}/bnftp/"
