##! Verified toolchain preparation and native doctor probes.

use common
use elf_file
use fetch_lib
use hashing
use inventory_lib
use locks
use process_lib
use product_lib
use safe_extract
use tool_install

## The macOS deployment target recorded in manifests and binary checks.
export const MACOS_DEPLOYMENT_TARGET = "13.0"

type PatchEntry = {path: Path, content: Str}
type ToolProbe = {name: Str, args: List[Str]}

proc copy_preserve(source: Path, destination: Path) -> Result[Unit, Error] {
  destination.parent().mkdir(parents: true)?
  let _ = fs.copy_file(source, destination, overwrite: true)?
  let mode = fs.stat(source, follow_symlinks: false)?.mode.bit_and(0o7777)
  destination.chmod(mode)?
  Ok(())
}

proc merge_tree(source: Path, destination: Path) -> Result[Unit, Error] {
  destination.mkdir(parents: true)?
  for child in fs.children(source)? |> collect() {
    let target = destination / child.name
    if child.kind == "dir" {
      merge_tree(child.path, target)?
    } else {
      child.path.rename(to: target, overwrite: true)?
    }
  }
  Ok()
}

proc replace_tree(payload: Path, destination: Path) -> Result[Unit, Error] {
  destination.parent().mkdir(parents: true)?
  if (destination.exists() ?? false) or (destination.is_symlink() ?? false) {
    destination.remove()?
  }
  payload.rename(to: destination, overwrite: true)?
  Ok()
}

## Extract a tar archive into `destination`.
export proc extract_tar(
  archive: Path,
  destination: Path,
  strip_one: Bool = true,
  merge: Bool = false,
) -> Result[Unit, Error] {
  destination.parent().mkdir(parents: true)?
  let staging = fs.tempdir_in(destination.parent())?
  defer { let _ = staging.close() }
  let tree = staging.host_path()? / "tree"
  match safe_extract.extract(archive, tree) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(f"cannot extract {archive}: {failure.message}")) }
  }
  let entries = fs.children(tree)? |> collect()
  var payload = tree
  if strip_one and entries.len() == 1 and entries[0].kind == "dir" {
    payload = entries[0].path
  }
  if merge {
    destination.mkdir(parents: true)?
    merge_tree(payload, destination)?
  } else {
    replace_tree(payload, destination)?
  }
  Ok()
}

## Extract a zip archive into `destination`.
export proc extract_zip(archive: Path, destination: Path) -> Result[Unit, Error] {
  destination.parent().mkdir(parents: true)?
  let staging = fs.tempdir_in(destination.parent())?
  defer { let _ = staging.close() }
  let tree = staging.host_path()? / "tree"
  match safe_extract.extract(archive, tree) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(f"cannot extract {archive}: {failure.message}")) }
  }
  let entries = fs.children(tree)? |> collect()
  var payload = tree
  if entries.len() == 1 and entries[0].kind == "dir" {
    payload = entries[0].path
  }
  replace_tree(payload, destination)?
  Ok()
}

proc stamp_valid(path: Path, identity: Str) -> Bool {
  if !common.is_dir(path) {
    return false
  }
  let stamp = path / ".buildsys-identity"
  if !common.is_file(stamp) {
    return false
  }
  (stamp.read_text() ?? "") == identity + "\n"
}

proc prepare_target(destination: Path, identity: Str, kind: Str) -> Result[Bool, Error] {
  if stamp_valid(destination, identity) {
    return Ok(true)
  }
  if (destination.exists() ?? false) or (destination.is_symlink() ?? false) {
    if (destination.is_symlink() ?? false) or !(destination.is_dir() ?? false) {
      return Err(error.failure(f"refusing to replace non-directory {kind} output: {destination}"))
    }
    destination.remove()?
  }
  destination.parent().mkdir(parents: true)?
  Ok(false)
}

proc write_stamp(path: Path, identity: Str) -> Result[Unit, Error] {
  (path / ".buildsys-identity").write(identity + "\n")?
  Ok()
}

proc sha256_file(path: Path) -> Result[Str, Error] {
  hashing.sha256_file(path)
}

proc run_ok(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
  stdin: Bytes? = null,
) -> Result[process_lib.RunResult, Error] {
  process_lib.run_checked(command, cwd:, env:, stdin:)
}

proc output_text(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
) -> Result[Str, Error] {
  process_lib.output_text(command, cwd:, env:)
}

proc output_first_line(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
) -> Result[Str, Error] {
  let text = output_text(command, cwd:, env:)?
  let lines = text.lines()
  if lines.len() == 0 {
    return Err(error.failure("command printed no output"))
  }
  Ok(lines[0])
}

## The pinned inputs of one target, keyed by input name.
export proc input_paths(root: Path, triple: Str) -> Result[Map[Path], Error] {
  let ready = fetch_lib.fetch_target(root, triple)?
  let records = ready.get("inputs")?.require(List[Any])?
  var paths: Map[Path] = {}
  for item in records {
    let fields = item.require(Map[Any])?
    let name = fields.get("name")?.require(Str)?
    let relative = fields.get("path")?.require(Str)?
    paths = paths.set(name, root / relative)
  }
  Ok(paths)
}

## Prepare the pinned Rust components.
export proc prepare_rust(root: Path, triple: Str, inputs: Map[Path]) -> Result[Path, Error] {
  let names = [f"rust-rustc-{triple}", f"rust-cargo-{triple}", f"rust-std-{triple}", "rust-src"]
  var missing: List[Str] = []
  for name in names {
    if name not in inputs {
      missing += [name]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(f"missing Rust inputs: {listed}"))
  }
  var identity_parts: List[Str] = []
  for name in names {
    identity_parts += [f"{name}:{sha256_file(inputs.get(name)?)?}"]
  }
  let identity = identity_parts.join(separator: "\n")
  let digest = hash.sha256(bytes.from_text(identity)).hex()[0..16]
  let destination = root / ".work" / "toolchain" / "rust" / triple / digest
  if prepare_target(destination, identity, "toolchain")? {
    install_host_unwinder(destination, triple)?
    return Ok(destination)
  }
  destination.mkdir(parents: true)?
  let pid = process.current_pid()?
  for name in names {
    let unpacked = destination.parent() / f".component-{name}.{pid}"
    if unpacked.exists() ?? false {
      unpacked.remove()?
    }
    extract_tar(inputs.get(name)?, unpacked)?
    var components: List[Path] = []
    for child in fs.children(unpacked)? |> collect() {
      if child.kind == "dir" {
        components += [child.path]
      }
    }
    if components.len() != 1 {
      return Err(error.failure(f"Rust component archive {name} does not have one payload directory"))
    }
    merge_tree(components[0], destination)?
    if unpacked.exists() ?? false {
      unpacked.remove()?
    }
  }
  for relative in ["bin/rustc", "bin/cargo", "lib/rustlib/src/rust/library/Cargo.lock"] {
    if !common.is_file(destination / relative) {
      return Err(error.failure(f"merged Rust toolchain lacks {relative}"))
    }
  }
  install_host_unwinder(destination, triple)?
  write_stamp(destination, identity)?
  Ok(destination)
}

