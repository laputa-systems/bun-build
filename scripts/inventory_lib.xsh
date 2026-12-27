##! Executable inventory of the pinned Bun build's inputs and host-tool assumptions.

use common
use hashing

## One vendored native dependency pin.
export type NativeDependency = {name: Str, repository: Str, commit: Str, build: Str, patches: List[Str]}

## The native dependencies the pinned Bun source builds.
export const NATIVE_DEPENDENCIES: List[NativeDependency] = [
  NativeDependency(name: "boringssl", repository: "oven-sh/boringssl",
    commit: "3b0ec9f1c48faf732ff266a876053a503da3cb2d", build: "direct", patches: [
      "patches/boringssl/ip-name-constraints.patch",
      "patches/boringssl/credentials-inherit-sigalgs.patch",
      "patches/boringssl/record-buffer-allocator.patch",
      "patches/boringssl/psk-cipher-aliases.patch",
    ]),
  NativeDependency(name: "highway", repository: "google/highway",
    commit: "2607d3b5b0113992fe84d3848859eae13b3b52c1", build: "direct",
    patches: [
      "patches/highway/silence-warnings.patch",
      "patches/highway/sve2-requires-sve.patch",
    ]),
  NativeDependency(name: "lolhtml", repository: "oven-sh/lol-html",
    commit: "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e", build: "rust-path", patches: []),
  NativeDependency(name: "lsqpack", repository: "litespeedtech/ls-qpack",
    commit: "91567706c41c0d97ab8dc576873ecd472d7869fa", build: "header-and-lsquic",
    patches: [
      "patches/lsqpack/bss-huff-tables.patch",
      "patches/lsqpack/decode-room-for-bytes-in-hand.patch",
      "patches/lsqpack/accept-empty-field-section.patch",
    ]),
  NativeDependency(name: "lsquic", repository: "litespeedtech/lsquic",
    commit: "f52c00172e04f9b889ab9e28d21e5d1805133cfb", build: "direct",
    patches: [
      "patches/lsquic/versions-to-string.patch",
      "patches/lsquic/allow-no-sni.patch",
      "patches/lsquic/skip-priority-walk.patch",
      "patches/lsquic/hash-nested-iter.patch",
      "patches/lsquic/abort-error-tickable.patch",
      "patches/lsquic/disable-gquic.patch",
      "patches/lsquic/requeue-unsent-coalesced.patch",
      "patches/lsquic/node-quic-accessors.patch",
      "patches/lsquic/coalesce-batch-drop.patch",
      "patches/lsquic/connection-close-pns.patch",
      "patches/lsquic/goaway-accept-uni-streams.patch",
      "patches/lsquic/prq-free-returned-conns.patch",
      "patches/lsquic/goaway-stream-id.patch",
      "patches/lsquic/goaway-first-rejected-id.patch",
      "patches/lsquic/initial-token-length.patch",
      "patches/lsquic/large-header-block.patch",
      "patches/lsquic/tick-once-per-pass.patch",
      "patches/lsquic/tickable-per-connection.patch",
      "patches/lsquic/hold-stream-window.patch",
      "patches/lsquic/going-away-tickable.patch",
      "patches/lsquic/stream-is-finished.patch",
      "patches/lsquic/delayed-uni-streams.patch",
      "patches/lsquic/datagram-ids.patch",
      "patches/lsquic/stop-sending-tickable.patch",
      "patches/lsquic/zero-rtt-header-type.patch",
      "patches/lsquic/stream-send-limit-by-initiator.patch",
      "patches/lsquic/peer-stream-limits.patch",
      "patches/lsquic/mini-conn-ctx.patch",
      "patches/lsquic/local-transport-error.patch",
      "patches/lsquic/reset-keeps-window-update.patch",
      "patches/lsquic/headers-after-buffered-body.patch",
      "patches/lsquic/fin-inside-data-frame.patch",
      "patches/lsquic/stop-sending-after-fin.patch",
      "patches/lsquic/client-not-tickable-until-created.patch",
      "patches/lsquic/handshake-done-ignores-initial-packets.patch",
      "patches/lsquic/http1x-lsxpack-include.patch",
      "patches/lsquic/advisory-tick-queue-never-tickable.patch",
      "patches/lsquic/read-stops-on-filter-error.patch",
      "patches/lsquic/streams-done-before-destroy.patch",
    ]),
  NativeDependency(name: "rust-argon2", repository: "sru-systems/rust-argon2",
    commit: "ed81866f163f0c7026aa6fd8388adf37242eb32a", build: "rust-path",
    patches: [
      "patches/rust-argon2/legacy-low-memory.patch",
      "patches/rust-argon2/fallible-memory.patch",
    ]),
  NativeDependency(name: "tinycc", repository: "oven-sh/tinycc",
    commit: "05f0fafaa3be31e31d7b4b5c17dc60f62c991171", build: "direct",
    patches: [
      "patches/tinycc/tcc.h.patch",
      "patches/tinycc/check-getcwd.patch",
      "patches/tinycc/xcselect-path.patch",
    ]),
]

