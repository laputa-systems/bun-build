##! Controlled configuration and execution of the pinned Bun build.

use common
use hashing
use process_lib
use product_lib
use release_lib
use toolchain_lib
use webkit_lib

## The supported compiler cache modes.
export const CACHE_MODES = ["off", "kache"]

## One target's Bun build driver names.
export type TargetConfig = {os: Str, arch: Str, abi: Str?}

## The prepared inputs of one build.
export type Prepared = {
  inputs: Map[Path],
  language: toolchain_lib.LanguageInputs,
  webkit: Path,
  llvm_bin: Path,
  gluon_bin: Path,
  cmake_bin: Path,
  git_bin: Path,
  sysroot: Path?,
  build_dir: Path,
  cache: Str,
  kache: Path?,
  cache_dir: Path,
  nodejs_headers: Path,
  icu: Path?,
}

## A configured build graph.
export type Configured = {prepared: Prepared, env: Map[Bytes], manifest: Map[Any]}

## The result of configuring a graph and activating one executor.
export type Built = {configured: Configured, executables: List[Path]}

## The result of building two graph edges offline.
export type OfflineGraph = {configured: Configured, offline_log: Path, offline_targets: List[Str]}

## A replacement for the logged build command used by tests.
export type RunLoggedCallback = proc(
  command: List[Any], cwd: Path, env: Map[Bytes], log: Path,
) -> Result[process_lib.RunResult, Error]

## Validate a compiler cache mode.
export proc cache_mode(value: Str) -> Result[Str, Error] {
  if value in CACHE_MODES {
    return Ok(value)
  }
  Err(error.failure(f"unknown compiler cache mode {value}; expected one of: off, kache"))
}

proc run_logged(command: List[Any], cwd: Path, env: Map[Bytes], log: Path) -> Result[process_lib.RunResult, Error] {
  let result = process_lib.run_capture(command, cwd:, env:)?
  log.parent().mkdir(parents: true)?
  let combined_bytes = bytes.concat([result.stdout, result.stderr])?
  log.write(combined_bytes)?
  if result.code != 0 {
    let shown = process_lib.command_strings(command).join(separator: " ")
    let combined = combined_bytes.decode_lossy()
    return Err(error.failure(f"command failed ({result.code}): {shown}\nlog: {log}\n{combined}"))
  }
  Ok(result)
}

## The Bun driver's target names.
export proc target_config(triple: Str) -> Result[TargetConfig, Error] {
  if triple == "x86_64-unknown-linux-musl" {
    return Ok(TargetConfig(os: "linux", arch: "x64", abi: "musl"))
  }
  if triple == "aarch64-unknown-linux-musl" {
    return Ok(TargetConfig(os: "linux", arch: "aarch64", abi: "musl"))
  }
  if triple == "aarch64-apple-darwin" {
    return Ok(TargetConfig(os: "darwin", arch: "aarch64", abi: null))
  }
  Err(error.failure(f"unsupported target {triple}"))
}

proc remove_node_header_path(path: Path) -> Result[Unit, Error] {
  if (path.exists() ?? false) or (path.is_symlink() ?? false) {
    path.remove()?
  }
  Ok()
}

## Extract and trim the pinned Node.js headers.
export proc prepare_nodejs_headers(
  root: Path,
  triple: Str,
  inputs: Map[Path],
  cache_dir: Path,
) -> Result[Path, Error] {
  if "nodejs-headers" not in inputs {
    return Err(error.failure("missing nodejs-headers input"))
  }
  let archive = inputs.get("nodejs-headers")?
  let version = "26.12.1"
  let destination = cache_dir / f"nodejs-headers-{version}"
  let stamp = destination / ".identity"
  let checksum = destination / ".sha256"
  let digest = hashing.sha256_file(archive)?
  if common.is_file(stamp) and (stamp.read_text() ?? "") == version + "\n" and
     common.is_file(checksum) and (checksum.read_text() ?? "") == digest + "\n" {
    return Ok(destination)
  }
  if (destination.exists() ?? false) or (destination.is_symlink() ?? false) {
    if (destination.is_symlink() ?? false) or !(destination.is_dir() ?? false) {
      return Err(error.failure(f"refusing to replace non-directory Node.js headers output: {destination}"))
    }
    destination.remove()?
  }
  toolchain_lib.extract_tar(archive, destination)?
  for relative in ["include/node/openssl", "include/node/uv", "include/node/uv.h"] {
    remove_node_header_path(destination / relative)?
  }
  if !common.is_file(destination / "include" / "node" / "node_api.h") {
    return Err(error.failure(f"Node.js headers lack node_api.h: {destination}"))
  }
  checksum.write(digest + "\n")?
  stamp.write(version + "\n")?
  Ok(destination)
}