# Resolve the `-lgcc_s` that rustc passes when it links a proc macro on a musl host.
# glibc hosts have no musl libgcc_s, so the name maps to the owned LLVM's static libunwind.
proc install_host_unwinder(rust: Path, triple: Str) -> Result[Unit, Error] {
  if !triple.ends_with("linux-musl") {
    return Ok()
  }
  let library = rust / "lib" / "rustlib" / triple / "lib" / "libgcc_s.so"
  write_if_changed(library, bytes.from_text("INPUT(-lunwind)\n"))?
  Ok()
}

## Prepare the bootstrap Bun executable.
export proc prepare_bootstrap_bun(root: Path, triple: Str, inputs: Map[Path]) -> Result[Path, Error] {
  let name = f"bun-bootstrap-{triple}"
  if name not in inputs {
    return Err(error.failure(f"missing bootstrap input {name}"))
  }
  let archive = inputs.get(name)?
  let identity = sha256_file(archive)?
  let destination = root / ".work" / "toolchain" / "bun-bootstrap" / triple / identity[0..16]
  if !prepare_target(destination, identity, "toolchain")? {
    extract_zip(archive, destination)?
    if !common.is_file(destination / "bun") {
      return Err(error.failure(f"bootstrap archive has no bun executable at its root: {archive}"))
    }
    write_stamp(destination, identity)?
  }
  let executable = destination / "bun"
  common.ensure_executable(executable)?
  Ok(executable)
}

## Prepare the pinned Ninja differential oracle.
export proc prepare_ninja(root: Path, triple: Str, inputs: Map[Path]) -> Result[Path, Error] {
  let name = f"ninja-oracle-{triple}"
  if name not in inputs {
    return Err(error.failure(f"missing Ninja oracle input {name}"))
  }
  if triple.ends_with("linux-musl") {
    return prepare_musl_ninja_oracle(root, triple, inputs)
  }
  let archive = inputs.get(name)?
  let identity = sha256_file(archive)?
  let destination = root / ".work" / "toolchain" / "ninja-oracle" / triple / identity[0..16]
  if !prepare_target(destination, identity, "toolchain")? {
    extract_zip(archive, destination)?
    if !common.is_file(destination / "ninja") {
      return Err(error.failure(f"Ninja archive has no ninja executable at its root: {archive}"))
    }
    write_stamp(destination, identity)?
  }
  let executable = destination / "ninja"
  common.ensure_executable(executable)?
  Ok(executable)
}

## Build the musl-capable Ninja proportionate oracle.
export proc prepare_musl_ninja_oracle(root: Path, triple: Str, inputs: Map[Path]) -> Result[Path, Error] {
  if "ninja-src" not in inputs {
    return Err(error.failure("missing upstream Ninja source input ninja-src"))
  }
  let source_archive = inputs.get("ninja-src")?
  let llvm_bin = owned_tool_bin(root, "llvm", triple)?
  let cmake_bin = owned_tool_bin(root, "cmake", triple)?
  let sysroot = prepare_musl_sysroot(root, triple, inputs, llvm_bin)?
  let make = match process.which("make") {
    Ok(path) => path.display()
    Err(_) => { return Err(error.failure("missing host build tool make for the musl Ninja oracle")) }
  }
  let compiler = llvm_bin / "clang"
  let cxx = llvm_bin / "clang++"
  let clang_version = output_first_line([compiler, "--version"])?
  let cmake_version = output_first_line([cmake_bin / "cmake", "--version"])?
  let floor_flags = product_lib.cflags(triple)?
  let floor = floor_flags.join(separator: " ")
  let identity = [
    f"source:{sha256_file(source_archive)?}",
    f"clang:{clang_version}",
    f"cmake:{cmake_version}",
    f"sysroot:{sysroot.name()}",
    f"triple:{triple}",
    f"cpu-floor:{floor}",
  ].join(separator: "\n")
  let digest = hash.sha256(bytes.from_text(identity)).hex()[0..16]
  let destination = root / ".work" / "toolchain" / "ninja-oracle" / triple / f"musl-{digest}"
  if !prepare_target(destination, identity, "toolchain")? {
    let source = destination / "source"
    let build = destination / "build"
    destination.mkdir(parents: true)?
    extract_tar(source_archive, source)?
    let target_flags = [f"--target={triple}", f"--sysroot={sysroot}"] + floor_flags
    let joined_flags = target_flags.join(separator: " ")
    let configure: List[Any] = [
      cmake_bin / "cmake",
      "-S", source,
      "-B", build,
      "-DCMAKE_BUILD_TYPE=Release",
      "-DBUILD_TESTING=OFF",
      f"-DCMAKE_C_COMPILER={compiler}",
      f"-DCMAKE_CXX_COMPILER={cxx}",
      f"-DCMAKE_C_FLAGS={joined_flags}",
      f"-DCMAKE_CXX_FLAGS={joined_flags}",
      f"-DCMAKE_EXE_LINKER_FLAGS={joined_flags}",
      f"-DCMAKE_MAKE_PROGRAM={make}",
    ]
    var env = process_lib.current_environment()?
    let old_path = process_lib.environment_get(env, "PATH") ?? ""
    env = process_lib.environment_set(env, "PATH", f"{llvm_bin}:{cmake_bin}:{old_path}")
    let _ = run_ok(configure, env: env)?
    let _ = run_ok([make, "-C", build, "-j2", "ninja"], env: env)?
    let built = build / "ninja"
    if !common.is_file(built) {
      return Err(error.failure("CMake did not produce the musl Ninja oracle"))
    }
    copy_preserve(built, destination / "ninja")?
    let version = output_text([destination / "ninja", "--version"])?
    if version != "1.13.2" {
      return Err(error.failure(f"musl Ninja oracle reported version {version}, expected 1.13.2"))
    }
    let interpreter = elf_interpreter(destination / "ninja")
    let expected_loader = if triple.starts_with("x86_64-") {
      "/lib/ld-musl-x86_64.so.1"
    } else {
      "/lib/ld-musl-aarch64.so.1"
    }
    if interpreter != expected_loader {
      let shown = interpreter ?? "none"
      return Err(error.failure(f"musl Ninja oracle has unexpected ELF interpreter {shown}"))
    }
    write_stamp(destination, identity)?
  }
  let executable = destination / "ninja"
  common.ensure_executable(executable)?
  Ok(executable)
}