type PackageExpectation = {entries: Int, integrity: Int, unpinned_workspace_entries: List[Str]}

const PACKAGE_LOCK_EXPECTATIONS: Map[PackageExpectation] = {
  "bun.lock": PackageExpectation(entries: 43, integrity: 42, unpinned_workspace_entries: ["bun-types"]),
  "packages/bun-error/bun.lock": PackageExpectation(entries: 1, integrity: 1, unpinned_workspace_entries: []),
  "src/node-fallbacks/bun.lock": PackageExpectation(entries: 111, integrity: 111, unpinned_workspace_entries: []),
}

const CARGO_EXPECTATIONS: Map[Int] = {
  packages: 313,
  registry: 166,
  git: 0,
  path: 147,
  checksummed_registry: 166,
}

## The ICU version and archive digest selected by the pinned WebKit checkout.
export const ICU_EXPECTATION: Map[Str] = {
  version: "79.1",
  sha256: "06fa63ecb521048f8082f12ad988f6b678d90cbd88aafce24cbc94902b191d99",
}

## The owned tools the build invokes on every target.
export const CONTROLLED_TOOLS: List[Str] = [
  "bun-bootstrap", "cargo", "clang", "clang++", "cmake", "git", "gluon",
  "kache", "ld.lld", "llvm-ar", "llvm-nm", "llvm-objdump", "llvm-readobj",
  "llvm-strip", "rustc",
]

## The host tools whose versions are recorded by doctor.
export const HOST_CONTRACT_TOOLS: List[Str] = [
  "git-remote-https", "python3", "perl", "bash", "make", "patch", "tar", "sha256sum",
]

## The optional or unsupported host tools recorded in the inventory.
export const OPTIONAL_OR_UNSUPPORTED_TOOLS: List[Str] = ["nasm", "npm", "pkg-config"]

proc text_of(value: Any, what: Str) -> Result[Str, Error] {
  match value {
    text is Str => Ok(text)
    else => Err(error.failure(f"{what} must be a string"))
  }
}

proc map_of(value: Any, what: Str) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => Err(error.failure(f"{what} must be an object"))
  }
}

proc field_text(fields: Map[Any], key: Str, what: Str) -> Result[Str, Error] {
  text_of(fields.get(key) ?? null, f"{what}.{key}")
}

proc field_int(fields: Map[Any], key: Str, what: Str) -> Result[Int, Error] {
  match fields.get(key) ?? null {
    number is Int => Ok(number)
    else => Err(error.failure(f"{what}.{key} must be an integer"))
  }
}

## Parse a Bun lock file, whose JSON has trailing commas.
export proc parse_bun_lock(path: Path) -> Result[Map[Any], Error] {
  let text = path.read_text()?
  let cleaned = rx",\s*([}\]])".replace(text, with: r"${1}")
  match json.decode(cleaned) {
    Ok(value) => map_of(value, f"{path}")
    Err(failure) => Err(error.failure(f"cannot parse {path}: {failure.message}"))
  }
}

proc expect(condition: Bool, message: Str) -> Result[Unit, Error] {
  return Err(error.failure(message)) when !condition
  Ok()
}

proc validate_native_dependencies(source: Path) -> Result[List[Map[Any]], Error] {
  var result: List[Map[Any]] = []
  for dep in NATIVE_DEPENDENCIES {
    let script = source / "scripts" / "build" / "deps" / f"{dep.name}.ts"
    expect(common.is_file(script), f"missing dependency definition {script}")?
    let text = script.read_text()?
    expect(dep.commit in text, f"{dep.name} commit is not in {script}")?
    expect(dep.repository in text, f"{dep.name} repository is not in {script}")?
    for patch in dep.patches {
      expect(patch in text, f"{dep.name} patch {patch} is not in {script}")?
      expect(common.is_file(source / patch), f"missing patch file {source / patch}")?
    }
    var entry: Map[Any] = {}
    entry = entry.set("name", dep.name)
    entry = entry.set("repository", dep.repository)
    entry = entry.set("commit", dep.commit)
    entry = entry.set("build", dep.build)
    entry = entry.set("patches", dep.patches)
    result += [entry]
  }
  Ok(result)
}