proc checked_run(command: List[Any], cwd: Path, env: Map[Bytes], log: Path) -> Result[Unit, Error] {
  let result = process_lib.run_capture(command, cwd:, env:)?
  let existing = if common.is_file(log) { log.read_text() ?? "" } else { "" }
  let stdout = result.stdout.decode_lossy()
  let stderr = result.stderr.decode_lossy()
  let shown = process_lib.command_strings(command).join(separator: " ")
  log.write(existing + f"$ {shown}\n{stdout}{stderr}")?
  if result.code != 0 {
    return Err(error.failure(
      f"command failed ({result.code}) while preparing ICU; log: {log}\n{stdout}{stderr}"))
  }
  Ok()
}

## The build environment for ICU's configure-generated makefiles.
export proc icu_environment(
  triple: Str,
  llvm_bin: Path,
  sysroot: Path?,
  floor: Str,
) -> Result[Map[Bytes], Error] {
  var env = process_lib.current_environment()?
  env = process_lib.environment_remove(env, "MAKEFLAGS")
  env = process_lib.environment_remove(env, "MFLAGS")
  env = process_lib.environment_remove(env, "TARGET")
  let machine = toolchain_lib.musl_machine(triple)?
  let target = f"{machine}-alpine-linux-musl"
  let sysroot_flag = if sysroot != null { f" --sysroot={sysroot ?? llvm_bin}" } else { "" }
  let triple_flags = f"--target={target}{sysroot_flag}"
  let old_path = process_lib.environment_get(env, "PATH") ?? ""
  env = process_lib.environment_set(env, "PATH", f"{llvm_bin}:{old_path}")
  let clang = (llvm_bin / "clang").display()
  let clangxx = (llvm_bin / "clang++").display()
  env = process_lib.environment_set(env, "CC", f"{clang} {triple_flags}")
  env = process_lib.environment_set(env, "CXX", f"{clangxx} {triple_flags}")
  env = process_lib.environment_set(env, "AR", (llvm_bin / "llvm-ar").display())
  env = process_lib.environment_set(env, "RANLIB", (llvm_bin / "llvm-ranlib").display())
  let llvm_lib = (llvm_bin.parent() / "lib").display()
  env = process_lib.environment_set(env, "LDFLAGS", f"-fuse-ld=lld -L{llvm_lib}")
  env = process_lib.environment_set(env, "CFLAGS", f"-O2 -fPIC {floor} -DU_STATIC_IMPLEMENTATION=1")
  env = process_lib.environment_set(env, "CXXFLAGS",
    f"-O2 -fPIC {floor} -DU_STATIC_IMPLEMENTATION=1 -DUCONFIG_NO_LEGACY_CONVERSION=1 -std=c++20 -fno-exceptions")
  Ok(env)
}