## Extract the kache client and engine executables.
export proc prepare_kache(root: Path, triple: Str, inputs: Map[Path]) -> Result[Map[Path], Error] {
  var result: Map[Path] = {}
  for product in ["kache", "kache-engine"] {
    let name = f"{product}-{triple}"
    if name not in inputs {
      return Err(error.failure(f"missing cache input {name}"))
    }
    let archive = inputs.get(name)?
    let identity = sha256_file(archive)?
    let destination = root / ".work" / "toolchain" / product / triple / identity[0..16]
    if !prepare_target(destination, identity, "toolchain")? {
      extract_tar(archive, destination)?
      let member = common.drop_suffix(archive.name(), ".tar.xz")
      if !common.is_file(destination / member) {
        return Err(error.failure(f"{product} archive has no member {member}: {archive}"))
      }
      (destination / member).rename(to: destination / product, overwrite: true)?
      write_stamp(destination, identity)?
    }
    let executable = destination / product
    common.ensure_executable(executable)?
    result = result.set(product, executable)
  }
  var combined_parts: List[Str] = []
  for product in result.keys() |> sort |> collect() {
    combined_parts += [f"{product}:{result.get(product)?.display()}"]
  }
  let combined_identity = combined_parts.join(separator: "\n")
  let combined_digest = hash.sha256(bytes.from_text(combined_identity)).hex()[0..16]
  let suite = root / ".work" / "toolchain" / "kache-suite" / triple / combined_digest
  if !prepare_target(suite, combined_identity, "toolchain")? {
    suite.mkdir(parents: true)?
    for product in result.keys() |> sort |> collect() {
      let target = suite / product
      copy_preserve(result.get(product)?, target)?
      common.ensure_executable(target)?
    }
    write_stamp(suite, combined_identity)?
  }
  var published: Map[Path] = {}
  for product in result.keys() |> sort |> collect() {
    published = published.set(product, suite / product)
  }
  Ok(published)
}

## The Bun source patches applied in order.
export const BUN_PATCHES: List[Str] = ["controlled-ninja.patch", "cpu-floor.patch", "musl-openpty.patch", "owned-tool-help.patch"]

## Extract and patch the pinned Bun source tree.
export proc prepare_bun_source(root: Path, triple: Str, inputs: Map[Path]) -> Result[Path, Error] {
  if "bun" not in inputs {
    return Err(error.failure("missing pinned Bun source archive"))
  }
  let archive = inputs.get("bun")?
  var patches: List[PatchEntry] = []
  for name in BUN_PATCHES {
    let patch = root / "patches" / "bun" / name
    if !common.is_file(patch) {
      return Err(error.failure(f"Bun patch is missing: {patch}"))
    }
    patches += [PatchEntry(path: patch, content: patch.read_text()?.replace("\r\n", with: "\n"))]
  }
  var identity = sha256_file(archive)?
  for pair in patches {
    identity += "\n" + hash.sha256(bytes.from_text(pair.content)).hex()
  }
  let short = hash.sha256(bytes.from_text(identity)).hex()[0..16]
  let destination = root / ".work" / "src" / f"bun-{short}"
  if !prepare_target(destination, identity, "source")? {
    extract_tar(archive, destination)?
    if !common.is_file(destination / "scripts" / "build.ts") {
      return Err(error.failure(f"extracted Bun source lacks scripts/build.ts: {destination}"))
    }
    let git = owned_tool_bin(root, "git", triple)? / "git"
    for pair in patches {
      let result = process_lib.run_capture(
        [git, "apply", "--no-index", "-p1", "-"], cwd: destination, stdin: bytes.from_text(pair.content))?
      if result.code != 0 {
        return Err(error.failure(f"Bun patch failed: {pair.path}\n{result.stderr.decode_lossy()}"))
      }
    }
    let patched = destination / "scripts" / "build" / "ninja-release.ts"
    if !("BUN_BUILD_NINJA" in patched.read_text()?) {
      return Err(error.failure("Bun executor-selection patch did not install BUN_BUILD_NINJA"))
    }
    let cpu_flags = (destination / "scripts" / "build" / "flags.ts").read_text()?
    if "\"-march=nehalem\"" in cpu_flags
       or !("\"-march=x86-64-v3\", \"-madx\", \"-maes\", \"-mpclmul\"" in cpu_flags) {
      return Err(error.failure("Bun CPU-floor patch did not replace the Nehalem x64 target"))
    }
    write_stamp(destination, identity)?
  }
  Ok(destination)
}

const DEP_PATCHES: Map[List[Str]] = {
  highway: ["patches/highway/silence-warnings.patch", "patches/highway/sve2-requires-sve.patch"],
  lsqpack: ["patches/lsqpack/bss-huff-tables.patch", "patches/lsqpack/decode-room-for-bytes-in-hand.patch"],
  lsquic: [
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
    "patches/lsquic/http1x-lsxpack-include.patch",
  ],
  "rust-argon2": ["patches/rust-argon2/legacy-low-memory.patch", "patches/rust-argon2/fallible-memory.patch"],
  tinycc: ["patches/tinycc/tcc.h.patch"],
}

proc patch_paths_for(dep: Str) -> List[Str] {
  if dep in DEP_PATCHES {
    return DEP_PATCHES.get(dep)?
  }
  []
}

## The short identity of one vendored source tree and its patches.
export proc vendored_source_identity(commit: Str, patch_contents: List[Str]) -> Result[Str, Error] {
  var chunks: List[Bytes] = [bytes.from_text(commit)]
  for content in patch_contents {
    chunks += [bytes.from_text("\u{0}")]
    chunks += [bytes.from_text(content.replace("\r\n", with: "\n"))]
  }
  Ok(hash.sha256(bytes.concat(chunks)?).hex()[0..16])
}

proc extract_archive_name(url: Str) -> Str {
  let path = common.url_path(url)
  let pieces = path.split(separator: "/")
  pieces[pieces.len() - 1]
}

