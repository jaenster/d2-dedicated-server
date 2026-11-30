#!/bin/sh
# Fetch Redivivus's Linux release tarballs (x86_64 and arm64) into deploy/.redivivus, the build
# context the gs-redivivus image is built from:
#
#   deploy/fetch-redivivus.sh            # the newest successful `linux` run on redivivus main
#   deploy/fetch-redivivus.sh <run-id>   # one run in particular
#
# The tarballs are workflow artifacts, so this needs `gh` logged in (any account: the repository is
# public, but GitHub serves artifacts only to an authenticated caller). Each arrives unpacked as
# deploy/.redivivus/redivivus-linux-<arch>/ (include/, lib/, libSDL3.so.0), plus a RUN file naming
# the run and commit it came from.
set -eu
repo=jaenster/redivivus
dest=$(cd "$(dirname "$0")" && pwd)/.redivivus
run=${1:-}
if [ -z "$run" ]; then
  run=$(gh run list -R "$repo" -w linux -b main -s success -L 1 --json databaseId -q '.[0].databaseId')
  [ -n "$run" ] || { echo "fetch-redivivus: no successful linux run on $repo main" >&2; exit 1; }
fi
sha=$(gh run view "$run" -R "$repo" --json headSha -q .headSha)
mkdir -p "$dest"
# Nothing fetched here belongs in this repository.
printf '*\n' > "$dest/.gitignore"
for arch in x86_64 arm64; do
  tmp=$(mktemp -d)
  gh run download "$run" -R "$repo" -n "redivivus-linux-$arch" -D "$tmp"
  rm -rf "$dest/redivivus-linux-$arch"
  tar -xzf "$tmp/redivivus-linux-$arch.tar.gz" -C "$dest"
  rm -r "$tmp"
  echo "fetch-redivivus: $arch <- run $run ($sha)"
done
printf 'run=%s\nsha=%s\n' "$run" "$sha" > "$dest/RUN"