## Build ICU from the pinned WebKit-selected archive.
export proc prepare_icu(
  root: Path,
  triple: Str,
  inputs: Map[Path],
  webkit_source: Path,
  llvm_bin: Path,
  sysroot: Path?,
  jobs: Int = 2,
) -> Result[Path, Error] {
  if triple != "x86_64-unknown-linux-musl" and triple != "aarch64-unknown-linux-musl" {
    return Err(error.failure(f"controlled ICU compilation is not yet qualified for {triple}"))
  }
  if "icu4c" not in inputs {
    return Err(error.failure("missing icu4c input"))
  }
  let archive = inputs.get("icu4c")?
  let source_json = webkit_source / "icu" / "source.json"
  if !common.is_file(source_json) {
    return Err(error.failure(f"WebKit ICU provenance is missing: {source_json}"))
  }
  let identity_paths = [
    archive,
    source_json,
    webkit_source / "icu" / "udata-decompress-hook.patch",
    webkit_source / "icu" / "decnum-allocation-failure.patch",
  ]
  var chunks: List[Bytes] = []
  for path in identity_paths {
    if !common.is_file(path) {
      return Err(error.failure(f"ICU identity input is missing: {path}"))
    }
    chunks += [bytes.from_text(path.name())]
    chunks += [bytes.from_ints([0])?]
    chunks += [path.read_bytes()?]
    chunks += [bytes.from_ints([0])?]
  }
  chunks += [bytes.from_text(llvm_bin.parent().name())]
  chunks += [bytes.from_ints([0])?]
  let sysroot_name = if sysroot != null { (sysroot ?? webkit_source).name() } else { "no-sysroot" }
  chunks += [bytes.from_text(sysroot_name)]
  chunks += [bytes.from_ints([0])?]
  let floor = product_lib.cflags(triple)?.join(separator: " ")
  chunks += [bytes.from_text(floor)]
  chunks += [bytes.from_ints([0])?]
  let key = hash.sha256(bytes.concat(chunks)?).hex()[0..16]
  let output = root / ".work" / "icu" / triple / key
  let install = output / "install"
  let marker = install / ".buildsys-complete"
  if common.is_file(marker) {
    return Ok(install)
  }
  if output.exists() ?? false {
    output.remove()?
  }
  let source_tree = output / "source-tree"
  output.mkdir(parents: true)?
  toolchain_lib.extract_tar(archive, source_tree)?
  let icu_source = source_tree / "source"
  if !common.is_file(icu_source / "configure") {
    return Err(error.failure(f"ICU extraction did not produce a configure script: {icu_source}"))
  }
  let env = icu_environment(triple, llvm_bin, sysroot, floor)?
  let log = output / "icu-build.log"
  for patch_name in ["udata-decompress-hook.patch", "decnum-allocation-failure.patch"] {
    let patch = webkit_source / "icu" / patch_name
    if !common.is_file(patch) {
      return Err(error.failure(f"WebKit ICU patch is missing: {patch}"))
    }
    let patch_result = process_lib.run_capture(
      ["patch", "-s", "-p1", "-d", source_tree], stdin: patch.read_bytes()?)?
    if patch_result.code != 0 {
      return Err(error.failure(
        f"ICU patch failed: {patch_name}\n{patch_result.stdout.decode_lossy()}{patch_result.stderr.decode_lossy()}"))
    }
  }
  let configure_args: List[Any] = [
    "./configure",
    f"--prefix={install}",
    "--enable-static",
    "--disable-shared",
    "--disable-layoutex",
    "--disable-layout",
    "--with-data-packaging=static",
    "--disable-samples",
    "--disable-debug",
    "--disable-tests",
    "--disable-extras",
    "--disable-icuio",
  ]
  checked_run(configure_args, icu_source, env, log)?
  checked_run(["make", f"-j{jobs}"], icu_source, env, log)?
  checked_run(["make", "install"], icu_source, env, log)?
  for relative in ["include/unicode/uversion.h", "lib/libicudata.a", "lib/libicui18n.a", "lib/libicuuc.a"] {
    if !common.is_file(install / relative) {
      return Err(error.failure(f"ICU installation lacks {relative}: {install}"))
    }
  }
  marker.write("ok\n")?
  Ok(install)
}