## Extract and patch the vendored dependency sources inside the Bun tree.
export proc prepare_vendored_sources(root: Path, triple: Str, source: Path) -> Result[Map[Path], Error] {
  let raw = match json.decode((root / "sources.lock.json").read_text()?) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read sources.lock.json: {failure.message}")) }
  }
  let document = raw.require(Map[Any])?
  let items = match (document.get("inputs") ?? null).require(List[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("sources.lock.json: inputs must be a list")) }
  }
  let git = owned_tool_bin(root, "git", triple)? / "git"
  var prepared: Map[Path] = {}
  for item_value in items {
    let item = item_value.require(Map[Any])?
    let name = match item.get("name") ?? null {
      text is Str => text
      else => ""
    }
    if !name.starts_with("dep-") {
      continue
    }
    let dep = common.drop_prefix(name, "dep-")
    let sha = item.get("sha256")?.require(Str)?
    let url = item.get("url")?.require(Str)?
    let archive = root / ".work" / "downloads" / sha / extract_archive_name(url)
    if !common.is_file(archive) {
      return Err(error.failure(f"verified dependency archive is missing: {archive}"))
    }
    let patch_paths: List[Path] = [source / patch for patch in patch_paths_for(dep)]
    var patch_contents: List[Str] = []
    for patch in patch_paths {
      if !common.is_file(patch) {
        return Err(error.failure(f"dependency patch is missing: {patch}"))
      }
      patch_contents += [patch.read_text()?]
    }
    let revision = match item.get("revision") ?? null {
      text is Str => text
      else => ""
    }
    let commit = if revision != "" {
      revision
    } else {
      common.drop_suffix(extract_archive_name(url), ".tar.gz")
    }
    let identity = vendored_source_identity(commit, patch_contents)?
    let destination = source / "vendor" / dep
    let reference = destination / ".ref"
    if common.is_file(reference) and reference.read_text()?.trim() == identity {
      prepared = prepared.set(dep, destination)
      continue
    }
    if (destination.exists() ?? false) or (destination.is_symlink() ?? false) {
      if (destination.is_symlink() ?? false) or !(destination.is_dir() ?? false) {
        return Err(error.failure(f"refusing to replace non-directory vendored source: {destination}"))
      }
      destination.remove()?
    }
    extract_tar(archive, destination)?
    for index in range(patch_paths.len()) {
      let patch = patch_paths[index]
      let content = patch_contents[index].replace("\r\n", with: "\n")
      let result = process_lib.run_capture(
        [git, "apply", "--ignore-whitespace", "--ignore-space-change", "--no-index", "-"],
        cwd: destination, stdin: bytes.from_text(content))?
      if result.code != 0 {
        return Err(error.failure(f"patch failed for {dep}: {patch}\n{result.stderr.decode_lossy()}"))
      }
    }
    reference.write(identity + "\n")?
    prepared = prepared.set(dep, destination)
  }
  Ok(prepared)
}

## Fetch the Cargo registry into a checkout-local home.
export proc prepare_cargo_registry(root: Path, triple: Str, rust: Path, source: Path) -> Result[Path, Error] {
  let cargo_home = root / ".work" / "cargo-home" / triple
  cargo_home.mkdir(parents: true)?
  let lockfiles = [source / "Cargo.lock", rust / "lib" / "rustlib" / "src" / "rust" / "library" / "Cargo.lock"]
  var parts: List[Str] = []
  for lockfile in lockfiles {
    if !common.is_file(lockfile) {
      return Err(error.failure(f"missing Cargo lockfile: {lockfile}"))
    }
    parts += [f"{lockfile}:{sha256_file(lockfile)?}"]
  }
  let identity = parts.join(separator: "\n")
  let stamp = cargo_home / ".buildsys-fetch-complete"
  if common.is_file(stamp) and (stamp.read_text() ?? "") == identity + "\n" {
    return Ok(cargo_home)
  }
  let cargo = rust / "bin" / "cargo"
  var env = process_lib.current_environment()?
  let old_path = process_lib.environment_get(env, "PATH") ?? ""
  env = process_lib.environment_set(env, "CARGO_HOME", cargo_home.display())
  env = process_lib.environment_set(env, "RUSTC", (rust / "bin" / "rustc").display())
  let rust_bin = (rust / "bin").display()
  env = process_lib.environment_set(env, "PATH", f"{rust_bin}:{old_path}")
  for manifest in [source / "Cargo.toml", rust / "lib" / "rustlib" / "src" / "rust" / "library" / "Cargo.toml"] {
    let _ = run_ok([cargo, "fetch", "--locked", "--manifest-path", manifest], env: env)?
  }
  stamp.write(identity + "\n")?
  Ok(cargo_home)
}

## Install the Bun workspace packages into a checkout-local cache.
export proc prepare_bun_packages(root: Path, triple: Str, bun: Path, source: Path) -> Result[Path, Error] {
  let cache = root / ".work" / "bun-install-cache" / triple
  cache.mkdir(parents: true)?
  let package_dirs = [source, source / "packages" / "bun-error", source / "src" / "node-fallbacks"]
  let lockfiles = [directory / "bun.lock" for directory in package_dirs]
  for directory in package_dirs {
    if !common.is_file(directory / "package.json") or !common.is_file(directory / "bun.lock") {
      return Err(error.failure(f"missing package.json or bun.lock in {directory}"))
    }
  }
  var parts: List[Str] = []
  for lockfile in lockfiles {
    parts += [f"{lockfile}:{sha256_file(lockfile)?}"]
  }
  let identity = parts.join(separator: "\n") + f"\nbootstrap:{sha256_file(bun)?}"
  let stamp = cache / ".buildsys-install-complete"
  let sentinels = [
    source / "node_modules" / ".bin" / "esbuild",
    source / "packages" / "bun-error" / "node_modules" / "preact",
    source / "src" / "node-fallbacks" / "node_modules" / "assert",
  ]
  var all_present = true
  for sentinel in sentinels {
    if !(sentinel.exists() ?? false) {
      all_present = false
    }
  }
  if common.is_file(stamp) and (stamp.read_text() ?? "") == identity + "\n" and all_present {
    return Ok(cache)
  }
  var env = process_lib.current_environment()?
  env = process_lib.environment_set(env, "BUN_INSTALL_CACHE_DIR", cache.display())
  for directory in package_dirs {
    let _ = run_ok([bun, "install", "--frozen-lockfile", "--cache-dir", cache], cwd: directory, env: env)?
  }
  var missing: List[Str] = []
  for sentinel in sentinels {
    if !(sentinel.exists() ?? false) {
      missing += [sentinel.display()]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(
      f"bun install did not materialize expected package outputs: {listed}"))
  }
  stamp.write(identity + "\n")?
  Ok(cache)
}

## The prepared language inputs of one Bun build.
export type LanguageInputs = {
  rust: Path,
  bootstrap_bun: Path,
  source: Path,
  cargo_home: Path,
  inventory: Path,
  bun_install_cache: Path,
  vendor: Map[Path],
}

## Prepare every language input of one Bun build and write its inventory.
export proc prepare_language_inputs(root: Path, triple: Str) -> Result[LanguageInputs, Error] {
  let inputs = input_paths(root, triple)?
  let rust = prepare_rust(root, triple, inputs)?
  let bun = prepare_bootstrap_bun(root, triple, inputs)?
  let source = prepare_bun_source(root, triple, inputs)?
  let vendored = prepare_vendored_sources(root, triple, source)?
  let inventory_document = inventory_lib.inspect_source(source)?
  let inventory_path = root / ".work" / "inputs" / triple / "inventory.json"
  common.write_json_atomic(inventory_path, inventory_document)?
  let cargo_home = prepare_cargo_registry(root, triple, rust, source)?
  let bun_cache = prepare_bun_packages(root, triple, bun, source)?
  Ok(LanguageInputs(
    rust:, bootstrap_bun: bun, source:, cargo_home:, inventory: inventory_path,
    bun_install_cache: bun_cache, vendor: vendored,
  ))
}

proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  tool_install.fetch_release(url, size, dest)
}

## Install one owned tool from the tools lock and return its program directory.
export proc owned_tool_bin(root: Path, tool: Str, triple: Str) -> Result[Path, Error] {
  let lock_path = root / ".github" / "tools.lock.json"
  match tool_install.install(lock_path, tool, root / ".work" / "tools", triple, fetch_release) {
    Ok(directory) => Ok(directory)
    Err(failure) => Err(error.failure(f"{tool}: {failure.message}"))
  }
}

## The Alpine machine name of one target.
export proc musl_machine(triple: Str) -> Result[Str, Error] {
  if triple.starts_with("x86_64-") {
    return Ok("x86_64")
  }
  if triple.starts_with("aarch64-") {
    return Ok("aarch64")
  }
  Err(error.failure(f"no musl machine for {triple}"))
}

## Merge an Alpine kernel-headers archive's include tree into a sysroot.
export proc install_linux_headers(archive: Path, sysroot: Path) -> Result[Unit, Error] {
  let pid = process.current_pid()?
  let staging = sysroot.parent() / f".linux-headers-{pid}"
  if staging.exists() ?? false {
    staging.remove()?
  }
  defer {
    if staging.exists() ?? false {
      let _ = staging.remove()
    }
  }
  extract_tar(archive, staging, strip_one: false)?
  let include = staging / "usr" / "include"
  if !common.is_file(include / "linux" / "fs.h") {
    return Err(error.failure(f"Linux headers archive lacks usr/include/linux/fs.h: {archive}"))
  }
  let _ = fs.copy_tree(include, sysroot / "usr" / "include", parents: true, overwrite: true, follow_symlinks: false)?
  Ok()
}

proc write_if_changed(path: Path, data: Bytes) -> Result[Unit, Error] {
  if path.is_symlink() ?? false {
    return Err(error.failure(f"refusing to replace symbolic link {path}"))
  }
  if common.is_file(path) and (path.read_bytes() ?? bytes.from_text("")) == data {
    return Ok()
  }
  let temporary = path.parent() / f".{path.name()}.tmp"
  temporary.write(data)?
  temporary.rename(to: path, overwrite: true)?
  Ok()
}

proc install_cxx_runtime(llvm_root: Path, sysroot: Path) -> Result[Unit, Error] {
  let lib = sysroot / "usr" / "lib"
  lib.mkdir(parents: true)?
  for name in ["libc++.a", "libunwind.a"] {
    let source = llvm_root / "lib" / name
    if !common.is_file(source) {
      return Err(error.failure(f"owned LLVM lacks {name}"))
    }
    write_if_changed(lib / name, source.read_bytes()?)?
  }
  Ok()
}

## Build the controlled musl sysroot for one Linux target.
export proc prepare_musl_sysroot(
  root: Path,
  triple: Str,
  inputs: Map[Path],
  llvm_bin: Path,
) -> Result[Path, Error] {
  if "musl" not in inputs {
    return Err(error.failure("missing musl source input"))
  }
  let archive = inputs.get("musl")?
  let headers_name = f"linux-headers-{triple}"
  if headers_name not in inputs {
    return Err(error.failure(f"missing Linux kernel headers input {headers_name}"))
  }
  let linux_headers = inputs.get(headers_name)?
  let llvm_root = llvm_bin.parent()
  let floor_flags = product_lib.cflags(triple)?
  let floor = floor_flags.join(separator: " ")
  let archive_sha = sha256_file(archive)?
  let headers_sha = sha256_file(linux_headers)?
  let identity = [triple, archive_sha, headers_sha, llvm_root.display(), floor, "shared-musl-v4"].join(separator: "\n")
  let digest = hash.sha256(bytes.from_text(identity)).hex()[0..16]
  let destination = root / ".work" / "sysroot" / triple / digest
  let source = root / ".work" / "sysroot" / triple / f"musl-source-{digest}"
  if !prepare_target(source, archive_sha, "toolchain")? {
    extract_tar(archive, source)?
    if !common.is_file(source / "configure") {
      return Err(error.failure("musl source archive lacks configure"))
    }
    write_stamp(source, archive_sha)?
  }
  if !prepare_target(destination, identity, "toolchain")? {
    let build = source.parent() / f"build-{digest}"
    if build.exists() ?? false {
      build.remove()?
    }
    build.mkdir(parents: true)?
    let machine = musl_machine(triple)?
    let compiler = llvm_bin / "clang"
    let builtins = (llvm_root / "lib" / "clang").glob(f"*/lib/linux/libclang_rt.builtins-{machine}.a")?
    if builtins.len() != 1 {
      return Err(error.failure(
        f"owned LLVM does not have exactly one compiler-rt builtins archive for {machine}"))
    }
    var env = process_lib.current_environment()?
    env = process_lib.environment_set(env, "CC", f"{compiler} --target={triple}")
    env = process_lib.environment_set(env, "AR", (llvm_bin / "llvm-ar").display())
    env = process_lib.environment_set(env, "RANLIB", (llvm_bin / "llvm-ranlib").display())
    env = process_lib.environment_set(env, "LIBCC", builtins[0].display())
    env = process_lib.environment_set(env, "CFLAGS", floor)
    let _ = run_ok([source / "configure", f"--target={machine}", "--prefix=/usr", "--disable-wrapper"],
      cwd: build, env: env)?
    let jobs_value = process_lib.environment_get(env, "CPU_SLOT_COUNT") ?? ""
    let jobs = if jobs_value == "" { "2" } else { jobs_value }
    let _ = run_ok(["make", "-C", build, f"-j{jobs}"], cwd: build, env: env)?
    let _ = run_ok(["make", "-C", build, f"DESTDIR={destination}", "install"], cwd: build, env: env)?
    let loader = destination / "lib" / f"ld-musl-{machine}.so.1"
    let libc = destination / "usr" / "lib" / "libc.so"
    if common.is_file(libc) {
      loader.parent().mkdir(parents: true)?
      if (loader.is_symlink() ?? false) or (loader.exists() ?? false) {
        loader.remove()?
      }
      copy_preserve(libc, loader)?
    }
    if build.exists() ?? false {
      build.remove()?
    }
    install_linux_headers(linux_headers, destination)?
    if !common.is_file(destination / "usr" / "include" / "stdio.h") {
      return Err(error.failure("musl sysroot lacks stdio.h"))
    }
    if !common.is_file(destination / "usr" / "lib" / "libc.a") {
      return Err(error.failure("musl sysroot lacks libc.a"))
    }
    if !common.is_file(loader) {
      return Err(error.failure(f"musl sysroot lacks {loader.name()}"))
    }
    if !common.is_file(destination / "usr" / "include" / "linux" / "fs.h") {
      return Err(error.failure("musl sysroot lacks linux/fs.h"))
    }
    write_stamp(destination, identity)?
  }
  install_cxx_runtime(llvm_root, destination)?
  Ok(destination)
}

