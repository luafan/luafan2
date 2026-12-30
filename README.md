# LuaFan v2 (second generation)

[![CI](https://github.com/luafan/luafan2/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/luafan/luafan2/actions/workflows/ci.yml)
[![Docker Ubuntu](https://img.shields.io/docker/v/luafan/luafan2-ubuntu?label=luafan2-ubuntu&logo=docker&sort=semver)](https://hub.docker.com/r/luafan/luafan2-ubuntu)
[![Docker Alpine](https://img.shields.io/docker/v/luafan/luafan2-alpine?label=luafan2-alpine&logo=docker&sort=semver)](https://hub.docker.com/r/luafan/luafan2-alpine)

Second-generation reimplementation of [LuaFan](https://github.com/luafan/luafan).
Shipped capability docs live under
[`manifest/MANIFEST.md`](manifest/MANIFEST.md); the v1 analysis and the v2
architecture/milestone plan live in the development workspace's `docs/`
(`luafan-v1-analysis.md`, `luafan-v2-plan.md`) rather than in this repo.

## Why v2

v1 shares **one `lua_State`** across worker threads and serialises it with a
**global lock that hooks the Lua core** (`fan_lua_lock`). That model needed a
long series of concurrency/memory fixes (R1–R20) and a custom-built interpreter.

v2 changes the concurrency model: `fan.worker` uses **fork()'d worker
processes** communicating over objectbuf-framed loopback sockets, with one
event loop per process — no global VM lock, no interpreter hook, works on
stock Lua / LuaJIT.  `fan.compat` provides the v1 API shim, and
`fan.tcpd` / `fan.udpd` / `fan.ctxpool` restore the v1 async contracts.

## Layout

```
luafan2/
  src/
    platform.h          # centralized platform detection & feature switches
    main.c              # the `fan` executable entry (embeds Lua, owns lua_State)
    luafan.c            # built-in `fan` library (luaopen_fan)
    runtime/            # libevent loop + coroutine park/resume
    net/                # tcp / udp / dns / evdns / tls / fifo / http / httpd /
                        #   websocket / zlib / httpd metrics (native C backends)
    db/                 # sqlite3 + mariadb bindings
    codec/              # json / objectbuf / stream
    crypto/             # md5 + AES-GCM
    sys/                # posix process/net + popen
    util/bytearray.c    # dynamic byte buffer (overflow-safe)
  lua/fan/              # Lua-layer modules (http/httpd/websocket/orm/worker/...)
  webase/               # ported v1 web application framework
                        #   (LRU, mapping sandbox, service registry, ctxpool)
  tests/
    c/                  # C unit tests + framework
    lua/                # Lua tests + framework (run via ./fan)
    run_tests.sh        # build + run (normal / --asan / --coverage)
  CMakeLists.txt        # single build, feature options, ASan/coverage variants
```

A build produces **two artefacts** (M15 dual-form delivery): a thin
`fan` executable (~25 KB) that owns the lua_State and event loop and
dlopen()s `fan.so` with `RTLD_LOCAL` for dependency isolation, and the
`fan.so` module (~500 KB) carrying every v2 C module. Any stock Lua 5.3
interpreter can `require("fan")` directly. Details in
[`manifest/fan-so-module.md`](manifest/fan-so-module.md).

## Build & test

Every mode runs inside a single Docker image (`luafan2-ci:local`,
built on `ubuntu:22.04`) so builds are reproducible and match CI.
The image is built automatically on first use from
`tests/Dockerfile`.

```sh
# normal build: C unit tests + Lua tests (Lua tests run under the built ./fan)
sh tests/run_tests.sh

# memory gate: AddressSanitizer + LeakSanitizer (target: leaked=0)
sh tests/run_tests.sh --asan

# coverage gate: gcov (C, via lcov) + luacov (Lua). Soft-warn by default;
# `--enforce` turns threshold misses (C≥85%, Lua≥90% line coverage) into
# a hard failure. HTML report -> build-coverage/coverage-html/.
sh tests/run_tests.sh --coverage
sh tests/run_tests.sh --coverage --enforce
```

The three modes are mutually exclusive: ASan and coverage share the
compiler flag namespace and CMake refuses to combine them. Details in
`manifest/coverage.md`; latest run summary in `manifest/coverage-latest.md`.

CMake feature options (all OFF by default, flipped on per milestone):
`-DFAN_WITH_OPENSSL=ON -DFAN_WITH_ZLIB=ON -DFAN_WITH_CURL=ON
-DFAN_WITH_SQLITE3=ON -DFAN_WITH_MARIADB=ON -DFAN_WITH_WORKER=ON`.

## Docker

Prebuilt release images are published to Docker Hub as multi-arch
(`linux/amd64` + `linux/arm64`) manifests. Two flavours are available:

| Image                          | Base            | libc  | Size (typ.) |
|--------------------------------|-----------------|-------|-------------|
| `luafan/luafan2-ubuntu`        | `ubuntu:22.04`  | glibc | ~79 MB      |
| `luafan/luafan2-alpine`        | `alpine:3.20.10`| musl  | ~18 MB      |

Tags:
- `latest`         — head of `main` after CI passes
- `<sha>`          — immutable, pinned to the git commit CI validated
- `vX.Y.Z`         — pushed when a git tag matching `v*` is created

Both images ship the `fan` executable and `fan.so` side-by-side in
`/usr/local/bin/` and the pure-Lua modules under
`/usr/local/share/lua/5.3/`.  Since M24 they also bundle the downstream
application flat under `/root/` and start `/root/core.lua` by default via
`CMD` (mount a `config.d` volume to override configuration).  No
`luarocks` or third-party rocks are preinstalled — v2's Lua layer is
self-contained.

Run a script by bind-mounting the working directory:

```sh
docker run --rm -v "$PWD:/work" -w /work \
  luafan/luafan2-ubuntu:latest fan your_script.lua
```

Quick smoke test:

```sh
docker run --rm luafan/luafan2-ubuntu:latest \
  fan -e 'print(require("fan").loop and "ok" or "fail")'
```

### Building images locally

`build_docker.sh` wraps `docker build` for both flavours:

```sh
./build_docker.sh both              # builds ubuntu + alpine, tag :local
./build_docker.sh ubuntu            # only ubuntu
./build_docker.sh alpine            # only alpine
TAG=dev ./build_docker.sh ubuntu    # override tag
```

Design notes and CI/release workflow layout live in
[`manifest/ci-and-release-image.md`](manifest/ci-and-release-image.md).

## Status

Feature-level truth lives under [`manifest/`](manifest/MANIFEST.md); this
section is the milestone-level summary (current as of the M25 hardening
cycle).

- **M0–M7 (core framework)**: DONE — libevent event loop + coroutine
  park/resume runtime (`fan.loop`/`fan.spawn`/`fan.sleep`), TCP client/server
  with drain-on-close, FIFO named-pipe IPC, URL `connector`, UDP + DNS +
  `fan.reliable_udp` (fragmentation, SACK, retransmit, flow control), TLS
  client/server, pure-Lua HTTP/1.1 client + HTTPD, WebSocket (RFC 6455,
  permessage-deflate), zlib, native json/objectbuf/stream codecs, SQLite3 +
  MariaDB (sync + async) bindings, `fan.orm` base, `fan.posix`, `fan.pool`,
  `fan.worker`, `fan.compat` shim, ASan/LSan gates.
- **M8–M11 (Lua utilities + evdns)**: DONE — `fan.log` leveled logger,
  `fan.utils` helpers, `fan.upnp` IGD client, native `fan.json` C codec,
  `fan.evdns` custom-resolver event bases.
- **M12**: DONE — `fan.posix` stat/memory extensions, `fan.crypto`
  (md5, AES-GCM), `fan.zlib.gzip_*`, and the **webase** web application
  framework ported from v1 (LRU, mapping sandbox, route, webfile with gzip
  negotiation, service registry) under `webase/`.
- **M13**: DONE — native C backends: libcurl HTTP client (M13.C) and the
  evhttp-based HTTPD server + `/metrics` endpoint. `fan.http` / `fan.httpd`
  shims expose one response shape across the pure-Lua and C backends;
  in-flight multi cleanup is deferred until pending requests drain.
- **M14**: DONE — GitHub Actions CI + multi-arch release Docker images
  (M14.F, ubuntu glibc + alpine musl); `fan_clear_lua_states()` teardown
  contract pinned by C unit tests for every module caching the main
  lua_State pointer.
- **M15**: DONE — dual-form delivery: thin `fan` executable (owns
  lua_State/loop) that dlopen()s `fan.so` with `RTLD_LOCAL` for dependency
  isolation; any stock Lua 5.3 host can `require("fan")`. See
  [`manifest/fan-so-module.md`](manifest/fan-so-module.md).
- **M16**: DONE — v1 API surface expansion: `fan.sqlite3` as an lsqlite3
  drop-in replacement (numeric result codes, named parameters, iterator
  shapes, column metadata), `fan.orm` active-record rows
  (`row:update/delete/remove` with auto-diff persistence), json presence
  predicates, `fan.http` v1 compatibility on the C backend + pure-Lua v1
  compatibility, webase gzip fallback.
- **M17**: DONE — `fan.tcp.connect_async` / `fan.tcp.bind_async`:
  callback-based async API restoring the full v1 `fan.tcpd` contract —
  immediate handles, onconnected/onread/onsendready/ondisconnected with
  exactly-once dispatch, pre-connect send queue, three independent
  timeouts, full TLS surface incl. PKCS#12 client certs, custom evdns
  resolver, server-side `accept:bind{...}`. `fan.tcpd` compat loader.
- **M18**: DONE — `fan.udp.new_async`: callback-based async datagram API
  with v1 `fan.udpd` semantics (`onread` with `UDP_AddrInfo` dest,
  `onsendready` + `send_req()`, `rebind()`, `make_dest`/`make_dests`).
  `fan.udpd` compat loader.
- **M20**: DONE — streaming `onheader` / decoded-body `onreceive`
  callbacks on both HTTP backends (pure Lua M20.1, libcurl M20.2), with
  buffered and `buffered=false` streaming modes.
- **M21**: DONE — CA bundle pinning (`cainfo`/`capath`, per-request and
  module-scoped) on the pure-Lua HTTPS path; specific DNS / TLS /
  socket-errno diagnostics replacing the opaque `"connection error"`;
  `SSL_CERT_FILE` / `SSL_CERT_DIR` honoured for the default trust store.
- **M22**: DONE — lossless `req:query_values()` (wire order, repeated
  parameters) plus the `fan.loop(callback)` form.
- **M23**: DONE — `fan.json.encode` detects circular references per
  recursion path and raises `cannot encode a circular table as JSON`
  instead of recursing to a SIGSEGV; lossless `%.17g` float round-trip.
- **M24**: DONE — release-image application layout: downstream app files
  bundled flat under `/root/`, `CMD` starts `/root/core.lua` by default;
  `config.d` volume preserved; default landing page.
- **M25**: DONE — recursive `ctxpool` compatibility facade over the
  MariaDB pool + ORM (v1 `fan.ctxpool` contract).
- **Post-milestone hardening**: parked-coroutine wake/drop on close + GC;
  TLS lease and HTTP callback lifecycle fixes; popen process groups, child
  fd isolation, isolated Bash environment, bounded startup cleanup; bounded
  HTTP/WS codecs (client-frame mask enforcement, 64 MiB frame/message
  caps, control-frame validation, truncated-inflate detection, bounded
  header lines); SQLite/MariaDB edge cases (busy-close handle preservation,
  statement-context-aware `?` expansion, checked SQL-buffer growth);
  `fan.gettime` Unix wall clock; process memory / libevent stats + SQLite
  allocation counters; CMake install rules (OpenWrt); configurable
  system nameserver initialization.
- **Quality gates**: C unit tests + ~55 Lua contract suites; normal and
  ASan/LSan builds green (leaked=0); coverage gate C ≥ 85% / Lua ≥ 90%
  (latest measured: C 85.6%, Lua 90.31% — see
  [`manifest/coverage-latest.md`](manifest/coverage-latest.md)).