proc cargo_facts(source: Path) -> Result[Map[Any], Error] {
  let path = source / "Cargo.lock"
  let document = match toml.decode(path.read_text()?) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot parse {path}: {failure.message}")) }
  }
  let root = map_of(document, f"{path}")?
  let packages = match (root.get("package") ?? null).require(List[Any]) {
    Ok(items) => items
    Err(_) => { return Err(error.failure(f"{path}: package must be an array of tables")) }
  }
  var registry_count = 0
  var git_count = 0
  var path_count = 0
  var checksummed = 0
  for item in packages {
    let entry = map_of(item, f"{path}: package entry")?
    let origin = match entry.get("source") ?? null {
      text is Str => text
      else => ""
    }
    if origin.starts_with("registry+") {
      registry_count += 1
      if "checksum" in entry {
        checksummed += 1
      }
    }
    if origin.starts_with("git+") {
      git_count += 1
    }
    if "source" not in entry {
      path_count += 1
    }
  }
  var facts: Map[Any] = {}
  facts = facts.set("lockfile", "Cargo.lock")
  facts = facts.set("sha256", hashing.sha256_file(path)?)
  facts = facts.set("packages", packages.len())
  facts = facts.set("registry", registry_count)
  facts = facts.set("git", git_count)
  facts = facts.set("path", path_count)
  facts = facts.set("checksummed_registry", checksummed)
  let found = {
    packages: packages.len(),
    registry: registry_count,
    git: git_count,
    path: path_count,
    checksummed_registry: checksummed,
  }
  for key in CARGO_EXPECTATIONS.keys() {
    let actual = found.get(key)?
    let wanted = CARGO_EXPECTATIONS.get(key)?
    let shown = json.encode(facts)?
    expect(actual == wanted, f"Cargo inventory changed: {shown}")?
  }
  Ok(facts)
}

proc package_facts(source: Path) -> Result[List[Map[Any]], Error] {
  var result: List[Map[Any]] = []
  for relative in PACKAGE_LOCK_EXPECTATIONS.keys() {
    let expected = PACKAGE_LOCK_EXPECTATIONS.get(relative)?
    let path = source / relative
    let document = parse_bun_lock(path)?
    let packages = map_of(document.get("packages") ?? null, f"{path}: packages")?
    var without_integrity: List[Str] = []
    for {key: name, value: entry} in packages {
      let pinned = match entry {
        items is List[Any] => items.len() > 3 and (match items[3] {
          text is Str => text != ""
          else => false
        })
        else => false
      }
      if !pinned {
        without_integrity += [name]
      }
    }
    without_integrity = without_integrity |> sort |> collect()
    let entries = packages.len()
    let integrity = entries - without_integrity.len()
    let listed = without_integrity.join(separator: ", ")
    let shown = f"{path}: {entries} entries, {integrity} integrity, {listed}"
    expect(entries == expected.entries, f"bun package inventory changed for {relative}: {shown}")?
    expect(integrity == expected.integrity, f"bun package inventory changed for {relative}: {shown}")?
    expect(without_integrity == expected.unpinned_workspace_entries,
      f"bun package inventory changed for {relative}: {shown}")?
    var facts: Map[Any] = {}
    facts = facts.set("lockfile", relative)
    facts = facts.set("sha256", hashing.sha256_file(path)?)
    facts = facts.set("entries", entries)
    facts = facts.set("integrity", integrity)
    facts = facts.set("unpinned_workspace_entries", without_integrity)
    result += [facts]
  }
  Ok(result)
}