## The normalized host machine name.
export proc native_machine() -> Result[Str, Error] {
  let host = system.uname()?
  let machine = host.machine.lower()
  if machine == "arm64" {
    return Ok("aarch64")
  }
  if machine == "amd64" {
    return Ok("x86_64")
  }
  Ok(machine)
}

## True when `triple` matches the host operating system and machine.
export proc target_is_native(triple: Str) -> Result[Bool, Error] {
  let host = system.uname()?
  let machine = native_machine()?
  if triple.ends_with("linux-musl") {
    return Ok(host.sysname == "Linux" and machine in triple)
  }
  if triple.ends_with("apple-darwin") {
    return Ok(host.sysname == "Darwin" and machine in triple)
  }
  Ok(false)
}

proc compile_probe(cc: Str, source: Path, output: Path, flags: List[Str], env: Map[Bytes]) -> Result[Unit, Error] {
  let _ = run_ok([cc, @flags, source, "-o", output], env: env)?
  Ok()
}

proc probe_proc_macro(rustc: Path, linker: Str, work: Path, env: Map[Bytes]) -> Result[Unit, Error] {
  let host = work / "proc-macro"
  host.mkdir(parents: true)?
  let macro_source = host / "probe_macro.rs"
  macro_source.write(
    "extern crate proc_macro;\nuse proc_macro::TokenStream;\n#[proc_macro]\n"
    + "pub fn unwound(_: TokenStream) -> TokenStream {\n"
    + "    std::panic::catch_unwind(|| panic!(\"probe\")).is_err().to_string().parse().unwrap()\n}\n")?
  let user_source = host / "probe_user.rs"
  user_source.write("const _: () = assert!(probe_macro::unwound!());\nfn main() {}\n")?
  let _ = run_ok([
    rustc, "--edition=2024", "--crate-type", "proc-macro", "-C", "prefer-dynamic",
    "-C", f"linker={linker}", "--out-dir", host, macro_source,
  ], env: env)?
  let _ = run_ok([
    rustc, "--edition=2024", "--emit=metadata", "-L", host, "--extern", "probe_macro",
    "--out-dir", host, user_source,
  ], env: env)?
  Ok()
}

## Read the ELF interpreter of a binary, or null when it has none.
export proc elf_interpreter(binary: Path) -> Str? {
  let data = match binary.read_bytes() {
    Ok(value) => value
    Err(_) => { return null }
  }
  if data.len() < 64 {
    return null
  }
  let header = bytes.from_ints([127, 69, 76, 70, 2, 1])?
  if !data.starts_with(header) {
    return null
  }
  let phoff = bytes.unpack_le(data, 8, offset: 32) ?? 0
  let phentsize = bytes.unpack_le(data, 2, offset: 54) ?? 0
  let phnum = bytes.unpack_le(data, 2, offset: 56) ?? 0
  for index in range(phnum) {
    let at = phoff + index * phentsize
    if at + 16 > data.len() {
      continue
    }
    let ptype = bytes.unpack_le(data, 4, offset: at) ?? 0
    if ptype != 3 {
      continue
    }
    let offset = bytes.unpack_le(data, 8, offset: at + 8) ?? 0
    let end = data.find(bytes.from_text("\u{0}"), start: offset)
    if end == null {
      return null
    }
    let stop = end ?? offset
    if stop < offset or stop > data.len() {
      return null
    }
    return data.slice(offset, stop - offset).decode_lossy()
  }
  null
}

## Locate the macOS SDK path.
export proc darwin_sdk() -> Result[Str, Error] {
  let result = process_lib.run_capture(["xcrun", "--sdk", "macosx", "--show-sdk-path"])?
  let stdout = result.stdout.utf8()?.trim()
  if result.code != 0 or stdout == "" {
    return Err(error.failure(f"cannot locate the macOS SDK: {result.stderr.utf8()?.trim()}"))
  }
  Ok(stdout)
}

## Probe the host tools the build contracts on.
export proc probe_host_tools(triple: Str) -> Result[Map[Any], Error] {
  var required: List[ToolProbe] = [
    ToolProbe(name: "python3", args: ["--version"]),
    ToolProbe(name: "ruby", args: ["--version"]),
    ToolProbe(name: "perl", args: ["-e", "print $^V"]),
  ]
  if triple.ends_with("apple-darwin") {
    required += [
      ToolProbe(name: "xcodebuild", args: ["-version"]),
      ToolProbe(name: "xcrun", args: ["--sdk", "macosx", "--show-sdk-version"]),
    ]
  } else {
    required += [ToolProbe(name: "strip", args: ["--version"])]
  }
  if triple.ends_with("linux-musl") {
    required += [
      ToolProbe(name: "bash", args: ["--version"]),
      ToolProbe(name: "make", args: ["--version"]),
      ToolProbe(name: "patch", args: ["--version"]),
      ToolProbe(name: "tar", args: ["--version"]),
      ToolProbe(name: "sha256sum", args: ["/dev/null"]),
      ToolProbe(name: "nproc", args: []),
    ]
  }
  var result: Map[Any] = {}
  var missing: List[Str] = []
  let sorted_required = required |> sort-by { |pair| pair.name } |> collect()
  for pair in sorted_required {
    let name = pair.name
    let version_args = pair.args
    let executable = match process.which(name) {
      Ok(path) => path
      Err(_) => {
        missing += [name]
        continue
      }
    }
    let text = match output_text([executable, @version_args]) {
      Ok(value) => value
      Err(failure) => {
        return Err(error.failure(f"host tool {name} at {executable} did not report a version: {failure.message}"))
      }
    }
    let lines = text.lines()
    if lines.len() == 0 {
      return Err(error.failure(f"host tool {name} at {executable} did not report a version: no output"))
    }
    var record: Map[Any] = {}
    record = record.set("path", executable.display())
    record = record.set("version", lines[0])
    result = result.set(name, record)
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(
      f"missing host build tools for {triple}: {listed}"))
  }
  Ok(result)
}