## Prepare every input of one Bun build tree.
export proc prepare_build(root: Path, triple: Str, cache: Str = "off") -> Result[Prepared, Error] {
  let inputs = toolchain_lib.input_paths(root, triple)?
  let language = toolchain_lib.prepare_language_inputs(root, triple)?
  let webkit_source = webkit_lib.prepare_webkit(root, triple)?
  let llvm_bin = toolchain_lib.owned_tool_bin(root, "llvm", triple)?
  let gluon_bin = toolchain_lib.owned_tool_bin(root, "gluon", triple)?
  let cmake_bin = toolchain_lib.owned_tool_bin(root, "cmake", triple)?
  let git_bin = toolchain_lib.owned_tool_bin(root, "git", triple)?
  var sysroot: Path? = null
  if triple.ends_with("linux-musl") {
    sysroot = toolchain_lib.prepare_musl_sysroot(root, triple, inputs, llvm_bin)?
  }
  let source = language.source
  let build_root = source / "build"
  let cache_dir = root / ".work" / "build-cache" / product_lib.build_key(triple)?
  let nodejs = prepare_nodejs_headers(root, triple, inputs, cache_dir)?
  var icu: Path? = null
  if triple.ends_with("linux-musl") {
    icu = prepare_icu(root, triple, inputs, webkit_source, llvm_bin, sysroot)?
  }
  var kache: Path? = null
  if cache == "kache" {
    let prepared_kache = toolchain_lib.prepare_kache(root, triple, inputs)?
    kache = prepared_kache.get("kache")?
  }
  Ok(Prepared(
    inputs:, language:, webkit: webkit_source, llvm_bin:, gluon_bin:, cmake_bin:, git_bin:, sysroot:,
    build_dir: build_root / "release-local", cache:, kache:, cache_dir:, nodejs_headers: nodejs, icu:,
  ))
}

## The pinned upstream Bun revision.
export proc upstream_revision(root: Path) -> Result[Str, Error] {
  let document = match common.read_json(root / "bootstrap.lock.json") {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read pinned Bun revision: {failure.message}")) }
  }
  let fields = match document.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("cannot read pinned Bun revision: expected an object")) }
  }
  let upstream = match fields.get("upstream")?.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("cannot read pinned Bun revision: upstream must be an object")) }
  }
  let raw = upstream.get("revision") ?? null
  let revision = match raw {
    text is Str => text
    else => {
      let shown = json.encode(raw) ?? "null"
      return Err(error.failure(f"invalid pinned Bun revision: {shown}"))
    }
  }
  if revision.byte_len() != 40 {
    return Err(error.failure(f"invalid pinned Bun revision: {revision}"))
  }
  Ok(revision)
}

type Remap = {path: Str, mapping: Str}

proc add_remap(remaps: List[Remap], path: Str, mapping: Str) -> List[Remap] {
  for index in range(remaps.len()) {
    if remaps[index].path == path {
      var updated = remaps
      updated[index] = Remap(path:, mapping:)
      return updated
    }
  }
  remaps + [Remap(path:, mapping:)]
}

proc sort_remaps(remaps: List[Remap]) -> List[Remap] {
  var result: List[Remap] = []
  for item in remaps {
    let size = item.path.byte_len()
    var at = result.len()
    var index = 0
    while index < result.len() {
      if size < result[index].path.byte_len() {
        at = index
        break
      }
      index += 1
    }
    result = result[0..at] + [item] + result[at..]
  }
  result
}

## The kache environment for one target's isolated cache.
export proc kache_environment(root: Path, triple: Str, kache: Path) -> Result[Map[Str], Error] {
  let state = root / ".work" / "kache" / product_lib.build_key(triple)?
  let config = state / "config.toml"
  config.parent().mkdir(parents: true)?
  config.write("")?
  let runtime = root / ".work" / "kr" / hash.sha256(bytes.from_text(triple)).hex()[0..8]
  runtime.mkdir(parents: true)?
  var result: Map[Str] = {}
  result = result.set("BUN_BUILD_COMPILER_LAUNCHER", kache.display())
  result = result.set("BUN_BUILD_RUSTC_WRAPPER", kache.display())
  result = result.set("KACHE_CACHE_DIR", (state / "store").display())
  result = result.set("KACHE_RUNTIME_DIR", runtime.display())
  result = result.set("KACHE_CONFIG", config.display())
  result = result.set("KACHE_HOST_CONFIG", config.display())
  result = result.set("KACHE_CC_PATH_NORMALIZE", "0")
  result = result.set("KACHE_RUSTC_PATH_NORMALIZE", "0")
  Ok(result)
}

