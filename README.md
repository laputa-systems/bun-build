# bun-build

Independent build system for release-ready Bun archives on
`x86_64-unknown-linux-musl`, `aarch64-unknown-linux-musl`, and
`aarch64-apple-darwin`.

## Develop

Cold-start order is `fetch`, `doctor`, `build`, `test`, `package`, `verify`:

```sh
make fetch TARGET=<triple>
make doctor TARGET=<triple>
make build TARGET=<triple> JOBS=<n> [CACHE=kache]
make test CASE=product TARGET=<triple>
make package TARGET=<triple>
make verify TARGET=<triple>
```

`update-tip` resolves upstream Bun's default-branch HEAD once, verifies the
candidate source archive and input metadata, and rewrites the lock files only
when the resolved input set changes. `fetch` verifies the target's cached
inputs before publishing that target's ready state. A failed refetch leaves the
last verified ready state in place.

`build` runs Bun's own build driver with the pinned toolchain, Gluon as Ninja,
and networking disabled on Linux. `CACHE=off` (the default) compiles directly;
`CACHE=kache` launches C/C++ compiles and wraps rustc with the pinned kache
client against a checkout-local store.

`make test CASE=<case>` runs one controller test module; `CASE=all` runs every
sealed test. Cases that build or run Bun:

| Case | What it proves |
| --- | --- |
| `offline-graph` | The configured graph regenerates and builds a codegen and a native edge offline. |
| `cache` | Cold and warm kache builds match cache-off bytes, and the warm build restores without recompiling. |
| `product` | The built executable passes the functional and binary qualification suite. |
| `qualification-harness` | Wrong identity, changed bytes, missing capabilities and cache mismatches fail. |

`verify` extracts the packaged archive and runs the same qualification suite on
the extracted executable.

The active plan and resume handoff live in [docs/roadmap.md](docs/roadmap.md).