proc generator_facts(source: Path) -> Result[Map[Any], Error] {
  let webkit_script = source / "scripts" / "build" / "deps" / "webkit.ts"
  let text = webkit_script.read_text()?
  let perl = rx"(?:\[\s*|\b)perl\b".find(text).len()
  let offlineasm = "cfg.bun," in text and "join(offlineasm, \"asm.ts\")" in text
  let python = rx"(?:\[\s*|\b)python\b".find(text).len()
  expect(perl >= 2, "WebKit inventory lost perl generator use")?
  expect(offlineasm, "WebKit inventory lost the Bun offlineasm generator")?
  expect(python >= 10, "WebKit inventory lost python generator use")?
  let configure = (source / "scripts" / "build" / "configure.ts").read_text()?
  expect("findSystemTool(\"perl\")" in configure, "configure no longer validates perl")?
  var facts: Map[Any] = {}
  facts = facts.set("perl_mentions", perl)
  facts = facts.set("offlineasm_runtime", "bootstrap-bun")
  facts = facts.set("python_mentions", python)
  facts = facts.set("python_executable", "python3 on Unix hosts")
  facts = facts.set("scripts_are_pinned_by_source_commit", true)
  facts = facts.set("interpreters_are_host_contracts_not_owned_inputs", true)
  Ok(facts)
}

proc host_tools() -> List[Map[Any]] {
  let entries = [
    {name: "git-remote-https", use: "HTTPS transport for the pinned WebKit source"},
    {name: "python3", use: "WebKit unified-source and JavaScriptCore generator scripts"},
    {name: "perl", use: "JavaScriptCore create_hash_table LUT generation"},
    {name: "bash", use: "ICU source-build helper when Linux ICU is built locally"},
    {name: "make", use: "ICU's own configure-generated makefiles"},
    {name: "patch", use: "ICU's WebKit patch application"},
    {name: "tar", use: "source archive extraction and ICU extraction"},
    {name: "sha256sum", use: "ICU archive verification in the upstream helper"},
  ]
  var result: List[Map[Any]] = []
  for entry in entries {
    var row: Map[Any] = {}
    row = row.set("name", entry.name)
    row = row.set("use", entry.use)
    row = row.set("pin_state", "host-contract")
    result += [row]
  }
  result
}

proc optional_tools() -> List[Map[Any]] {
  let entries = [
    {name: "nasm", use: "BoringSSL win-x64 assembly only"},
    {name: "npm", use: "alternative package-manager mode; production uses bun"},
    {name: "pkg-config", use: "CI image provisioning, not a generated Bun build edge"},
  ]
  var result: List[Map[Any]] = []
  for entry in entries {
    var row: Map[Any] = {}
    row = row.set("name", entry.name)
    row = row.set("use", entry.use)
    row = row.set("supported_target_need", false)
    result += [row]
  }
  result
}

proc sha256(path: Path) -> Result[Str, Error] {
  hashing.sha256_file(path)
}

## Inventory every pinned dependency and host assumption in one Bun source tree.
export proc inspect_source(source: Path) -> Result[Map[Any], Error] {
  if !common.is_dir(source) {
    return Err(error.failure(f"Bun source tree is missing: {source}"))
  }
  let cargo_toml = source / "Cargo.toml"
  let workspace = cargo_toml.read_text()?
  expect("rust-argon2 = { path = \"vendor/rust-argon2\" }" in workspace,
    "rust-argon2 is not a Cargo path dependency")?
  expect("lol_html = { path = \"vendor/lolhtml\" }" in workspace,
    "lol_html is not a Cargo path dependency")?
  let sqlite = source / "src" / "jsc" / "bindings" / "sqlite" / "sqlite3.c"
  expect(common.is_file(sqlite), f"missing in-tree sqlite amalgamation: {sqlite}")?
  var sqlite_entry: Map[Any] = {}
  sqlite_entry = sqlite_entry.set("name", "sqlite")
  sqlite_entry = sqlite_entry.set("path", "src/jsc/bindings/sqlite/sqlite3.c")
  sqlite_entry = sqlite_entry.set("sha256", sha256(sqlite)?)
  var icu: Map[Any] = {}
  for key in ICU_EXPECTATION.keys() {
    icu = icu.set(key, ICU_EXPECTATION.get(key)?)
  }
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  document = document.set("native_dependencies", validate_native_dependencies(source)?)
  document = document.set("in_tree_dependencies", [sqlite_entry])
  document = document.set("cargo", cargo_facts(source)?)
  document = document.set("bun_packages", package_facts(source)?)
  document = document.set("webkit_icu", icu)
  document = document.set("generator_evidence", generator_facts(source)?)
  document = document.set("controlled_tools", CONTROLLED_TOOLS)
  document = document.set("host_contract_tools", host_tools())
  document = document.set("optional_or_unsupported_tools", optional_tools())
  Ok(document)
}
