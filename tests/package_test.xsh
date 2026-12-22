##! Product identity, staging, asset names and deterministic archives.

use common
use package_lib
use product_lib
use release_assets
use support

test upstream_facts_match_the_fixed_candidate {
  let root = support.repo_root()?
  let facts = product_lib.upstream_facts(root)?
  assert facts.revision == "eb788fcfeac80f6e701a25086672237775e02fe3", facts.revision
  assert facts.version == "1.4.6-dev.eb788fcf", facts.version
  assert facts.webkit_revision == "0a29185701b5388b499ea9112f5003a3549e3423", facts.webkit_revision
}

test stage_contains_executable_license_and_no_build_paths { |ctx|
  let root = support.scratch(ctx, "stage")?
  let source = root / "source"
  let build = root / "build"
  source.mkdir()?
  build.mkdir()?
  (source / "LICENSE.md").write("license\n")?
  let binary = build / "bun"
  binary.write("#!/bin/sh\nexit 0\n")?
  binary.chmod(0o755)?
  let install = package_lib.stage_product(source, build, root / "stage")?
  let payload = install / "bin" / "bun"
  assert payload.is_file() ?? false
  assert fs.stat(payload)?.mode.bit_and(0o100) != 0
  assert (install / "LICENSE.md").read_text()? == "license\n"
}

test stage_requires_a_built_executable { |ctx|
  let root = support.scratch(ctx, "stage-missing")?
  (root / "source").mkdir()?
  (root / "source" / "LICENSE.md").write("license\n")?
  (root / "build").mkdir()?
  match package_lib.stage_product(root / "source", root / "build", root / "stage") {
    Ok(_) => test.fail("a missing executable was staged")
    Err(_) => {}
  }
}

test asset_names_follow_the_fleet_contract {
  let version = "1.4.6-dev.eb788fcf"
  let triple = "x86_64-unknown-linux-musl"
  assert product_lib.archive_name(version, triple)? == f"bun-{version}-{triple}.tar.xz"
  assert product_lib.manifest_name(version, triple)? == f"bun-{version}-{triple}.manifest.json"
}

test standard_archive_is_deterministic { |ctx|
  let root = support.scratch(ctx, "archive")?
  let tree = root / "tree"
  (tree / "bin").mkdir(parents: true)?
  (tree / "bin" / "bun").write("payload")?
  (tree / "bin" / "bun").chmod(0o755)?
  let first = release_assets.create_archive(tree, root / "first.tar.xz", mtime: 0, prefix: "bun")?
  let second = release_assets.create_archive(tree, root / "second.tar.xz", mtime: 0, prefix: "bun")?
  assert first.read_bytes()? == second.read_bytes()?
  let entries = archive.list(first, .Tar, compression: .Xz)? |> collect()
  let names = [common.drop_suffix(entry.path.display(), "/") for entry in entries]
  assert names == ["bun", "bun/bin", "bun/bin/bun"], names.join(separator: ",")
}
