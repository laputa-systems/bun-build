# bun-build

Independent build system for release-ready Bun archives on
`x86_64-unknown-linux-musl`, `aarch64-unknown-linux-musl`, and
`aarch64-apple-darwin`.

## Develop

Run controller commands through `sh bootstrap/buildlib-tasks build.xsh` or the
Make entry points. The controller, scripts and tests run on the pinned XSH
runtime and Buildlib XSH modules; [docs/bootstrap.md](docs/bootstrap.md)
describes the bootstrap locks and inputs.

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

Preparing the WebKit checkout on a clean host requires a Git installation on
`PATH` with `git-remote-https` and a trusted CA store. The pinned Git uses that
helper for transport and verifies the fetched commit before checking it out.
The fetch ignores user and system Git configuration.

`build` runs Bun's own build driver with the pinned toolchain, Gluon as Ninja,
and networking disabled on Linux. Every compile targets the fleet CPU floor
(x86-64-v3 with ADX, AES-NI and PCLMULQDQ; Armv8-A with crypto; `apple-m1`):
`patches/bun/cpu-floor.patch` sets it in Bun's driver in place of upstream's
Nehalem x64 baseline, and `scripts/product_lib.xsh` holds it for the controller's
own compiles. `CACHE=off` (the default) compiles directly;
`CACHE=kache` launches C/C++ compiles and wraps rustc with the pinned kache
client against a checkout-local store.

## Portable Linux build

For OpenCode on a ThinkPad X200, export `BUN_BUILD_PROFILE=portable` for
every step from fetch through assembly on x86-64 Alpine. The default
`fleet` profile retains the CPU floors above and static Linux executables.
Portable targets plain x86-64 for the native dependencies, WebKit, ICU and
Rust. It uses the musl loader so native extensions can load. The controller
separates generated files, cache keys, build records and archives by profile.

Run the normal build, product checks, packaging and verification. Then run
`sh bootstrap/buildlib-tasks build.xsh assemble` with the same profile.
The release directory and intended tag are `portable-<build repository commit>`.
Before publishing, check the extracted binary with `qemu-x86_64 -cpu Penryn`
on Alpine, including native module loading and an OpenCode compile and run.
The CPU running the build can support instructions absent from the target.

`make test CASE=<case>` runs one native XSH test module; `CASE=all` runs every
sealed test. Cases that build or run Bun:

| Case | What it proves |
| --- | --- |
| `offline-graph` | The configured graph regenerates and builds a codegen and a native edge offline. |
| `cache` | Cold and warm kache builds match cache-off bytes, and the warm build restores without recompiling. |
| `product` | The built executable passes the functional and binary qualification suite. |
| `qualification-harness` | Wrong identity, changed bytes, missing capabilities and cache mismatches fail. |
| `target-contract` | Linux executables use the target architecture, have a non-executable stack, and carry no interpreter or shared-library dependencies. Darwin executables are arm64 PIEs with the configured deployment target and system libraries. Every target rejects embedded search paths. |
| `workflow-contract` | Unchanged candidates deduplicate, changed inputs requalify, failed candidates are kept, only default-branch dispatches release, and assembled bytes are the built bytes. |

The Darwin release archive contains the stripped executable and license. Its build omits the separate dSYM debug bundle.

The fully static Linux build supports built-in modules. `patches/bun/musl-openpty.patch` links `openpty` from musl, because upstream finds it with `dlopen`, which a static executable cannot use; without it `Bun.Terminal` reports "PTY not supported on this platform". Drop the patch when upstream links `openpty` directly on musl. Loading shared libraries through Bun FFI or native Node addons is unsupported on Linux. Darwin qualification exercises both interfaces.

`patches/bun/owned-tool-help.patch` ends `bun --help` with the maintainer footer, and adds it to `--version` and `--revision` when stdout is a terminal. Redirected version output stays one line.

`verify` extracts the packaged archive and runs the same qualification suite on
the extracted executable.

## Workflows

- `ci` runs the sealed controller tests and `lint` runs `make lint` on every push and pull request.
- `tip-check` runs daily and on demand. It resolves upstream Bun's tip with `update-tip` and computes the
  candidate identity (`build.xsh candidate-id`: the digests of every lock file and patch). It skips a
  candidate that an earlier run already qualified. Otherwise it builds, qualifies, packages and verifies
  each target. A failed target uploads the candidate's locks and its logs as `failed-candidate-*`. Only a
  run where every target passes records the candidate as qualified.
- `release` runs only on a manual dispatch of the default branch. After green CI it builds and verifies
  each target, then assembles `dist/release` with `build.xsh assemble`. Every target re-qualifies the exact
  assembled archive with `build.xsh verify --dist dist/release`. The workflow then publishes the archives,
  manifests and `SHA256SUMS` as the prerelease `release-<commit>` and checks the published checksums.

The active plan and resume handoff live in [docs/roadmap.md](docs/roadmap.md).
