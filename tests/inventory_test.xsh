##! Source inventory counts, package locks and dependency validation.

use common
use inventory_lib
use support

proc write_jsonc(path: Path, entries: Int, unpinned: Int) -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  var rows: List[Str] = []
  for index in range(entries) {
    let integrity = if index < unpinned { "" } else { "sha512-test" }
    let name = if index == 0 and unpinned > 0 { "bun-types" } else { f"pkg-{index}" }
    rows += [f"\"{name}\": [\"{name}@1.0.0\", \"\", {{}}, \"{integrity}\"]"]
  }
  let packages = rows.join(separator: ",\n")
  path.write("{\"lockfileVersion\": 1, \"packages\": {\n" + packages + ",\n}}\n")?
  Ok(())
}

proc inventory_fixture(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = support.scratch(ctx, name)?
  let source = root / "bun"
  source.mkdir()?
  (source / "Cargo.toml").write(
    "[workspace.dependencies]\nrust-argon2 = { path = \"vendor/rust-argon2\" }\n"
    + "lol_html = { path = \"vendor/lolhtml\" }\n")?
  let sqlite = source / "src" / "jsc" / "bindings" / "sqlite" / "sqlite3.c"
  sqlite.parent().mkdir(parents: true)?
  sqlite.write("int sqlite3_main;\n")?
  (source / "scripts" / "build" / "deps").mkdir(parents: true)?
  (source / "scripts" / "build" / "configure.ts").write("findSystemTool(\"perl\")\n")?
  (source / "scripts" / "build" / "deps" / "webkit.ts").write(
    "perl perl cfg.bun, join(offlineasm, \"asm.ts\") " + support.repeated("python ", 11) + "\n")?
  for dep in inventory_lib.NATIVE_DEPENDENCIES {
    let script = source / "scripts" / "build" / "deps" / f"{dep.name}.ts"
    script.write(dep.repository + "\n" + dep.commit + "\n" + dep.patches.join(separator: "\n"))?
    for patch in dep.patches {
      let path = source / patch
      path.parent().mkdir(parents: true)?
      path.write("patch\n")?
    }
  }
  var lock_lines: List[Str] = ["version = 3"]
  let checksum = support.repeated("0", 64)
  for index in range(166) {
    lock_lines += ["[[package]]", f"name = \"registry-{index}\"", "version = \"1.0.0\"",
      "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
      f"checksum = \"{checksum}\""]
  }
  for index in range(147) {
    lock_lines += ["[[package]]", f"name = \"path-{index}\"", "version = \"0.0.0\""]
  }
  (source / "Cargo.lock").write(lock_lines.join(separator: "\n") + "\n")?
  write_jsonc(source / "bun.lock", 43, 1)?
  write_jsonc(source / "packages" / "bun-error" / "bun.lock", 1, 0)?
  write_jsonc(source / "src" / "node-fallbacks" / "bun.lock", 111, 0)?
  Ok(source)
}

test source_inventory_counts_and_tools { |ctx|
  let source = inventory_fixture(ctx, "inventory")?
  let document = inventory_lib.inspect_source(source)?
  let deps = document.get("native_dependencies")?.require(List[Any])?
  assert deps.len() == 7
  let cargo = document.get("cargo")?.require(Map[Any])?
  assert cargo.get("registry")?.require(Int)? == 166
  assert cargo.get("git")?.require(Int)? == 0
  assert cargo.get("path")?.require(Int)? == 147
  let packages = document.get("bun_packages")?.require(List[Any])?
  var integrity: List[Int] = []
  for item in packages {
    let entry = item.require(Map[Any])?
    integrity += [entry.get("integrity")?.require(Int)?]
  }
  assert integrity == [42, 1, 111], json.encode(integrity)?
  let icu = document.get("webkit_icu")?.require(Map[Any])?
  assert icu.get("version")?.require(Str)? == "79.1"
  let host_tools = document.get("host_contract_tools")?.require(List[Any])?
  var names: List[Str] = []
  for item in host_tools {
    let entry = item.require(Map[Any])?
    names += [entry.get("name")?.require(Str)?]
  }
  assert "ruby" not in names
}

test git_cargo_dependency_fails_inventory { |ctx|
  let source = inventory_fixture(ctx, "git-dep")?
  let lock = (source / "Cargo.lock").read_text()?
  let lock_path = source / "Cargo.lock"
  lock_path.write(
    lock.replace(from: "source = \"registry+https://github.com/rust-lang/crates.io-index\"",
                 with: "source = \"git+https://example.invalid/x\""))?
  match inventory_lib.inspect_source(source) {
    Ok(_) => test.fail("a Cargo git dependency passed the inventory")
    Err(_) => {}
  }
}