## The controlled environment for Bun's build driver.
export proc build_environment(
  prepared: Prepared,
  triple: Str,
  root: Path,
  darwin_sdk_override: Str? = null,
) -> Result[Map[Bytes], Error] {
  let language = prepared.language
  let revision = upstream_revision(root)?
  var env = process_lib.current_environment()?
  let rust_bin = (language.rust / "bin").display()
  var controlled_path = [
    language.bootstrap_bun.parent().display(),
    prepared.gluon_bin.display(),
    prepared.llvm_bin.display(),
    prepared.cmake_bin.display(),
    prepared.git_bin.display(),
    rust_bin,
  ]
  let old_path = process_lib.environment_get(env, "PATH") ?? ""
  controlled_path += [old_path]
  env = process_lib.environment_set(env, "PATH", controlled_path.join(separator: ":"))
  env = process_lib.environment_set(env, "BUN_TOOLCHAIN_LLVM", prepared.llvm_bin.parent().display())
  env = process_lib.environment_set(env, "BUN_TOOLCHAIN_RUST", language.rust.display())
  env = process_lib.environment_set(env, "BUN_TOOLCHAIN_CARGO", (language.rust / "bin" / "cargo").display())
  env = process_lib.environment_set(env, "BUN_BUILD_NINJA", (prepared.gluon_bin / "ninja").display())
  env = process_lib.environment_set(env, "BUN_BUILD_CCACHE", "off")
  # Bun takes the first of these as its own commit, and hosted CI sets the first two to this repository's.
  for name in ["BUILDKITE_COMMIT", "GITHUB_SHA", "GIT_SHA"] {
    env = process_lib.environment_set(env, name, revision)
  }
  env = process_lib.environment_set(env, "BUN_WEBKIT_PATH", prepared.webkit.display())
  env = process_lib.environment_set(env, "BUN_BUILD_CACHE_DIR", prepared.cache_dir.display())
  env = process_lib.environment_set(env, "BUN_INSTALL_CACHE_DIR", language.bun_install_cache.display())
  env = process_lib.environment_set(env, "CARGO_HOME", language.cargo_home.display())
  env = process_lib.environment_set(env, "CARGO_NET_OFFLINE", "true")
  env = process_lib.environment_set(env, "RUSTUP_HOME", (prepared.cache_dir / "rustup-home").display())
  env = process_lib.environment_set(env, "RUSTUP_TOOLCHAIN", "none")
  env = process_lib.environment_set(env, "SOURCE_DATE_EPOCH", "0")
  var remaps: List[Remap] = []
  remaps = add_remap(remaps, root.display(), "/build/bun-build")
  remaps = add_remap(remaps, language.source.display(), ".")
  remaps = add_remap(remaps, prepared.webkit.display(), "WebKit")
  remaps = add_remap(remaps, prepared.cache_dir.display(), "cache")
  remaps = add_remap(remaps, language.cargo_home.display(), "cargo")
  remaps = add_remap(remaps, prepared.llvm_bin.parent().display(), "llvm")
  remaps = add_remap(remaps, language.rust.display(), "rust")
  if prepared.sysroot != null {
    let sysroot = prepared.sysroot ?? root
    env = process_lib.environment_set(env, "LINUX_MUSL_SYSROOT", sysroot.display())
    remaps = add_remap(remaps, sysroot.display(), "sysroot")
  }
  if triple.ends_with("apple-darwin") {
    let sdk_text = if let given = darwin_sdk_override { given } else { toolchain_lib.darwin_sdk()? }
    let sdk = Path(sdk_text)
    env = process_lib.environment_set(env, "BUN_BUILD_SEPARATE_DSYM", "off")
    env = process_lib.environment_set(env, "SDKROOT", sdk_text)
    env = process_lib.environment_set(env, "MACOSX_DEPLOYMENT_TARGET", toolchain_lib.MACOS_DEPLOYMENT_TARGET)
    remaps = add_remap(remaps, sdk.display(), "sdk")
    remaps = add_remap(remaps, common.resolve_loose(sdk)?.display(), "sdk")
  }
  if prepared.icu != null {
    let icu = prepared.icu ?? root
    env = process_lib.environment_set(env, "BUN_ICU_ROOT", icu.display())
    remaps = add_remap(remaps, icu.display(), "icu")
  }
  let ordered = sort_remaps(remaps)
  let entries = [f"{item.path}={item.mapping}" for item in ordered]
  env = process_lib.environment_set(env, "BUN_BUILD_PATH_REMAPS", json.encode(entries, spaced: true)?)
  if prepared.kache != null {
    let kache = prepared.kache ?? root
    let kache_env = kache_environment(root, triple, kache)?
    for key in kache_env.keys() |> sort |> collect() {
      env = process_lib.environment_set(env, key, kache_env.get(key)?)
    }
  }
  Ok(env)
}

