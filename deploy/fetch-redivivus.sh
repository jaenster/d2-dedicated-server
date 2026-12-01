#!/bin/sh
# Fetch Redivivus's Linux release tarballs (x86_64 and arm64) into deploy/.redivivus, the build
# context the gs-redivivus image is built from - exactly the ones deploy/redivivus.lock names:
#
#   deploy/fetch-redivivus.sh            # the pinned build, verified
#   deploy/fetch-redivivus.sh --update   # pin the newest successful `linux` run on redivivus main
#
# The lock pins a `linux` workflow run on redivivus MAIN, the commit it built, and the sha256 of
# each tarball. A fetch refuses a run that built another commit, a commit that is not on main, and
# bytes that do not hash to the pin, so an image is built from the same library every time.
# Redivivus publishes no release assets yet; when it does, the lock is the one place to point at
# them. Workflow artifacts expire (90 days): a pin older than that has to be moved with --update.
#
# Needs `gh` logged in (any account: the repository is public, but GitHub serves artifacts only to
# an authenticated caller; in Actions, GH_TOKEN=${{ github.token }}). Each tarball arrives unpacked
# as deploy/.redivivus/redivivus-linux-<arch>/ (include/, lib/).
set -eu
repo=jaenster/redivivus
here=$(cd "$(dirname "$0")" && pwd)
lock=$here/redivivus.lock
dest=$here/.redivivus

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
field() { sed -n "s/^$1=//p" "$lock"; }

update=0
[ "${1:-}" = "--update" ] && update=1

if [ "$update" = 1 ]; then
  run=$(gh run list -R "$repo" -w linux -b main -s success -L 1 --json databaseId -q '.[0].databaseId')
  [ -n "$run" ] || { echo "fetch-redivivus: no successful linux run on $repo main" >&2; exit 1; }
else
  run=$(field run)
fi
commit=$(gh run view "$run" -R "$repo" --json headSha,headBranch,event -q 'select(.headBranch == "main" and .event == "push") | .headSha')
[ -n "$commit" ] || { echo "fetch-redivivus: run $run is not a push to $repo main" >&2; exit 1; }
if [ "$update" = 0 ] && [ "$commit" != "$(field commit)" ]; then
  echo "fetch-redivivus: run $run built $commit, the lock says $(field commit)" >&2; exit 1
fi
on_main=$(gh api "repos/$repo/compare/$commit...main" -q .status)
case "$on_main" in ahead|identical) ;; *) echo "fetch-redivivus: $commit is not on $repo main ($on_main)" >&2; exit 1 ;; esac

mkdir -p "$dest"
printf '*\n' > "$dest/.gitignore" # nothing fetched here belongs in this repository
sums=""
for arch in x86_64 arm64; do
  tmp=$(mktemp -d)
  gh run download "$run" -R "$repo" -n "redivivus-linux-$arch" -D "$tmp"
  tarball=$tmp/redivivus-linux-$arch.tar.gz
  got=$(sha256 "$tarball")
  if [ "$update" = 0 ] && [ "$got" != "$(field "sha256.$arch")" ]; then
    echo "fetch-redivivus: redivivus-linux-$arch.tar.gz hashes to $got, the lock says $(field "sha256.$arch")" >&2
    rm -r "$tmp"; exit 1
  fi
  sums="${sums}sha256.$arch=$got
"
  rm -rf "$dest/redivivus-linux-$arch"
  tar -xzf "$tarball" -C "$dest"
  rm -r "$tmp"
  echo "fetch-redivivus: $arch <- run $run ($commit) $got"
done

if [ "$update" = 1 ]; then
  {
    echo "# The Redivivus server library gs-redivivus is built from: a linux workflow run on"
    echo "# jaenster/redivivus main, the commit it built, and each tarball's sha256."
    echo "# Written by deploy/fetch-redivivus.sh --update; checked by every fetch."
    echo "run=$run"
    echo "commit=$commit"
    printf '%s' "$sums"
  } > "$lock"
  echo "fetch-redivivus: pinned run $run in $lock"
fi
