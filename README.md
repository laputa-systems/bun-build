# bun-build

Independent build system for release-ready Bun archives on
`x86_64-unknown-linux-musl`, `aarch64-unknown-linux-musl`, and
`aarch64-apple-darwin`.

The campaign is at input acquisition. There is no product archive yet.

## Develop

Cold-start order is `fetch`, `doctor`, `build`, `test`, `package`, `verify`.
Only the input-lock slice exists today:

```sh
make update-tip
make fetch TARGET=<triple>
make lint
make test CASE=locks
```

`update-tip` resolves upstream Bun's default-branch HEAD once, verifies the
candidate source archive and input metadata, and rewrites the lock files only
when the resolved input set changes. `fetch` verifies the target's cached
inputs before publishing that target's ready state. A failed refetch leaves the
last verified ready state in place.

The active plan and resume handoff live in [docs/roadmap.md](docs/roadmap.md).
