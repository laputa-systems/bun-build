# bun-build

Independent build system for locked upstream Bun source. It will produce
release-ready Bun archives for `x86_64-unknown-linux-musl`,
`aarch64-unknown-linux-musl`, and `aarch64-apple-darwin`. The controller implements locked acquisition, native builds,
product qualification, packaging and release assembly. Target qualification
is in progress.

The roadmap, [docs/roadmap.md](docs/roadmap.md), holds all current and future
work; its Status is the resume point.

## Commands

```text
make update-tip
make fetch TARGET=<triple>
make lint
make test CASE=locks
make clean
```

Run controller commands through `sh bootstrap/buildlib-run --` or the Make
entry points. Scratch and worktrees live under `.work/`; never use `/tmp` for
large build state.

## Invariants

- `laputa-buildlib` is pinned to one version in `pyproject.toml`, `uv.lock`,
  `sources.lock.json`, and `bootstrap/python.lock`.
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