proc offline_wrap(command: List[Any], triple: Str) -> Result[List[Any], Error] {
  if !triple.ends_with("linux-musl") {
    return Ok(command)
  }
  let unshare = match process.which("unshare") {
    Ok(path) => path
    Err(_) => { return Err(error.failure(f"offline execution for {triple} requires Linux unshare")) }
  }
  Ok([unshare, "-Urn"] + command)
}

## The arguments Bun's driver receives for one configured target.
export proc driver_args(bun: Path, triple: Str, build_dir: Path, cache_dir: Path) -> Result[List[Any], Error] {
  let target = target_config(triple)?
  var args: List[Any] = [
    bun,
    "scripts/build.ts",
    "--profile=release-local",
    "--canary=off",
    f"--os={target.os}",
    f"--arch={target.arch}",
    "--webkit=local",
    f"--buildDir={build_dir}",
    f"--cacheDir={cache_dir}",
  ]
  if target.abi != null {
    let abi = target.abi ?? ""
    args += [f"--abi={abi}"]
  }
  if triple.starts_with("x86_64-") {
    args += [if product_lib.portable(triple)? { "--baseline=on" } else { "--baseline=off" }]
  }
  if triple.ends_with("apple-darwin") {
    args += [f"--osxDeploymentTarget={toolchain_lib.MACOS_DEPLOYMENT_TARGET}"]
  }
  Ok(args)
}

proc execute_logged(
  command: List[Any],
  cwd: Path,
  env: Map[Bytes],
  log: Path,
  override: RunLoggedCallback?,
) -> Result[process_lib.RunResult, Error] {
  if let chosen = override {
    return chosen(command, cwd, env, log)
  }
  run_logged(command, cwd, env, log)
}

## Configure the pinned Bun graph from verified inputs.
export proc configure(
  root: Path,
  triple: Str,
  cache: Str = "off",
  prepared_override: Prepared? = null,
  logger: RunLoggedCallback? = null,
) -> Result[Configured, Error] {
  let prepared = if let chosen = prepared_override { chosen } else { prepare_build(root, triple, cache)? }
  let source = prepared.language.source
  let bun = prepared.language.bootstrap_bun
  let args = driver_args(bun, triple, prepared.build_dir, prepared.cache_dir)? + ["--configure-only"]
  let env = build_environment(prepared, triple, root)?
  let wrapped = offline_wrap(args, triple)?
  let log = prepared.build_dir / "configure.log"
  let _ = execute_logged(wrapped, source, env, log, logger)?
  let ninja_file = prepared.build_dir / "build.ninja"
  if !common.is_file(ninja_file) {
    return Err(error.failure(f"configure did not produce {ninja_file}"))
  }
  let ninja = process_lib.environment_get(env, "BUN_BUILD_NINJA") ?? ""
  var manifest: Map[Any] = {}
  manifest = manifest.set("schema_version", 1)
  manifest = manifest.set("target", triple)
  manifest = manifest.set("source", source.display())
  manifest = manifest.set("build_dir", prepared.build_dir.display())
  manifest = manifest.set("cache_dir", prepared.cache_dir.display())
  manifest = manifest.set("webkit", prepared.webkit.display())
  manifest = manifest.set("ninja", ninja)
  manifest = manifest.set("cache", cache)
  common.write_json_atomic(prepared.build_dir / "buildsys-configure.json", manifest)?
  Ok(Configured(prepared:, env:, manifest:))
}

