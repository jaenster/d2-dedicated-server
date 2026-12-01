# d2gs-redivivus

The Diablo II 1.14d game server on [Redivivus](https://github.com/jaenster/redivivus): the engine is
`libredivivus_server`, the 1.14d server recovered as source and built natively for Linux (x86_64 and
arm64), and this program is its realm. No wine, no i386 host, no Mac image mapped into the process.

The dependency runs one way. Redivivus knows nothing about redis or realmd: it exposes a C API
(`redivivus/server.h`) with a table of realm callbacks, and everything realm-shaped lives here.

## How it meets the realm

Exactly as `apps/d2gs` and `apps/d2gs-native` do, so a fleet can mix all three:

| Realm contract | Here |
|-|-|
| `realmd:gs:<gsid>` presence, 90 s TTL, and `realmd:gs` | refreshed every 3 s and on every create/close; deleted on a clean stop |
| `realmd:gsq:<gsid>` CREATEGAME | posted to the server thread, `rd_game_create`, answered on `realmd:gsreply:<seq>` |
| `realmd:gsq:<gsid>` JOINGAMEREQ | checks the game and that the store has the character, remembers the authorisation, answers |
| the client's game logon | `validate_join` admits it only against that authorisation, and hands the engine the account |
| character load | `load_character` -> the realm thread reads `realmd:char:<acct>:<char>` -> `rd_character_deliver` |
| character save | `save_character` -> the realm thread writes it fenced on `realmd:charver` (never over a newer save) |
| `realmd:gsev` | ADDRINFO at boot, ENTER/LEAVE per player, PRESENT every 30 s and on level up, CLOSEGAME |
| health | `:8086` (`D2GS_HEALTH_PORT`), the fleet's shared `gs_health` answers, liveness from the tick |

Characters are read at the JOINGAMEREQ (which also refuses a join for a character the store does
not have) and handed to the engine inside `load_character`, so the engine never waits on the store.

The callbacks run on the library's server thread and never wait on the network: what they learn goes
into one ordered queue that the realm thread carries to redis, so saves and events reach the store in
the order the engine produced them. A save the store did not take stays at the head and is retried.

Games close as soon as they are empty (`D2GS_EMPTY_CLOSE_MS`, 0), or when nobody arrived within
`D2GS_UNJOINED_CLOSE_MS` (30000) - never while a client the realm sent is still on its way. The
engine otherwise holds a finished game's slot for minutes, and seven slots is all a process has.

## The stream and the edge

The realm's edge greets a client with `0xAF00` before it dials a game server and splices the stream
through unframed, so the server is configured with `raw_stream = 1`. Every client also arrives from
the edge's one address, so `connections_per_ip = -1` (no limit); the engine's default of one drops
every second client. Both need a library whose `rd_server_config_size()` covers them, which the
program checks at boot.

## At capacity

A process runs at most seven games. When a client leaves a full server and creates its next game at
once, its create reaches realmd before this server has closed the old game and published the slot;
realmd waits up to three seconds for a full fleet to free one (`fleet.capacity_wait_us`) instead of
refusing, and this server counts a game it is closing as free capacity.

## Running it

| variable | meaning |
|-|-|
| `D2_MPQ_DIR` | the folder with the 1.14d `d2data.mpq`, `d2exp.mpq`, `patch_d2.mpq` (`/data` in the image) |
| `D2GS_REDIS_ADDR` | `host:port` of the shared store. Unset: no realm, every join refused |
| `D2GS_PORT` | where the engine listens, default 4000 |
| `D2GS_GS_ADDR` | what the realm tells clients to dial, default `127.0.0.1:<D2GS_PORT>` |
| `D2GS_CONNECTIONS_PER_IP` | the engine's per-address limit, default -1 (none) |
| `D2GS_GSID` | fleet id; default FNV-1a over host name and advertised port |
| `D2GS_MAX_GAMES` | 1..7, default 7 (the engine's ceiling: Fog's pool managers) |
| `D2GS_ENGINE_ARGS` | extra engine command-line words |
| `D2GS_LOG_LEVEL` | 0 error .. 3 debug, default 2 |

`D2GS_GS_ADDR` changes only what clients are told; set `D2GS_PORT` to the same port, or map one to
the other outside the process.

### The image

`deploy/Dockerfile` target `gs-redivivus`: distroless Debian 13 (glibc, which the library needs),
the binary and the headless `libredivivus_server.so`, for linux/amd64 and linux/arm64. CI publishes
it as `ghcr.io/jaenster/d2gs:1.14d-redivivus-<sha>` and moves `d2gs:1.14d-redivivus` once its e2e
has passed on both. **No game data is baked in**: mount the MPQs at `/data`.

    docker run -v /path/to/d2:/data:ro -e D2GS_REDIS_ADDR=redis:6379 -e D2GS_GS_ADDR=gs:4000 \
      ghcr.io/jaenster/d2gs:1.14d-redivivus

The data is `d2data.mpq`, `d2exp.mpq` and `patch_d2.mpq` as installed, or the cut-down set
`tools/redivivus-testdata.sh` makes from the published minimal one. The minimal set as published
does not load: `tools/mpqmin` recompresses with zlib, and the library's Storm halts on those
members ("line 1002"); `mpqmin --pkware` makes archives it reads.

The library is pinned in `deploy/redivivus.lock` (a `linux` run on redivivus main, its commit, the
tarballs' sha256); `deploy/fetch-redivivus.sh` fetches and verifies it, `--update` moves the pin.

    deploy/fetch-redivivus.sh
    docker buildx build -f deploy/Dockerfile --target gs-redivivus \
      --build-context redivivus=deploy/.redivivus --platform linux/amd64,linux/arm64 .

Or the compose profile `redivivus` (see deploy/compose.yaml).

### Building outside Docker

    deploy/fetch-redivivus.sh
    zig build d2gs-redivivus -Dtarget=x86_64-linux-gnu.2.38 -Dredivivus=deploy/.redivivus/redivivus-linux-x86_64

## Testing

`zig build test` covers the bookkeeping (`tables.zig`: join authorisations, the close rules, the
save fence versions, the queue). `deploy/redivivus-e2e.sh` runs the whole stack with the real clientless: one,
two and seven games at once with every client going straight into its next game, and a character
save round trip. CI runs it on an amd64 and an arm64 runner (`e2e-redivivus`) with the cut-down
data `tools/redivivus-testdata.sh` makes.