## Compile and run the native doctor probes for one target.
export proc run_native_probes(
  root: Path,
  triple: Str,
  llvm_bin: Path,
  rust: Path,
  sysroot: Path?,
) -> Result[Map[Any], Error] {
  let work = root / ".work" / "doctor" / triple
  if work.exists() ?? false {
    work.remove()?
  }
  work.mkdir(parents: true)?
  let cc = (llvm_bin / "clang").display()
  let cxx = (llvm_bin / "clang++").display()
  let ar = (llvm_bin / "llvm-ar").display()
  let nm = (llvm_bin / "llvm-nm").display()
  var target_flags = [f"--target={triple}"] + product_lib.cflags(triple)?
  if sysroot != null {
    let installed = sysroot ?? work
    target_flags += [f"--sysroot={installed}"]
  }
  if triple.ends_with("apple-darwin") {
    let sdk = darwin_sdk()?
    target_flags += ["-isysroot", sdk, f"-mmacosx-version-min={MACOS_DEPLOYMENT_TARGET}"]
  }
  var compile_env = process_lib.current_environment()?
  let old_path = process_lib.environment_get(compile_env, "PATH") ?? ""
  let rust_bin = (rust / "bin").display()
  compile_env = process_lib.environment_set(compile_env, "PATH", f"{llvm_bin}:{rust_bin}:{old_path}")

  let c_source = work / "probe.c"
  c_source.write("const char *probe_value(void) { return \"c-ok\"; }\n")?
  let c_object = work / "probe.o"
  let c_archive = work / "libprobe.a"
  let c_binary = work / "probe-c"
  let _ = run_ok([cc, @target_flags, "-O2", "-c", c_source, "-o", c_object], env: compile_env)?
  let _ = run_ok([ar, "rcs", c_archive, c_object], env: compile_env)?
  let archive_symbols = output_text([nm, c_archive], env: compile_env)?
  if !("probe_value" in archive_symbols) {
    return Err(error.failure("archive probe did not record probe_value"))
  }
  let main_source = work / "main.c"
  main_source.write(
    "extern const char *probe_value(void);\n#include <stdio.h>\n"
    + "int main(void) { puts(probe_value()); return 0; }\n")?
  let _ = run_ok([cc, @target_flags, "-O2", main_source, c_archive, "-o", c_binary], env: compile_env)?
  let c_run = output_text([c_binary], env: compile_env)?
  if c_run != "c-ok" {
    return Err(error.failure(f"C probe printed {c_run}"))
  }

  let cpp_source = work / "probe.cpp"
  cpp_source.write(
    "#include <exception>\n#include <cstdio>\nstruct E {};\n"
    + "int main() { try { throw E{}; } catch (const E&) { std::puts(\"cpp-ok\"); } return 0; }\n")?
  let cpp_binary = work / "probe-cxx"
  compile_probe(cxx, cpp_source, cpp_binary, target_flags + ["-O2"], compile_env)?
  let cpp_run = output_text([cpp_binary], env: compile_env)?
  if cpp_run != "cpp-ok" {
    return Err(error.failure(f"C++ probe printed {cpp_run}"))
  }
  if sysroot != null {
    let installed = sysroot ?? work
    let bun_spelling = work / "probe-cxx-bun-link"
    let pieces = triple.split(separator: "-")
    let machine = pieces[0]
    let flags = [f"--target={machine}-alpine-linux-musl", f"--sysroot={installed}"]
      + product_lib.cflags(triple)? + ["-O2", "-static"]
    compile_probe(cxx, cpp_source, bun_spelling, flags, compile_env)?
    if output_text([bun_spelling], env: compile_env)? != "cpp-ok" {
      return Err(error.failure("static C++ probe linked with Bun's musl flags did not run"))
    }
    let interpreter = elf_interpreter(bun_spelling)
    let needs = match elf_file.dependencies(bun_spelling) {
      Ok(items) => items.len()
      Err(_) => 1
    }
    if interpreter != null or needs != 0 {
      return Err(error.failure("static C++ probe linked with Bun's musl flags is not fully static"))
    }
  }

  let shared_source = work / "shared.c"
  shared_source.write("const char *shared_probe(void) { return \"dlopen-ok\"; }\n")?
  let shared_library = work / "libsharedprobe.so"
  let loader_binary = work / "probe-dlopen"
  let loader_source = work / "dlopen.c"
  loader_source.write(
    "#include <dlfcn.h>\n#include <stdio.h>\nint main(void) { void *h = dlopen(\"./libsharedprobe.so\", RTLD_NOW); "
    + "if (!h) return 2; const char *(*f)(void) = (const char *(*)(void))dlsym(h, \"shared_probe\"); "
    + "if (!f) return 3; puts(f()); dlclose(h); return 0; }\n")?
  compile_probe(cc, shared_source, shared_library, target_flags + ["-O2", "-shared", "-fPIC"], compile_env)?
  compile_probe(cc, loader_source, loader_binary, target_flags + ["-O2", "-ldl"], compile_env)?
  let dlopen_run = output_text([loader_binary], cwd: work, env: compile_env)?
  if dlopen_run != "dlopen-ok" {
    return Err(error.failure(f"dlopen probe printed {dlopen_run}"))
  }

  let cargo_project = work / "rust-probe"
  (cargo_project / "src").mkdir(parents: true)?
  (cargo_project / "Cargo.toml").write(
    "[package]\nname = \"rust-probe\"\nversion = \"0.1.0\"\nedition = \"2024\"\n\n"
    + "[profile.release]\nlto = false\nstrip = false\n")?
  (cargo_project / "src" / "main.rs").write("fn main() { println!(\"rust-ok\"); }\n")?
  let cargo = rust / "bin" / "cargo"
  let rustc = rust / "bin" / "rustc"
  var rust_env = compile_env
  rust_env = process_lib.environment_set(rust_env, "CARGO_HOME", (root / ".work" / "cargo-home" / triple).display())
  rust_env = process_lib.environment_set(rust_env, "CARGO_TARGET_DIR", (work / "cargo-target").display())
  rust_env = process_lib.environment_set(rust_env, "CARGO_NET_OFFLINE", "true")
  rust_env = process_lib.environment_set(rust_env, "RUSTC", rustc.display())
  var flags_parts: List[Str] = ["-C", "linker-plugin-lto", "-C", f"linker={cxx}"]
  flags_parts += product_lib.rustflags(triple)?
  if triple.ends_with("apple-darwin") {
    let sdk = darwin_sdk()?
    rust_env = process_lib.environment_set(rust_env, "SDKROOT", sdk)
    rust_env = process_lib.environment_set(rust_env, "MACOSX_DEPLOYMENT_TARGET", MACOS_DEPLOYMENT_TARGET)
    flags_parts = ["-C", f"linker={cxx}", "-C", "link-arg=-fuse-ld=lld"]
    flags_parts += product_lib.rustflags(triple)?
  }
  rust_env = process_lib.environment_set(rust_env, "RUSTFLAGS", flags_parts.join(separator: " "))
  let rust_log = run_ok([
    cargo, "build", "--release", "--target", triple,
    "-Zbuild-std=std,panic_abort", "--manifest-path", cargo_project / "Cargo.toml", "--offline",
  ], env: rust_env)?
  let rust_binary = work / "cargo-target" / triple / "release" / "rust-probe"
  if !common.is_file(rust_binary) {
    return Err(error.failure("Rust build-std probe did not produce rust-probe"))
  }
  let rust_run = output_text([rust_binary], env: compile_env)?
  if rust_run != "rust-ok" {
    return Err(error.failure(f"Rust probe printed {rust_run}"))
  }
  probe_proc_macro(rustc, cxx, work, rust_env)?
  let stderr_text = rust_log.stderr.decode_lossy()
  var stderr_tail = stderr_text
  if stderr_text.byte_len() > 2000 {
    stderr_tail = stderr_text.byte_slice(stderr_text.byte_len() - 2000)
  }

  var report: Map[Any] = {}
  var c_facts: Map[Any] = {}
  c_facts = c_facts.set("output", c_run)
  c_facts = c_facts.set("interpreter", elf_interpreter(c_binary))
  report = report.set("c", c_facts)
  var cxx_facts: Map[Any] = {}
  cxx_facts = cxx_facts.set("output", cpp_run)
  cxx_facts = cxx_facts.set("interpreter", elf_interpreter(cpp_binary))
  report = report.set("cxx", cxx_facts)
  var archive_facts: Map[Any] = {}
  archive_facts = archive_facts.set("symbols", "probe_value" in archive_symbols)
  report = report.set("archive", archive_facts)
  var dlopen_facts: Map[Any] = {}
  dlopen_facts = dlopen_facts.set("output", dlopen_run)
  dlopen_facts = dlopen_facts.set("interpreter", elf_interpreter(loader_binary))
  report = report.set("dlopen", dlopen_facts)
  var rust_facts: Map[Any] = {}
  rust_facts = rust_facts.set("output", rust_run)
  rust_facts = rust_facts.set("build_stderr_tail", stderr_tail)
  rust_facts = rust_facts.set("binary", rust_binary.display())
  report = report.set("rust", rust_facts)
  report = report.set("proc_macro", "unwound")
  if sysroot != null {
    let linux_source = work / "linux-probe.c"
    linux_source.write(
      "#include <stddef.h>\n#include <linux/fs.h>\n"
      + "int probe_linux_headers(void) { return BLKGETSIZE64 == 0; }\n")?
    let linux_object = work / "linux-probe.o"
    let _ = run_ok([cc, @target_flags, "-O2", "-c", linux_source, "-o", linux_object], env: compile_env)?
    var headers_facts: Map[Any] = {}
    headers_facts = headers_facts.set("object", linux_object.display())
    report = report.set("linux_headers", headers_facts)
  }
  Ok(report)
}

