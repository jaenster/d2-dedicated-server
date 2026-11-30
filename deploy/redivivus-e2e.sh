#!/usr/bin/env bash
# End to end against the gs-redivivus image: realmd + redis + postgres + the Redivivus game server,
# driven by tools/stress-e2e as a container on the same network (deploy/compose.redivivus-e2e.yaml).
#
#   D2_MPQ_DIR=/path/to/d2 deploy/redivivus-e2e.sh            # builds the images first
#   D2_MPQ_DIR=/path/to/d2 deploy/redivivus-e2e.sh --no-build # uses e2e-gs-redivivus:local as is
#
# D2_MPQ_DIR holds the 1.14d d2data.mpq, d2exp.mpq and patch_d2.mpq; it is mounted read-only. The
# image needs deploy/.redivivus (deploy/fetch-redivivus.sh) when it is built here.
#
# What it asserts:
#   1. games: one client, then two at once (two games per login, so slots are given back and
#      reused), then seven at once (the engine's ceiling), each client in its own game;
#   2. a character save round trip: a character plays, leaves, and the server's save lands in the
#      store as a valid .d2s at a new version; it then plays again and the server loads exactly the
#      version it saved;
#   3. the game server's own log has no crash and no dropped or refused save.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${D2_MPQ_DIR:?set D2_MPQ_DIR to a folder holding the 1.14d MPQs}"
export D2_MPQ_DIR
export GS_REDIVIVUS_IMAGE=${GS_REDIVIVUS_IMAGE:-e2e-gs-redivivus:local}
build=1
[ "${1:-}" = "--no-build" ] && build=0

C="docker compose -p ${E2E_PROJECT:-dds-redivivus-e2e} -f deploy/compose.yaml -f deploy/compose.redivivus-e2e.yaml --profile redivivus"
logs=${E2E_LOGS:-$(mktemp -d)}
fail=0

teardown() {
  $C logs --no-log-prefix gs-redivivus > "$logs/gs-redivivus.log" 2>&1 || true
  $C logs --no-log-prefix realmd > "$logs/realmd.log" 2>&1 || true
  $C down -v >/dev/null 2>&1 || true
  echo "==> logs in $logs"
}
trap teardown EXIT

if [ "$build" = 1 ]; then
  [ -f deploy/.redivivus/redivivus-linux-x86_64/include/redivivus/server.h ] || [ -f deploy/.redivivus/redivivus-linux-arm64/include/redivivus/server.h ] \
    || { echo "no deploy/.redivivus - run deploy/fetch-redivivus.sh first"; exit 2; }
  docker buildx build -f deploy/Dockerfile --target gs-redivivus \
    --build-context redivivus=deploy/.redivivus --load -t "$GS_REDIVIVUS_IMAGE" .
  $C build realmd stress-e2e
fi
$C up -d --no-build redis postgres realmd gs-redivivus

stress() {
  echo "==> stress-e2e $*"
  if ! $C run --rm --no-deps stress-e2e --host realmd --account tester:tester "$@"; then
    echo "==> FAIL: stress-e2e $*"
    fail=1
  fi
}

# 1. one game, then two, then seven at once
stress --rounds 3 --clients 1 --runs 2 --chars RgsA:0
stress --rounds 3 --clients 2 --runs 2 --chars RgsA:0,RgsB:1
# Seven is the engine's ceiling, so this round fills the server. Once, and one game per login: a
# client that leaves a full server and creates again at once reaches realmd before the server has
# published the slot its leave frees, and realmd refuses a create on a full fleet rather than
# waiting for one. That is the realm's policy at capacity, not this server's; slot reuse is what
# the rounds above already cover.
stress --rounds 1 --clients 7 --runs 1 --chars RgsA:0,RgsB:1,RgsC:2,RgsD:3,RgsE:4,RgsF:5,RgsG:6

# 2. the save round trip. First let whatever a failed phase above left behind close: a game the
# realm sent a client to is held for the join's lifetime (15 s), an unjoined one for 30 s.
sleep 35
redis() { $C exec -T redis redis-cli --raw "$@"; }
char=RgsSave
key_of() { redis --scan --pattern "realmd:char:*:$char" | head -n1; }
ver_of() { redis GET "realmd:charver:$1/$char"; }

stress --rounds 1 --clients 1 --runs 1 --wait-ms 0 --chars $char:3
sleep 3
key=$(key_of)
acct=${key#realmd:char:}
acct=${acct%:$char}
v1=$(ver_of "$acct")
magic=$($C exec -T redis sh -c "redis-cli --raw GETRANGE '$key' 0 3 | head -c 4 | od -An -tx1" | tr -d ' \n')
name=$($C exec -T redis sh -c "redis-cli --raw GETRANGE '$key' 20 35 | tr -d '\000\n'")
echo "==> after the first game: $key v=${v1:-none} magic=$magic name=$name"
$C logs --no-log-prefix gs-redivivus > "$logs/gs-redivivus.log" 2>&1
if ! grep -q "saved $acct/$char .* v$v1)" "$logs/gs-redivivus.log"; then
  echo "==> FAIL: the server never stored $acct/$char at the version the store holds (v${v1:-none})"; fail=1
fi
[ "$magic" = "55aa55aa" ] || { echo "==> FAIL: the stored save is not a .d2s (magic $magic)"; fail=1; }
[ "$name" = "$char" ] || { echo "==> FAIL: the stored save names \"$name\", not $char"; fail=1; }

stress --rounds 1 --clients 1 --runs 1 --wait-ms 0 --chars $char:3
sleep 3
$C logs --no-log-prefix gs-redivivus > "$logs/gs-redivivus.log" 2>&1
v2=$(ver_of "$acct")
if grep -q "loaded $acct/$char (.* v$v1) ->" "$logs/gs-redivivus.log"; then
  echo "==> round trip: the second session loaded v$v1, the version the first one saved; store now at v$v2"
else
  echo "==> FAIL: the second session did not load v$v1"; fail=1
fi

# 3. the server's own account of the run
for bad in '\[CRASH\]' 'DROPPED' 'REFUSED as stale' 'never reached the store'; do
  if grep -q "$bad" "$logs/gs-redivivus.log"; then
    echo "==> FAIL: gs-redivivus logged: $(grep -m1 "$bad" "$logs/gs-redivivus.log")"; fail=1
  fi
done
echo "==> gs-redivivus: $(grep -c 'CREATEGAME .* result=0' "$logs/gs-redivivus.log") games created, $(grep -c ' + "' "$logs/gs-redivivus.log") players entered, $(grep -c '^d2gs-redivivus: saved ' "$logs/gs-redivivus.log") saves stored, $(grep -c '^d2gs-redivivus: game .* closed after' "$logs/gs-redivivus.log") games closed"

if [ "$fail" = 0 ]; then echo "==> redivivus e2e: PASS"; else echo "==> redivivus e2e: FAIL"; fi
exit $fail
