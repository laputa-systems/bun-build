# bun-build

Independent build system for locked upstream Bun source. It will produce
release-ready Bun archives for `x86_64-unknown-linux-musl`,
`aarch64-unknown-linux-musl`, and `aarch64-apple-darwin`. The controller implements locked acquisition, native builds,
product qualification, packaging and release assembly. Target qualification
is in progress.

Open work is in [work/tickets](work/tickets). The [roadmap](docs/roadmap.md)
holds evidence, acceptance procedures and scope.

## Commands

```text
make update-tip
make fetch TARGET=<triple>
make lint
make test CASE=locks
make clean
```

Run controller commands through `sh bootstrap/buildlib-tasks build.xsh` or the
Make entry points. Scratch and worktrees live under `.work/`; never use `/tmp`
for large build state.

## Invariants

- The controller runs on the pinned XSH runtime and Buildlib XSH modules. The
  runtime, module archive and module digests are pinned together in
  `bootstrap/buildlib-tasks.lock`, and `bootstrap/xsht-runtime.lock` pins the
  matching test runner; both name the same XSH revision. Import modules from
  the extracted, digest-checked cache and never vendor them.
- Lock files carry integer `schema_version` 1. `sources.lock.json` records
  downloaded inputs; `bootstrap.lock.json` records the resolved upstream,
  bootstrap, Rust, and producer identities; `.github/tools.lock.json` records
  buildlib-supported owned tools.
- Downloads verify byte size and SHA-256 before publication. Target-specific
  executable inputs also have an exact architecture/name contract. A failed
  fetch must not replace the last verified ready state.
- Gluon is the production Ninja implementation. Genuine Ninja is a differential
  oracle only.
- Commits use Conventional Commit format with the workstream as scope.