## Prepare the toolchain and record every version, probe and input digest.
export proc doctor(root: Path, triple: Str) -> Result[Map[Any], Error] {
  let inputs = input_paths(root, triple)?
  let llvm_bin = owned_tool_bin(root, "llvm", triple)?
  let gluon_bin = owned_tool_bin(root, "gluon", triple)?
  let cmake_bin = owned_tool_bin(root, "cmake", triple)?
  let git_bin = owned_tool_bin(root, "git", triple)?
  let rust = prepare_rust(root, triple, inputs)?
  let bun = prepare_bootstrap_bun(root, triple, inputs)?
  let ninja = prepare_ninja(root, triple, inputs)?
  let kache = prepare_kache(root, triple, inputs)?
  let source = prepare_bun_source(root, triple, inputs)?
  var sysroot: Path? = null
  if triple.ends_with("linux-musl") {
    sysroot = prepare_musl_sysroot(root, triple, inputs, llvm_bin)?
  }
  var versions: Map[Any] = {}
  versions = versions.set("clang", output_first_line([llvm_bin / "clang", "--version"])?)
  versions = versions.set("lld", output_first_line([llvm_bin / "ld.lld", "--version"])?)
  versions = versions.set("llvm_ar", output_first_line([llvm_bin / "llvm-ar", "--version"])?)
  versions = versions.set("rustc", output_text([rust / "bin" / "rustc", "--version"])?)
  versions = versions.set("cargo", output_text([rust / "bin" / "cargo", "--version"])?)
  versions = versions.set("bootstrap_bun", output_text([bun, "--version"])?)
  versions = versions.set("cmake", output_first_line([cmake_bin / "cmake", "--version"])?)
  versions = versions.set("git", output_text([git_bin / "git", "--version"])?)
  versions = versions.set("gluon", output_text([gluon_bin / "ninja", "--version"])?)
  versions = versions.set("kache", output_text([kache.get("kache")?, "--version"])?)
  match output_text([ninja, "--version"]) {
    Ok(value) => { versions = versions.set("ninja_oracle", value) }
    Err(failure) => {
      let lines = failure.message.lines()
      let first = if lines.len() > 0 { lines[0] } else { failure.message }
      versions = versions.set("ninja_oracle", f"unavailable on this host: {first}")
    }
  }
  let host_tools = probe_host_tools(triple)?
  let native = target_is_native(triple)?
  var probes: Map[Any] = {}
  if native {
    probes = run_native_probes(root, triple, llvm_bin, rust, sysroot)?
  } else {
    probes = probes.set("skipped", f"target {triple} is not native to this host")
  }
  var paths: Map[Any] = {}
  paths = paths.set("llvm", llvm_bin.display())
  paths = paths.set("gluon", gluon_bin.display())
  paths = paths.set("cmake", cmake_bin.display())
  paths = paths.set("git", git_bin.display())
  paths = paths.set("rust", rust.display())
  paths = paths.set("bootstrap_bun", bun.display())
  paths = paths.set("ninja_oracle", ninja.display())
  paths = paths.set("kache", kache.get("kache")?.display())
  paths = paths.set("kache_engine", kache.get("kache-engine")?.display())
  paths = paths.set("bun_source", source.display())
  if sysroot != null {
    let installed = sysroot ?? source
    paths = paths.set("musl_sysroot", installed.display())
  }
  var input_hashes: Map[Any] = {}
  for name in inputs.keys() |> sort |> collect() {
    let path = inputs.get(name)?
    if common.is_file(path) {
      input_hashes = input_hashes.set(name, sha256_file(path)?)
    }
  }
  var icu: Map[Any] = {}
  for key in inventory_lib.ICU_EXPECTATION.keys() {
    icu = icu.set(key, inventory_lib.ICU_EXPECTATION.get(key)?)
  }
  let icu_input = if "icu4c" in inputs { inputs.get("icu4c")?.display() } else { "" }
  let icu_matches = "icu4c" in inputs and sha256_file(inputs.get("icu4c")?)?
    == inventory_lib.ICU_EXPECTATION.get("sha256")?
  icu = icu.set("input", icu_input)
  icu = icu.set("input_matches_pin", icu_matches)
  var report: Map[Any] = {}
  report = report.set("schema_version", 1)
  report = report.set("target", triple)
  report = report.set("native", native)
  report = report.set("paths", paths)
  report = report.set("input_sha256", input_hashes)
  report = report.set("versions", versions)
  report = report.set("host_tools", host_tools)
  report = report.set("icu", icu)
  report = report.set("probes", probes)
  if !icu_matches {
    return Err(error.failure("ICU input is missing or does not match the WebKit-selected digest"))
  }
  common.write_json_atomic(root / ".work" / "doctor" / f"{triple}.json", report)?
  Ok(report)
}
