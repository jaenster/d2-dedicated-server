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

Games close as soon as they are empty (`D2GS_EMPTY_CLOSE_MS`, 500), or when nobody arrived within
`D2GS_UNJOINED_CLOSE_MS` (30000) - never while a client the realm sent is still on its way. The
engine otherwise holds a finished game's slot for minutes, and seven slots is all a process has.

## The raw stream

The realm's edge greets a client with `0xAF00` before it dials a game server, which puts the client
in its raw receive path, and every other server in the fleet sends the game stream raw. The library
sends it the Battle.net way (`0xAF01`, then Huffman-compressed frames) and cannot be told otherwise
yet, so `rawstream.zig` takes the realm's connections on `D2GS_BRIDGE_PORT` (4001), dials the
engine on 127.0.0.1:4000 and unpacks every frame on the way out. When the library can send raw it
goes: `D2GS_BRIDGE_PORT=0` already advertises the engine's own port.

## Known limits

- **One game with players at a time.** A game logon into a game while a player is in another game
  on the same process is dropped by the engine before `validate_join` is asked (the client sees a
  closed socket), and a client that was loading at that moment is dropped with it. Joins one after
  another, and any number of games created, work. This is in the library; d2gs-native documents the
  same shape ("about half of a round's games admitted").
- The process aborts in the library on shutdown, after the stop has saved everyone (a thread's
  `pthread_exit` unwinding through a frame that may not throw).

## Running it

| variable | meaning |
|-|-|
| `D2_MPQ_DIR` | the folder with the 1.14d `d2data.mpq`, `d2exp.mpq`, `patch_d2.mpq` (`/data` in the image) |
| `D2GS_REDIS_ADDR` | `host:port` of the shared store. Unset: no realm, every join refused |
| `D2GS_GS_ADDR` | what the realm tells clients to dial, default `127.0.0.1:4001` (the bridge) |
| `D2GS_BRIDGE_PORT` | where the raw-stream bridge listens, default 4001; 0 turns it off |
| `D2GS_GSID` | fleet id; default FNV-1a over host name and advertised port |
| `D2GS_MAX_GAMES` | 1..7, default 7 (the engine's ceiling: Fog's pool managers) |
| `D2GS_ENGINE_ARGS` | extra engine command-line words |
| `D2GS_LOG_LEVEL` | 0 error .. 3 debug, default 2 |

The engine always listens on TCP 4000 and the bridge on `D2GS_BRIDGE_PORT`; `D2GS_GS_ADDR` changes
only what clients are told, so map the port outside the process when you need another.

### The image

`deploy/Dockerfile` target `gs-redivivus`: distroless Debian 13 (glibc, which the library needs),
the binary, `libredivivus_server.so` and the bundled `libSDL3.so.0` (linked by the library, never
used by a server). amd64 and arm64. **No game data is baked in**: mount your MPQs at `/data`.

    deploy/fetch-redivivus.sh
    docker buildx build -f deploy/Dockerfile --target gs-redivivus \
      --build-context redivivus=deploy/.redivivus --platform linux/amd64,linux/arm64 .
    docker run -v /path/to/d2:/data:ro -e D2GS_REDIS_ADDR=redis:6379 -e D2GS_GS_ADDR=gs:4000 ...

Or the compose profile: `D2_MPQ_DIR=/path/to/d2 docker compose -f deploy/compose.yaml --profile redivivus up`.

### Building outside Docker

    deploy/fetch-redivivus.sh
    zig build d2gs-redivivus -Dtarget=x86_64-linux-gnu.2.38 -Dredivivus=deploy/.redivivus/redivivus-linux-x86_64

## Testing

`zig build test` covers the bookkeeping (`tables.zig`: join authorisations, the close rules, the
save fence versions, the queue) and the stream decoder (`rawstream.zig`, including a frame captured
from the library). `deploy/redivivus-e2e.sh` runs the whole stack with the real clientless: one,
two and seven games at once, two games per login, and a character save round trip. It runs locally
only: CI builds the image for both architectures, but the published minimal 1.14d data set halts
the library's data load, so CI has no data to give it.