## Build two graph edges with networking disabled.
export proc offline_graph(root: Path, triple: Str, jobs: Int = 2) -> Result[OfflineGraph, Error] {
  if triple != "x86_64-unknown-linux-musl" {
    return Err(error.failure(
      f"offline graph acceptance is currently qualified only for x86_64-unknown-linux-musl, not {triple}"))
  }
  let unshare = match process.which("unshare") {
    Ok(path) => path
    Err(_) => { return Err(error.failure("offline graph acceptance requires Linux unshare")) }
  }
  let configured = configure(root, triple, "off")?
  let build_dir = configured.prepared.build_dir
  let env = configured.env
  let ninja = process_lib.environment_get(env, "BUN_BUILD_NINJA") ?? ""
  let targets = ["codegen/removable_features.rs", "obj/vendor/highway/hwy/abort.cc.o"]
  for target in targets {
    let output = build_dir / target
    if output.exists() ?? false {
      output.remove()?
    }
  }
  let log = build_dir / "offline-graph.log"
  var command: List[Any] = [unshare, "-Urn", ninja, "-C", build_dir, f"-j{jobs}"]
  for target in targets {
    command += [target]
  }
  let result = process_lib.run_capture(command, cwd: root, env: env)?
  let stdout = result.stdout.decode_lossy()
  let stderr = result.stderr.decode_lossy()
  let shown = process_lib.command_strings(command).join(separator: " ")
  log.write(f"$ {shown}\n{stdout}{stderr}")?
  if result.code != 0 {
    return Err(error.failure(
      f"offline graph build failed ({result.code}); log: {log}\n{stdout}{stderr}"))
  }
  var missing: List[Str] = []
  for target in targets {
    if !common.is_file(build_dir / target) {
      missing += [target]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(
      f"offline graph build did not produce {listed}; log: {log}"))
  }
  Ok(OfflineGraph(configured:, offline_log: log, offline_targets: targets))
}

## Configure and compile the pinned Bun release-local graph.
export proc build(
  root: Path,
  triple: Str,
  jobs: Int,
  cache: Str = "off",
  prepared_override: Prepared? = null,
  logger: RunLoggedCallback? = null,
) -> Result[Built, Error] {
  let record_path = root / ".work" / "build-record" / f"{product_lib.build_key(triple)?}.json"
  record_path.remove(missing_ok: true)?
  let identity = match release_lib.build_identity(root) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  let configured = configure(root, triple, cache, prepared_override, logger)?
  let prepared = configured.prepared
  let source = prepared.language.source
  let bun = prepared.language.bootstrap_bun
  let build_dir = prepared.build_dir
  let cache_dir = prepared.cache_dir
  let args = driver_args(bun, triple, build_dir, cache_dir)? + [f"-j{jobs}"]
  let env = configured.env
  # Bun substitutes plan.json for the Rust libraries until a second graph sees the completed plan.
  let plan = offline_wrap(args + ["--target=rust-plan"], triple)?
  let _ = execute_logged(plan, source, env, build_dir / "rust-plan.log", logger)?
  var result = process_lib.RunResult(code: 0, stdout: bytes.from_text(""), stderr: bytes.from_text(""), timed_out: false)
  if prepared.kache == null {
    result = execute_logged(offline_wrap(args, triple)?, source, env, build_dir / "build.log", logger)?
  } else {
    let kache = prepared.kache ?? root
    let _ = execute_logged([kache, "daemon", "start"], source, env, build_dir / "kache-daemon.log", logger)?
    let outcome = execute_logged(offline_wrap(args, triple)?, source, env, build_dir / "build.log", logger)
    let _ = process_lib.run_capture([kache, "daemon", "stop"], cwd: source, env: env)
    result = match outcome {
      Ok(value) => value
      Err(failure) => { return Err(failure) }
    }
  }
  let candidates = build_dir.glob("bun*")? |> sort-by { |path| path.name() } |> collect()
  var executables: List[Path] = []
  for path in candidates {
    if common.is_file(path) and (fs.access(path, execute: true) ?? false) {
      executables += [path]
    }
  }
  let binary = build_dir / "bun"
  if !common.is_file(binary) or !(fs.access(binary, execute: true) ?? false) {
    return Err(error.failure(f"build completed without a Bun executable in {build_dir}"))
  }
  let current = match release_lib.build_identity(root) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  if identity != current {
    return Err(error.failure("candidate or build repository revision changed during build"))
  }
  var record: Map[Any] = identity
  record = record.set("target", triple)
  record = record.set("sha256", hashing.sha256_file(binary)?)
  common.write_json_atomic(record_path, record)?
  Ok(Built(configured:, executables:))
}
