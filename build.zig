const std = @import("std");

// The repo is laid out as apps/ + packages/:
//
//   apps/d2gs      -> dbghelp.dll + d2gs.dll, the injected pair (x86-windows, run under wine)
//   apps/realmd    -> realmd, the realm server (bnetd + d2cs + d2dbs in one binary)
//   apps/d2ingress  -> d2ingress, the stateless ingress for game traffic
//   packages/*     -> what more than one of those needs, each one its own module
//   tools/*        -> everything that is built to be run by hand, not deployed
//
// The two DLLs are one app: dbghelp is the foothold (Game.exe loads it for its crash handler,
// and it LoadLibrary's whatever `-loaddll <winpath>` names), d2gs is the payload that drives
// 1.14d's built-in QServer/D2Game engine as a headless dedicated server. They ship together.
pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86,
        .os_tag = .windows,
        .abi = .gnu,
    });
    const optimize = b.standardOptimizeOption(.{});

    // The native host target, for everything that is not injected into Game.exe.
    // Cross-compile for deploy with `-Dtarget=x86_64-linux-musl` for static Linux binaries.
    const host = b.standardTargetOptions(.{});

    // ── packages ─────────────────────────────────────────────────────────────────
    //
    // Target-less modules: each compiles in its importer's context, which is what lets
    // realm_proto and obs go into BOTH the x86-windows DLL and the native binaries.

    // The realmd <-> d2gs wire contract (protocol + the shared guild model), imported by both
    // ends of the realm link so the two agree on the wire by construction.
    const realm_proto = b.addModule("realm_proto", .{
        .root_source_file = b.path("packages/realm-proto/realm_proto.zig"),
    });

    // The Redis wire format as a pure codec — no sockets, no libc — so the x86-windows DLL can
    // speak it with its own Winsock while the native binaries use realm_infra's. One
    // implementation rather than a second one growing inside the DLL.
    const resp = b.addModule("resp", .{
        .root_source_file = b.path("packages/resp/resp.zig"),
    });

    // Per-thread trace/span context. Shared by the DLL and the host binaries because a trace
    // that stops at the process boundary is not a trace — the id a client's join is stamped
    // with in realmd is the id the game server logs it under.
    const obs = b.addModule("obs", .{
        .root_source_file = b.path("packages/obs/obs.zig"),
    });

    // Loading 1.14d's Mac build into a process: segments, dyld's rebase/bind streams, no dyld and
    // no format conversion. Host-target so the parser can be tested here; the i386 Linux build
    // that actually runs the image picks it up under its own target.
    const macho = b.addModule("macho", .{
        .root_source_file = b.path("packages/macho/macho.zig"),
    });

    // The engine's host-facing contracts. The server callback table is the same 16 slots from
    // 1.10f's D2Game.dll to 1.14d's monolith, so one definition serves the injected DLL and any
    // other host that drives a D2Game build; only the per-slot stack-arg counts differ per version.
    // It needs the fastcall shim builder, which stays with the DLL that has always owned it.
    const fastcall_mod = b.createModule(.{ .root_source_file = b.path("apps/d2gs/runtime/fastcall.zig") });
    const d2engine = b.addModule("d2engine", .{
        .root_source_file = b.path("packages/d2engine/d2engine.zig"),
    });
    d2engine.addImport("fastcall", fastcall_mod);

    // Which account owns a character seated here. Shared by both game servers: the 1.14d DLL and
    // the Mac native host have the same gap (the engine never carries an account) and the same
    // consequence for getting it wrong, so they share one table and one set of tests.
    const gs_seats = b.addModule("gs_seats", .{
        .root_source_file = b.path("packages/gs-seats/gs_seats.zig"),
    });

    // The game server's side of the shared store: the ops a GS needs of the realm — fetch and
    // save a character, advertise itself, take create/join requests, report events. Domain ops on
    // the outside, redis on the inside. It lives here rather than inside apps/d2gs because a
    // second game server already re-implemented it once (apps/d2gs-native/store.zig) and a third
    // is now driving the pre-1.14 DLLs; the protocol is the same for all of them.
    const gs_store = b.addModule("gs_store", .{
        .root_source_file = b.path("packages/gs-store/gs_store.zig"),
    });
    gs_store.addImport("resp", resp);

    // What a game server says about itself over HTTP. Here rather than in any one server for the
    // same reason gs_store is: three different images answer these endpoints, and a probe or a
    // dashboard panel that works against one engine has to work against all of them. Pure
    // rendering — the sockets stay with each host, because they do not share a socket API.
    const gs_health = b.addModule("gs_health", .{
        .root_source_file = b.path("packages/gs-health/gs_health.zig"),
    });

    // How long an empty game is kept: pure policy the engine patch is driven by.
    const gs_reap = b.addModule("gs_reap", .{
        .root_source_file = b.path("packages/gs-reap/gs_reap.zig"),
    });

    // Host-side infrastructure (net/log/config/lock/store types) for the NATIVE binaries.
    // Deliberately NOT given to the DLL, so libc-socket / POSIX code never enters that build.
    const realm_infra = b.addModule("realm_infra", .{
        .root_source_file = b.path("packages/realm-infra/realm_infra.zig"),
    });
    realm_infra.addImport("obs", obs);

    // One dependency on libd2, and one import from it. The library re-exports every layer off
    // a single `libd2` module, so what this repo consumes reads as libd2.formats / libd2.bnet
    // rather than a list of module names that has to be kept in step with the library's own
    // layering. Naming a layer costs nothing until it is used.
    //
    // formats is the clean-room 1.14d file formats — the realm's .d2s handling comes from there
    // rather than a second copy here, because the header layout, the checksum and the fresh
    // character writer are all already modelled there and two implementations of a byte format
    // is one more than can stay correct. bnet is the Battle.net logon protocol, for the same
    // reason: it was three byte-identical copies across two repos before it moved.
    //
    // Taken TWICE, once per target: libd2's packages bind their target at addModule, and the
    // version-check DLL below is not this host. Deleting the second one breaks ver-IX86-1.dll
    // and nothing else.
    const libd2 = b.dependency("libd2", .{ .target = host, .optimize = optimize }).module("libd2");
    const libd2_win = b.dependency("libd2", .{ .target = target, .optimize = optimize }).module("libd2");

    // The concrete persistence backends (fs/redis/pg) behind the store facade, imported by
    // realmd. Includes the Postgres client, so the pg dependency lives here (lazy, only fetched
    // when a step builds realmd). The d2ingress does NOT use this: it talks to redis directly
    // with its own async client, so it never pulls pg.
    const realm_store = b.addModule("realm_store", .{
        .root_source_file = b.path("packages/realm-store/realm_store.zig"),
    });
    realm_store.addImport("realm_infra", realm_infra);
    realm_store.addImport("resp", resp);
    if (b.lazyDependency("pg", .{ .target = host, .optimize = optimize })) |pg_dep| {
        realm_store.addImport("pg", pg_dep.module("pg"));
    }

    // ── apps/d2gs ────────────────────────────────────────────────────────────────

    const dbghelp = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "dbghelp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2gs/dbghelp.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    dbghelp.root_module.addImport("realm_proto", realm_proto);
    dbghelp.root_module.addImport("obs", obs);
    dbghelp.root_module.addImport("fastcall", fastcall_mod);
    b.installArtifact(dbghelp);

    const d2gs = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "d2gs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2gs/d2gs.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    d2gs.root_module.addImport("realm_proto", realm_proto);
    d2gs.root_module.addImport("resp", resp);
    d2gs.root_module.addImport("gs_store", gs_store);
    d2gs.root_module.addImport("gs_seats", gs_seats);
    d2gs.root_module.addImport("gs_health", gs_health);
    d2gs.root_module.addImport("gs_reap", gs_reap);
    d2gs.root_module.addImport("obs", obs);
    d2gs.root_module.addImport("d2engine", d2engine);
    // As a module, not a relative import: the same file is the root of the `fastcall` module that
    // d2engine uses, and a file may belong to only one module.
    d2gs.root_module.addImport("fastcall", fastcall_mod);
    // packages/clock — the process's millisecond clock.
    const clock_mod = b.createModule(.{ .root_source_file = b.path("packages/clock/clock.zig") });
    d2gs.root_module.addImport("clock", clock_mod);
    b.installArtifact(d2gs);

    // apps/d2host — the pre-1.14 shape of the same server: D2Game.dll driven as a library instead
    // of a merged Game.exe detoured in place. x86-windows exe, run under wine. See docs/dll-host.md.
    const d2host = b.addExecutable(.{
        .name = "d2host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2host/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // Pin the engine version at build time, so a release artifact is built FOR one engine rather
    // than carrying every one and choosing later. This is what makes a per-version container tag
    // mean something: `-Dengine-version=1.06b` turns the readiness gate into a BUILD error, so an
    // image for a version that is not finished cannot be produced at all. Left unset, the binary
    // keeps the runtime switch and `D2GS_ENGINE_VERSION` picks among the ready versions.
    const engine_version = b.option([]const u8, "engine-version",
        "Build d2host for ONE engine (e.g. 1.06b, 1.09d, 1.10f); omit to carry all of them");
    const d2host_options = b.addOptions();
    d2host_options.addOption(?[]const u8, "engine_version", engine_version);
    d2host.root_module.addOptions("build_options", d2host_options);
    d2host.root_module.addImport("fastcall", fastcall_mod);
    d2host.root_module.addImport("gs_store", gs_store);
    d2host.root_module.addImport("gs_seats", gs_seats);
    d2host.root_module.addImport("gs_health", gs_health);
    d2host.root_module.addImport("d2engine", d2engine);
    d2host.root_module.addImport("realm_proto", realm_proto);
    // Only for `config.isOn`, so its switches read `=0`/`false`/`no` the way the realm's do.
    d2host.root_module.addImport("realm_infra", realm_infra);
    b.installArtifact(d2host);
    b.step("d2host", "Build the pre-1.14 DLL host (x86-windows exe)")
        .dependOn(&b.addInstallArtifact(d2host, .{}).step);

    // packages/d2fog — our own Fog.dll. D2Game/D2Common import 53 Fog ordinals and two data symbols,
    // none of them networking, so this is pure support code we would rather own than reverse.
    // Ordinals are the ABI: fog.def pins them to the real 1.10f numbers.
    const d2fog = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "Fog",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/d2fog/fog.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    d2fog.root_module.addObjectFile(b.path("packages/d2fog/fog.def"));
    // The archive reader: Fog serves the engine's files straight out of the MPQs.
    d2fog.root_module.addImport("libd2", libd2_win);
    d2fog.root_module.addImport("d2engine", d2engine);
    b.installArtifact(d2fog);
    b.step("d2fog", "Build our replacement Fog.dll (x86-windows)")
        .dependOn(&b.addInstallArtifact(d2fog, .{}).step);

    // tools/mpqcat — read an archive: one member by name, or all of it against a listfile.
    const mpqcat = b.addExecutable(.{
        .name = "mpqcat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mpqcat/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            // main.zig declares its file calls as extern "c", like d2patch.
            .link_libc = true,
        }),
    });
    mpqcat.root_module.addImport("libd2", libd2);
    b.installArtifact(mpqcat);
    b.step("mpqcat", "Read an MPQ: one member, or list and extract the whole archive")
        .dependOn(&b.addInstallArtifact(mpqcat, .{}).step);

    // tools/d2install — build a game directory from an Installer Tome, without the installer.
    const d2install = b.addExecutable(.{
        .name = "d2install",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/d2install/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    d2install.root_module.addImport("libd2", libd2);
    b.installArtifact(d2install);
    b.step("d2install", "Install a payload from its Installer Tome")
        .dependOn(&b.addInstallArtifact(d2install, .{}).step);

    // tools/d2patch — rebuild a patched file from its Ptc record. Left out of the build once, which
    // meant a stale binary silently outlived a fix to the decoder and kept miscompiling tables.
    const d2patch = b.addExecutable(.{
        .name = "d2patch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/d2patch/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            // main.zig declares open/read/write/close as extern "c".
            .link_libc = true,
        }),
    });
    b.installArtifact(d2patch);
    b.step("d2patch", "Apply a Ptc patch record to its source file")
        .dependOn(&b.addInstallArtifact(d2patch, .{}).step);

    // tools/fogrewrite — stage a classic-era install against our LoD-numbered Fog.
    const fogrewrite = b.addExecutable(.{
        .name = "fogrewrite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fogrewrite/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            // main.zig declares its file calls as extern "c", like d2patch.
            .link_libc = true,
        }),
    });
    fogrewrite.root_module.addImport("d2engine", d2engine);
    b.installArtifact(fogrewrite);
    b.step("fogrewrite", "Rewrite a classic install's Fog imports onto the LoD numbering")
        .dependOn(&b.addInstallArtifact(fogrewrite, .{}).step);

    // packages/d2net — our own D2Net.dll. The real one forwards every export into Fog's QServer, so
    // keeping it would mean writing 31 Fog networking ordinals to serve a module we are replacing
    // anyway. This is 14 stdcall entries, and it is where our own transport goes.
    const d2net = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "D2Net",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/d2net/d2net.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // 1.13c renumbered D2Net's exports, so the ordinal map is per engine. The implementation is
    // shared — it is a permutation of the same functions, not different ones — and only the .def
    // differs. Selecting the wrong one is a load-time failure rather than a silent wrong call,
    // because the engine imports by ordinal.
    const d2net_def = if (engine_version) |ev|
        (if (std.mem.eql(u8, ev, "1.13c")) "packages/d2net/d2net-113c.def" else "packages/d2net/d2net.def")
    else
        "packages/d2net/d2net.def";
    d2net.root_module.addObjectFile(b.path(d2net_def));
    d2net.root_module.addImport("d2engine", d2engine);
    b.installArtifact(d2net);
    b.step("d2net", "Build our replacement D2Net.dll (x86-windows)")
        .dependOn(&b.addInstallArtifact(d2net, .{}).step);

    // `zig build dlls` — install ONLY the injected DLLs (no realmd, no pg fetch).
    // Used by the game-server container image, which needs the DLLs but not realmd.
    const dlls_step = b.step("dlls", "Build only the injected DLLs (dbghelp + d2gs)");
    dlls_step.dependOn(&b.addInstallArtifact(dbghelp, .{}).step);
    dlls_step.dependOn(&b.addInstallArtifact(d2gs, .{}).step);

    // ── apps/realmd ──────────────────────────────────────────────────────────────

    // Web UI: -Dwebui=true builds webui/ (Vite + React → one self-contained
    // dist/index.html) and embeds it; otherwise embed a stub page so plain builds
    // need no Node. webui.zig @embedFile's the "webui_blob" import either way.
    const webui_enabled = b.option(bool, "webui", "Build and embed the admin web UI (requires Node)") orelse false;
    const webui_blob: std.Build.LazyPath = if (webui_enabled) blk: {
        const cmd = b.addSystemCommand(&.{ "sh", "-c", "set -e; npm --prefix \"$1\" ci && npm --prefix \"$1\" run build && cp \"$1/dist/index.html\" \"$2\"", "realmd-webui", b.root.joinString(b.allocator, "webui") catch @panic("OOM") });
        cmd.has_side_effects = true; // npm/vite do their own incremental builds
        break :blk cmd.addOutputFileArg("index.html");
    } else b.path("apps/realmd/webui_stub.html");

    // The realm as a package. Everything realmd needs is attached HERE rather than to the
    // executable, so a downstream realm gets a working module from one addImport instead of
    // having to rebuild this wiring — and cannot get it subtly wrong.
    const realmd_mod = b.addModule("realmd", .{
        .root_source_file = b.path("apps/realmd/realmd.zig"),
        .link_libc = true,
    });
    realmd_mod.addImport("realm_proto", realm_proto);
    realmd_mod.addImport("realm_infra", realm_infra);
    realmd_mod.addImport("realm_store", realm_store);
    realmd_mod.addImport("libd2", libd2);
    realmd_mod.addAnonymousImport("webui_blob", .{ .root_source_file = webui_blob });

    // Our own realmd is that package with no extensions — the same arrangement a downstream
    // realm builds, so the extension path cannot rot without this binary noticing.
    const realmd = b.addExecutable(.{
        .name = "realmd",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/realmd/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    realmd.root_module.addImport("realmd", realmd_mod);

    b.installArtifact(realmd);

    // `zig build realmd-bin` — install ONLY the realmd binary (no windows DLLs).
    // Used by the realmd container image.
    const realmd_bin_step = b.step("realmd-bin", "Build only the realmd binary");
    realmd_bin_step.dependOn(&b.addInstallArtifact(realmd, .{}).step);

    // The worked example of a realm with extensions, built exactly as a downstream builds one:
    // its own root file naming its own modules, against the same `realmd` package. It declares
    // EVERY hook, which is what makes it a drift guard — the stock binary above compiles the hook
    // fan-out away (empty registry), so without something that actually instantiates them, a hook
    // whose signature changed would break nobody's build here and everybody's downstream.
    // `zig build test` depends on this, so that breakage lands on us instead.
    const realm_example = b.addExecutable(.{
        .name = "realm-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/realm-extension/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    realm_example.root_module.addImport("realmd", realmd_mod);
    const realm_example_step = b.step("realm-example", "Build the example realm (every extension hook, compiled)");
    realm_example_step.dependOn(&b.addInstallArtifact(realm_example, .{}).step);

    // ── apps/d2ingress ────────────────────────────────────────────────────────────
    //
    // The cloud-native game-traffic gateway: a token-translating, fully non-blocking poll()
    // splice proxy fronting the GS fleet. ZERO heap, bare libc sockets, and its OWN async redis
    // client (route lookups over a non-blocking redis connection in the same poll loop) — so it
    // imports neither the store package nor the pg dependency.
    const d2ingress = b.addExecutable(.{
        .name = "d2ingress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2ingress/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    d2ingress.root_module.addImport("realm_infra", realm_infra);
    b.installArtifact(d2ingress);

    // `zig build d2ingress` — build + install ONLY the d2ingress binary.
    const d2ingress_step = b.step("d2ingress", "Build the d2ingress game-traffic gateway");
    d2ingress_step.dependOn(&b.addInstallArtifact(d2ingress, .{}).step);

    // ── tests ────────────────────────────────────────────────────────────────────
    //
    // Zig collects `test` blocks only from files in a test artifact's ROOT module, so a package
    // is tested only by an artifact rooted at its own barrel — importing it from somewhere else
    // runs none of its tests. Hence one artifact per package rather than one big root.
    const test_step = b.step("test", "Run the unit tests");
    // The extension surface is only type-checked where something declares the hooks; see the
    // realm-example comment above.
    test_step.dependOn(&realm_example.step);

    const clock_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("packages/clock/clock.zig"),
        .target = host,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(clock_tests).step);

    // The 1.08/1.09 game stream's compression, checked against frames a genuine 1.08 client took.
    const huffman_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("packages/d2net/huffman.zig"),
        .target = host,
        .optimize = optimize,
    }) });
    huffman_tests.root_module.addAnonymousImport("fixture_108_game", .{ .root_source_file = b.path("test/fixtures/pre109/1.08-game.txt") });
    test_step.dependOn(&b.addRunArtifact(huffman_tests).step);

    const realm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/realmd/realm_tests.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    realm_tests.root_module.addImport("realm_proto", realm_proto);
    realm_tests.root_module.addImport("realm_infra", realm_infra);
    realm_tests.root_module.addImport("realm_store", realm_store);
    realm_tests.root_module.addImport("libd2", libd2);
    realm_tests.root_module.addAnonymousImport("save_108", .{ .root_source_file = b.path("test/fixtures/saves/1.08.d2s.hex") });
    realm_tests.root_module.addAnonymousImport("save_109d", .{ .root_source_file = b.path("test/fixtures/saves/1.09d.d2s.hex") });
    test_step.dependOn(&b.addRunArtifact(realm_tests).step);

    // The RESP codec. Worth its own test binary rather than riding along with realmd's: it is
    // IO-free by design, so it is the one piece of the store path that can be tested exhaustively
    // without a server — and it is about to be compiled into the DLL, where a framing bug is far
    // harder to see.
    const resp_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/resp/resp.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(resp_tests).step);

    // The health vocabulary, asserted as whole documents: every server renders these names and a
    // panel breaks silently when one of them moves.
    const gs_health_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/gs-health/gs_health.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gs_health_tests).step);

    // d2host's game-record pool: records have to come back when a game ends, or the host runs dry.
    const d2host_record_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2host/game_records.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(d2host_record_tests).step);

    const gs_reap_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/gs-reap/gs_reap.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gs_reap_tests).step);

    // d2ingress's pure wire logic (the 0xAF greeting strip it applies to the GS→client splice),
    // rooted at the binary itself with its infra import.
    const ingress_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2ingress/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ingress_tests.root_module.addImport("realm_infra", realm_infra);
    test_step.dependOn(&b.addRunArtifact(ingress_tests).step);

    // The packages: realm_infra's lock/logger/config, realm_store's RESP codec and fs backend,
    // and realm_proto's wire types.
    inline for (.{
        .{ "packages/realm-infra/realm_infra.zig", true, false },
        .{ "packages/realm-store/realm_store.zig", true, true },
        .{ "packages/realm-proto/realm_proto.zig", false, false },
        .{ "packages/macho/macho.zig", false, false },
        .{ "packages/darwin/darwin.zig", false, false },
        // The native host's crash reporter. Rooted here rather than at main.zig because that one
        // runs the game; this is the part with logic worth asserting.
        .{ "apps/d2gs-native/crash.zig", false, false },
        // Which saves have already been sent to the store. Pure logic, and the thing standing
        // between an idle server and a redundant write per player per 45 seconds — and, in the
        // other direction, between a changed character and a save that never leaves the disk.
        .{ "apps/d2gs-native/savededupe.zig", false, false },
        // Saves the store refused, kept until it takes them. Pure logic, and the difference
        // between a redis blip costing a delay and it costing a player's session.
        .{ "packages/gs-store/savequeue.zig", false, false },
        // Which players this server still has in its games, repeated to the realm so a seat whose
        // leave notice was lost does not outlive the player.
        .{ "packages/gs-store/presence.zig", false, false },
        // The store client's reply parsing: a blocking pop's answer read whole, or the queue's
        // connection desyncs.
        .{ "packages/gs-store/gs_store.zig", false, false },
        // The engine callback contract: its layout asserts are the point, and they fire at
        // compile time on any target, so they are worth checking here and not only in the DLL.
        .{ "packages/d2engine/d2engine.zig", false, false },
        // Fog's bit stream. It is the codec the engine serialises the world with, and it is pure
        // logic, so it is asserted here rather than only inside the Windows DLL that exports it.
        .{ "packages/d2fog/bitstream.zig", false, false },
        // Does our Fog export everything the engines import? Checked against a committed manifest
        // rather than the DLLs, so it runs on a machine with no game files.
        .{ "packages/d2fog/ordinals.zig", false, false },
        // The account/character seat table both game servers key their saves by. Pure logic with
        // a swappable clock, and the piece that decides which key a character's save is written
        // under — get it wrong and a player is silently rolled back, which is exactly the bug
        // these tests are here to keep out.
        .{ "packages/gs-seats/gs_seats.zig", false, false },
        // Does every engine we claim to serve have the measurements that claim rests on? Reads
        // deploy/e2e-engines.txt at compile time. A test root of its own on purpose: the claim is
        // about our confidence, not about anything d2host does at runtime, and folding it into the
        // d2engine module made a test-expectations file a compile input to every shipped image.
        .{ "packages/d2engine/served.zig", false, false },
        // The Pandemonium Event's decisions: when an uber boss calls a minion and which level a set
        // of keys opens. Each rule takes its rolls from the boss's seed in a fixed order, and these
        // tests pin that order, which a refactor of the engine glue could otherwise quietly change.
        .{ "apps/d2gs/runtime/feature/ubers_policy.zig", false, false },
        // Which `--loaddll` mods /metrics asks for their own families.
        .{ "apps/d2gs/runtime/feature/mod_metrics.zig", false, false },
        // Where the entry hooks read their values, and the register contract of every hooked 1.14d function.
        .{ "apps/d2gs/runtime/feature/hook_contract.zig", false, false },
    }) |spec| {
        const mod_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(spec[0]),
                .target = host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        mod_tests.root_module.addImport("obs", obs);
        mod_tests.root_module.addImport("resp", resp);
        mod_tests.root_module.addImport("fastcall", fastcall_mod);
        mod_tests.root_module.addImport("gs_health", gs_health);
        mod_tests.root_module.addAnonymousImport("served_engines", .{ .root_source_file = b.path("deploy/e2e-engines.txt") });
        // Saves each old engine wrote itself, for the save round-trip tests in d2engine/charrecord.zig.
        mod_tests.root_module.addAnonymousImport("save_108", .{ .root_source_file = b.path("test/fixtures/saves/1.08.d2s.hex") });
        mod_tests.root_module.addAnonymousImport("save_109d", .{ .root_source_file = b.path("test/fixtures/saves/1.09d.d2s.hex") });
        if (spec[1]) mod_tests.root_module.addImport("realm_infra", realm_infra);
        if (spec[2]) {
            if (b.lazyDependency("pg", .{ .target = host, .optimize = optimize })) |pg_dep| {
                mod_tests.root_module.addImport("pg", pg_dep.module("pg"));
            }
        }
        test_step.dependOn(&b.addRunArtifact(mod_tests).step);
    }

    // ── apps/d2gs-native ─────────────────────────────────────────────────────────
    //
    // The same game server without wine: 1.14d's Mac build, loaded into this process and run as
    // i386 Linux code. Nothing is emulated and nothing is converted — the Mach-O is mapped as it
    // ships and its imports are answered by packages/darwin.
    //
    // Built for whatever -Dtarget says, because it has two jobs: `-Dtarget=x86-linux-musl` for the
    // deployable (one static file, so the runtime image is scratch), and the developer's own host
    // for `--dry-run`, which exercises the whole load path without an i386 machine.
    const darwin = b.addModule("darwin", .{
        .root_source_file = b.path("packages/darwin/darwin.zig"),
    });

    const d2gs_native = b.addExecutable(.{
        .name = "d2gs-native",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2gs-native/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    d2gs_native.root_module.addImport("macho", macho);
    // Same IO-free RESP codec the wine DLL and realmd use, so the three cannot drift on the wire.
    d2gs_native.root_module.addImport("resp", resp);
    d2gs_native.root_module.addImport("darwin", darwin);
    d2gs_native.root_module.addImport("realm_proto", realm_proto);
    d2gs_native.root_module.addImport("gs_health", gs_health);
    // The same seat table the 1.14d DLL keys its saves by; see packages/gs-seats.
    d2gs_native.root_module.addImport("gs_seats", gs_seats);
    const native_realm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/d2gs-native/realm.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    native_realm_tests.root_module.addImport("macho", macho);
    native_realm_tests.root_module.addImport("realm_proto", realm_proto);
    native_realm_tests.root_module.addImport("gs_seats", gs_seats);
    test_step.dependOn(&b.addRunArtifact(native_realm_tests).step);

    b.step("d2gs-native", "Build the wine-free native game server").dependOn(
        &b.addInstallArtifact(d2gs_native, .{}).step,
    );
    b.installArtifact(d2gs_native);

    // -- apps/d2gs-redivivus -----------------------------------------------------------
    //
    // The 1.14d game server on Redivivus: the engine is libredivivus_server, the recovered 1.14d
    // server built from source for Linux (x86_64 and arm64), and this app is its realm. The library
    // comes from Redivivus's Linux release tarball and is linked through its C header; point
    // -Dredivivus at the unpacked tarball (the directory holding include/ and lib/). Built for a
    // glibc target, because the library is a glibc shared object:
    //
    //   zig build d2gs-redivivus -Dtarget=x86_64-linux-gnu.2.38 -Dredivivus=/path/to/redivivus-linux-x86_64
    //
    // Its store client and health endpoint are d2gs-native's, taken as modules rather than copied:
    // both servers meet the realm the same way over libc sockets.
    const redivivus_prefix = b.option([]const u8, "redivivus", "Unpacked Redivivus Linux tarball (include/, lib/) for d2gs-redivivus");
    const gs_store_posix = b.createModule(.{ .root_source_file = b.path("apps/d2gs-native/store.zig") });
    gs_store_posix.addImport("resp", resp);
    const gs_health_posix = b.createModule(.{ .root_source_file = b.path("apps/d2gs-native/health.zig") });
    gs_health_posix.addImport("gs_health", gs_health);
    const gs_presence = b.createModule(.{ .root_source_file = b.path("packages/gs-store/presence.zig") });

    const d2gs_redivivus_step = b.step("d2gs-redivivus", "Build the native 1.14d game server on libredivivus_server (needs -Dredivivus)");
    if (redivivus_prefix) |prefix| {
        const d2gs_redivivus = b.addExecutable(.{
            .name = "d2gs-redivivus",
            .root_module = b.createModule(.{
                .root_source_file = b.path("apps/d2gs-redivivus/main.zig"),
                .target = host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        d2gs_redivivus.root_module.addImport("gs_store_posix", gs_store_posix);
        d2gs_redivivus.root_module.addImport("gs_health_posix", gs_health_posix);
        d2gs_redivivus.root_module.addImport("gs_presence", gs_presence);
        d2gs_redivivus.root_module.addImport("realm_proto", realm_proto);
        // The library's C API, translated at build time (@cImport is gone).
        const rd_header = b.addTranslateC(.{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ prefix, "include", "redivivus", "server.h" }) },
            .target = host,
            .optimize = optimize,
        });
        rd_header.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
        d2gs_redivivus.root_module.addImport("redivivus_server", rd_header.createModule());
        d2gs_redivivus.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        // The shared library, never the static one: the static archive keeps the engine's names
        // global, and this program has names of its own.
        d2gs_redivivus.root_module.linkSystemLibrary("redivivus_server", .{ .use_pkg_config = .no, .preferred_link_mode = .dynamic });
        d2gs_redivivus.root_module.addRPathSpecial("$ORIGIN/../lib");
        d2gs_redivivus_step.dependOn(&b.addInstallArtifact(d2gs_redivivus, .{}).step);
    } else {
        d2gs_redivivus_step.dependOn(&b.addFail("d2gs-redivivus needs -Dredivivus=<unpacked Redivivus Linux tarball>").step);
    }
    // Its bookkeeping is pure and tested without the library.
    for ([_][]const u8{ "apps/d2gs-redivivus/tables.zig", "apps/d2gs-redivivus/netaddr.zig" }) |root| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // ── tools ────────────────────────────────────────────────────────────────────

    // machoinfo — what the Mac build declares it needs. `--imports` prints the symbol list that
    // packages/darwin has to answer, read out of the image rather than maintained by hand.
    const machoinfo = b.addExecutable(.{
        .name = "machoinfo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/machoinfo/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    machoinfo.root_module.addImport("macho", macho);
    b.installArtifact(machoinfo);

    // ver-IX86-1.dll — the CheckRevision module packed into the version-check MPQ realmd serves
    // over BNFTP. Built for the client's target (x86-windows), not this host's.
    const checkrev = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "ver-IX86-1",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/ver-ix86/checkrev.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    checkrev.root_module.addImport("libd2", libd2_win);
    // Module-definition file: export `CheckRevision` UNDECORATED (ordinal 1) so the
    // client's GetProcAddress("CheckRevision") resolves it (stdcall would otherwise
    // mangle it to CheckRevision@28).
    checkrev.root_module.addObjectFile(b.path("tools/ver-ix86/checkrev.def"));
    b.installArtifact(checkrev);

    // IX86ver1.dll — the same idea for pre-1.09 clients, which version through
    // SID_STARTVERSIONING and the classic CheckRevision ABI. Packed into IX86ver1.mpq.
    const checkrev_legacy = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "IX86ver1",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/ver-ix86/checkrev_legacy.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    checkrev_legacy.root_module.addObjectFile(b.path("tools/ver-ix86/checkrev_legacy.def"));
    b.installArtifact(checkrev_legacy);

    // e2e — clientless wire-protocol test harness (pure Zig, no wine/Game.exe).
    // Builds realmd first, then `zig build e2e` builds AND runs the harness; it
    // auto-starts its own realmd child (REALMD_BIN, health 18080) and runs the
    // named scenarios. Native host target, link_libc (libc TCP sockets).
    const e2e = b.addExecutable(.{
        .name = "e2e",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/e2e/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    e2e.root_module.addImport("libd2", libd2);
    // The harness's stand-in game server meets realmd in redis like a real one, so it needs the
    // same IO-free RESP codec both real ends use — sharing it is what keeps the harness from
    // drifting away from the thing it tests.
    e2e.root_module.addImport("resp", resp);
    // Recorded client sessions the harness replays (no binaries: hex text).
    e2e.root_module.addAnonymousImport("fixture_108_logon", .{ .root_source_file = b.path("test/fixtures/pre109/1.08-logon.txt") });
    const run_e2e = b.addRunArtifact(e2e);
    run_e2e.step.dependOn(&b.addInstallArtifact(realmd, .{}).step);
    run_e2e.step.dependOn(&b.addInstallArtifact(d2ingress, .{}).step); // d2ingress_routing spawns it
    const e2e_step = b.step("e2e", "Build + run the clientless realmd E2E test harness");
    e2e_step.dependOn(&run_e2e.step);

    // stress-e2e — a round loop against a REAL GS (clientless's d2-realm/d2-session,
    // not FakeGS): each round spawns --clients threads that log in once and play --runs games.
    // Manual: `zig build stress-e2e -- --rounds N --clients N` against a running realm+GS.
    // Lazy: only fetches/builds clientless when this step is actually requested.
    if (b.lazyDependency("clientless", .{ .target = host, .optimize = optimize })) |clientless_dep| {
        const stress_e2e = b.addExecutable(.{
            .name = "stress-e2e",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/stress-e2e/main.zig"),
                .target = host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        stress_e2e.root_module.addImport("d2-realm", clientless_dep.module("d2-realm"));
        stress_e2e.root_module.addImport("d2-session", clientless_dep.module("d2-session"));
        // addInstallArtifact directly, not the installArtifact sugar: that attaches to the
        // DEFAULT install step, which every other `zig build <target>` invocation also runs —
        // this tool is lazy and CI-only, so it stays out of that. The e2e-runner Dockerfile
        // stage execs zig-out/bin/stress-e2e directly, so "stress-e2e" has to actually install
        // it (addRunArtifact alone runs from the build cache, never touching zig-out).
        const install_stress_e2e = b.addInstallArtifact(stress_e2e, .{});
        const run_stress_e2e = b.addRunArtifact(stress_e2e);
        run_stress_e2e.addPassthruArgs();
        const stress_e2e_step = b.step("stress-e2e", "Round-loop real-GS stress test");
        stress_e2e_step.dependOn(&install_stress_e2e.step);
        stress_e2e_step.dependOn(&run_stress_e2e.step);
    }

    // join-probe - one clientless player joining a game, for a character of any account (tools/join-probe)
    if (b.lazyDependency("clientless", .{ .target = host, .optimize = optimize })) |clientless_dep| {
        const exe = b.addExecutable(.{
            .name = "join-probe",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/join-probe/main.zig"),
                .target = host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addImport("d2-realm", clientless_dep.module("d2-realm"));
        exe.root_module.addImport("d2-session", clientless_dep.module("d2-session"));
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        const step = b.step("join-probe", "one clientless player joining a game with a given account and character");
        step.dependOn(&b.addInstallArtifact(exe, .{}).step);
        step.dependOn(&run.step);
    }


    // gamestress — create N games against a RUNNING realm/GS (manual: `zig build gamestress`).
    // Used to verify the empty-game reaper fix (the GS shouldn't OOM past ~8 games).
    const gamestress_mod = b.createModule(.{
        .root_source_file = b.path("tools/gamestress/main.zig"),
        .target = host,
        .optimize = optimize,
        .link_libc = true,
    });
    const realmclient = b.createModule(.{ .root_source_file = b.path("tools/e2e/realmclient.zig") });
    realmclient.addImport("libd2", libd2);
    gamestress_mod.addImport("realmclient", realmclient);
    const gamestress = b.addExecutable(.{ .name = "gamestress", .root_module = gamestress_mod });
    const run_gamestress = b.addRunArtifact(gamestress);
    b.step("gamestress", "Create N games against a running realm (reaper stress test)").dependOn(&run_gamestress.step);

    // bnftp-probe — clientless BNFTP discovery client (point it at a real bnet,
    // optionally via SOCKS5). Manual: `zig build bnftp-probe -- [opts] <host> ...`
    const probe = b.addExecutable(.{
        .name = "bnftp-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bnftp-probe/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    probe.root_module.addImport("libd2", libd2); // the BNFTP wire, shared with realmd's server side
    b.installArtifact(probe);
    const run_probe = b.addRunArtifact(probe);
    run_probe.addPassthruArgs();
    b.step("bnftp-probe", "Probe a real Battle.net server's BNFTP (optionally via SOCKS5)").dependOn(&run_probe.step);

    // checkrev-probe — clientless BNCS *version-check* client (selector 0x01): runs
    // SID_AUTH_INFO -> compute response (the same libd2.bnet the DLL uses) -> SID_AUTH_CHECK
    // against a real bnet and prints the result code. Separate from BNFTP.
    const crprobe = b.addExecutable(.{
        .name = "checkrev-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/checkrev-probe/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    crprobe.root_module.addImport("libd2", libd2);
    b.installArtifact(crprobe);
    const run_crprobe = b.addRunArtifact(crprobe);
    run_crprobe.addPassthruArgs();
    b.step("checkrev-probe", "Replay the BNCS version-check against a real Battle.net").dependOn(&run_crprobe.step);

    // char-forge - a .d2s of a given class and level from the game's own tables (tools/char-forge)
    {
        const realm_d2s = b.createModule(.{
            .root_source_file = b.path("apps/realmd/d2s.zig"),
            .imports = &.{.{ .name = "libd2", .module = libd2 }},
        });
        const forge_root = b.createModule(.{
            .root_source_file = b.path("tools/char-forge/main.zig"),
            .target = host,
            .optimize = optimize,
            .link_libc = true,
        });
        forge_root.addImport("libd2", libd2);
        const exe = b.addExecutable(.{ .name = "char-forge", .root_module = forge_root });
        b.step("char-forge", "build the character save writer").dependOn(&b.addInstallArtifact(exe, .{}).step);
        const forge_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("tools/char-forge/forge.zig"),
            .target = host,
            .optimize = optimize,
            .imports = &.{ .{ .name = "libd2", .module = libd2 }, .{ .name = "realm_d2s", .module = realm_d2s } },
        }) });
        test_step.dependOn(&b.addRunArtifact(forge_tests).step);
    }

    const run_realmd = b.addRunArtifact(realmd);
    run_realmd.step.dependOn(b.getInstallStep());
    run_realmd.addPassthruArgs();
    const run_step = b.step("realmd", "Run the realm server");
    run_step.dependOn(&run_realmd.step);
}
