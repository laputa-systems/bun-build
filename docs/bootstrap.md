# Bun build bootstrap

## Inputs and locks

`make fetch TARGET=<triple>` verifies the source archive, bootstrap Bun, owned
tools and target-specific inputs before publishing `.work/inputs/<triple>/ready.json`.
Each input is checked against its byte size, SHA-256 and target architecture
contract before publication; a failed refetch preserves the last verified ready
state. `sources.lock.json` records downloaded inputs, `bootstrap.lock.json` the
resolved upstream Bun, bootstrap, Rust and producer identities, and
`.github/tools.lock.json` the owned tools (Gluon, LLVM, CMake and Git).

`make update-tip` resolves upstream Bun's default-branch HEAD once, reads the
pinned version, Rust channel, WebKit revision and Node.js version from the
source archive, and rewrites the three lock files only when the resolved input
set changes. It keeps the hand-pinned Linux kernel headers and accepts both the
full and `autobuild-` WebKit revision forms. A `GITHUB_TOKEN` from `gh auth
token` is used for GitHub API requests and is never printed.

Preparing the WebKit checkout requires a host Git on `PATH` with
`git-remote-https` and a trusted CA store. The owned Git uses that helper for
transport and verifies the fetched commit before checking it out; user and
system Git configuration are ignored.

## XSH bootstrap

`bootstrap/buildlib-tasks` is Buildlib's consumer entry copied verbatim, and
`bootstrap/buildlib-tasks.lock` pins the per-target XSH runtime URL, byte count,
SHA-256 and source revision, the Buildlib `buildlib-xsh.zip` URL, size and
digest, and every extracted module digest. `bootstrap/xsht` reuses that entry's
acquisition and `bootstrap/xsht-runtime.lock` pins the matching `xsht` binary
used by `make lint` and `make test`. Both verify the cached runtime and archive
before use and need no network on a warm cache under
`${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-xsh` (or `$RUNNER_TEMP/buildlib-xsh`).

The controller is `build.xsh`; its modules live under `scripts/` as
`*_lib.xsh` and its tests under `tests/` as `*_test.xsh`. Buildlib modules are
imported from the extracted, digest-checked cache and are never vendored.

To update the bootstrap, copy Buildlib's `bootstrap/buildlib-tasks` verbatim and
replace the runtime, archive and module rows in
`bootstrap/buildlib-tasks.lock` with the released lock rows and
`bootstrap/xsht-runtime.lock` with the matching `xsht` rows, changing the
runtime revision on every row together. Test each supported target and check the
digests against the release's `SHA256SUMS` before committing.

## Cold start

Order is `fetch`, `doctor`, `build`, `test`, `package`, `verify`:

```sh
make fetch TARGET=<triple>
make doctor TARGET=<triple>
make build TARGET=<triple> JOBS=<n> [CACHE=kache]
make test CASE=product TARGET=<triple>
make package TARGET=<triple>
make verify TARGET=<triple>
```

`build` runs Bun's own build driver with the pinned toolchain, Gluon as Ninja,
and networking disabled on Linux. The Darwin build omits the separate dSYM debug
bundle. The fully static Linux build supports built-in modules; loading shared
libraries through Bun FFI or native Node addons is unsupported on Linux, while
Darwin qualification exercises both interfaces.

## CPU floor

Every target builds for the fleet CPU floor, held in `scripts/product_lib.xsh`.
`patches/bun/cpu-floor.patch` sets the same flags in Bun's driver:

| Target | Clang flags |
| --- | --- |
| `x86_64-unknown-linux-musl` | `-march=x86-64-v3 -madx -maes -mpclmul` |
| `aarch64-unknown-linux-musl` | `-march=armv8-a+crypto` |
| `aarch64-apple-darwin` | `-mcpu=apple-m1` |

The x64 driver runs with `--baseline=off`, and Darwin builds set the deployment
target to 13.0.

## Interrupts

Ctrl-C cancels the active owned child or stops after the current file
operation. A second Ctrl-C forces exit. The shell reports 130 after Ctrl-C and
143 after SIGTERM; a failed or interrupted fetch leaves the last verified ready
state intact.
