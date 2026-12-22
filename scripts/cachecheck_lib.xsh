##! Compiler-cache equivalence: cache-off, cold kache and warm kache builds.

use bunbuild_lib
use common
use hashing
use package_lib
use process_lib
use product_lib
use release_assets

const ARTIFACT_SUFFIXES = [".o", ".a", ".rlib"]

## Digest every compiled object, archive, Rust library and top-level executable.
export proc artifact_digests(build_dir: Path) -> Result[Map[Str], Error] {
  var digests: Map[Str] = {}
  if !(build_dir.is_dir() ?? false) {
    return Ok(digests)
  }
  let entries = fs.walk(build_dir, gitignore: false, hidden: true)? |> collect()
  for entry in entries {
    if entry.kind != "file" {
      continue
    }
    if entry.path.is_symlink() ?? false {
      continue
    }
    let top_level_executable = entry.path.parent() == build_dir
      and (fs.access(entry.path, execute: true) ?? false)
    let wanted = entry.name.ends_with(".o") or entry.name.ends_with(".a")
      or entry.name.ends_with(".rlib") or top_level_executable
    if wanted {
      digests = digests.set(
        entry.path.relative_to(build_dir).display(),
        hashing.sha256_file(entry.path)?,
      )
    }
  }
  Ok(digests)
}

## Report missing, unexpected and changed artifact digests.
export proc compare_artifacts(reference: Map[Str], candidate: Map[Str]) -> Map[Any] {
  var missing: List[Str] = []
  for name in reference.keys() {
    if name not in candidate {
      missing += [name]
    }
  }
  var unexpected: List[Str] = []
  for name in candidate.keys() {
    if name not in reference {
      unexpected += [name]
    }
  }
  var different: List[Str] = []
  for name in reference.keys() {
    if name in candidate and reference.get(name)? != candidate.get(name)? {
      different += [name]
    }
  }
  missing = missing |> sort |> collect()
  unexpected = unexpected |> sort |> collect()
  different = different |> sort |> collect()
  var result: Map[Any] = {}
  result = result.set("missing", missing)
  result = result.set("unexpected", unexpected)
  result = result.set("different", different)
  result
}

## The digest of the package archive staged from one build tree.
export proc package_digest(root: Path, source: Path, build_dir: Path) -> Result[Str, Error] {
  let scratch = root / ".work" / "cache-equivalence"
  scratch.mkdir(parents: true)?
  let temporary = fs.tempdir_in(scratch)?
  defer { let _ = temporary.close() }
  let work = temporary.host_path()?
  let tree = match package_lib.stage_product(source, build_dir, work / "stage") {
    Ok(value) => value
    Err(failure) => {
      return Err(error.failure(f"cannot stage cache comparison package: {failure.message}"))
    }
  }
  let archive = release_assets.create_archive(tree, work / "bun.tar.xz", mtime: 0, prefix: product_lib.INSTALL_DIRNAME)?
  hashing.sha256_file(archive)
}

## The job language of one cache event.
export pure event_language(event: Map[Any]) -> Str {
  if "object_output" in event { "cc" } else { "rust" }
}

proc event_text(value: Any) -> Str {
  match value {
    null => "None"
    text is Str => text
    flag is Bool => if flag { "True" } else { "False" }
    number is Int => f"{number}"
    else => json.encode(value) ?? "?"
  }
}

## Count cache outcomes per language and passthrough reasons.
export proc summarize_events(events: List[Any]) -> Result[Map[Any], Error] {
  var cc: Map[Int] = {}
  var rust: Map[Int] = {}
  var reasons: Map[Int] = {}
  for item in events {
    let event = item.require(Map[Any])?
    let language = event_language(event)
    let result = event_text(event.get("result") ?? null)
    if language == "cc" {
      cc = cc.set(result, (cc.get(result) ?? 0) + 1)
    } else {
      rust = rust.set(result, (rust.get(result) ?? 0) + 1)
    }
    if result == "passthrough" {
      let reason = event_text(event.get("passthrough_reason") ?? null)
      let key = f"{language}: {reason}"
      reasons = reasons.set(key, (reasons.get(key) ?? 0) + 1)
    }
  }
  var cc_object: Map[Any] = {}
  for key in cc.keys() |> sort |> collect() {
    cc_object = cc_object.set(key, cc.get(key)?)
  }
  var rust_object: Map[Any] = {}
  for key in rust.keys() |> sort |> collect() {
    rust_object = rust_object.set(key, rust.get(key)?)
  }
  var results: Map[Any] = {}
  results = results.set("cc", cc_object)
  results = results.set("rust", rust_object)
  var reason_pairs: List[CountEntry] = []
  for key in reasons.keys() {
    reason_pairs += [CountEntry(key:, count: reasons.get(key)?)]
  }
  reason_pairs = reason_pairs |> sort-by { |entry| 0 - entry.count } |> collect()
  var reason_object: Map[Any] = {}
  for entry in reason_pairs {
    reason_object = reason_object.set(entry.key, entry.count)
  }
  var summary: Map[Any] = {}
  summary = summary.set("results", results)
  summary = summary.set("passthrough_reasons", reason_object)
  Ok(summary)
}

type CountEntry = {key: Str, count: Int}

## Read cache events appended after a byte offset.
export proc read_events(runtime: Path, after: Int) -> Result[List[Any], Error] {
  let log = runtime / "events.jsonl"
  if !common.is_file(log) {
    return Ok([])
  }
  let data = log.read_bytes()?
  let start = if after < data.len() { after } else { data.len() }
  let text = data.slice(start).decode_lossy()
  var events: List[Any] = []
  for line in text.lines() {
    if line.trim() == "" {
      continue
    }
    match json.decode(line) {
      Ok(value) => { events += [value] }
      Err(failure) => { return Err(error.failure(f"{log}: invalid event: {failure.message}")) }
    }
  }
  Ok(events)
}

proc event_offset(runtime: Path) -> Int {
  let log = runtime / "events.jsonl"
  if common.is_file(log) {
    match fs.stat(log) {
      Ok(info) => return info.size
      Err(_) => return 0
    }
  }
  0
}

proc remove_owned_tree(path: Path, owner: Path) -> Result[Unit, Error] {
  let resolved = common.resolve_loose(path)?
  let owned = common.resolve_loose(owner)?
  if (path.is_symlink() ?? false) or !resolved.starts_with(owned) {
    return Err(error.failure(f"refusing to remove {path}: not a directory owned by {owner}"))
  }
  if path.exists() ?? false {
    path.remove()?
  }
  Ok(())
}

## Require the warm build to restore both languages without recompiling.
export proc require_warm_restores(summary: Map[Any]) -> Result[List[Str], Error] {
  let results = summary.get("results")?.require(Map[Any])?
  var failures: List[Str] = []
  for language in ["cc", "rust"] {
    let counts = results.get(language)?.require(Map[Any])?
    let hits = match counts.get("local_hit") ?? null {
      number is Int => number
      else => 0
    }
    let misses = match counts.get("miss") ?? null {
      number is Int => number
      else => 0
    }
    if hits == 0 {
      failures += [f"warm build restored no {language} job"]
    }
    if misses != 0 {
      failures += [f"warm build recompiled {misses} {language} jobs"]
    }
  }
  Ok(failures)
}

## The failures one cache-equivalence run reports.
export proc run_failures(name: Str, comparison: Map[Any], package_matches: Bool) -> Result[List[Str], Error] {
  var failures: List[Str] = []
  for kind in ["missing", "unexpected", "different"] {
    let names = match comparison.get(kind) ?? null {
      items is List[Any] => items
      else => []
    }
    if names.len() > 0 {
      var shown_names: List[Str] = []
      let limit = if names.len() > 10 { 10 } else { names.len() }
      for index in range(limit) {
        let value = names[index]
        shown_names += [event_text(value)]
      }
      let listed = shown_names.join(separator: ", ")
      failures += [f"{name}: {kind} {listed}"]
    }
  }
  if !package_matches {
    failures += [f"{name}: package archive differs"]
  }
  Ok(failures)
}

proc run_mutation_command(
  work: Path,
  env: Map[Bytes],
  kache: Path,
  command: List[Any],
  wrapped: Bool,
) -> Result[Unit, Error] {
  var argv: List[Any] = []
  if wrapped {
    argv += [kache]
  }
  for word in command {
    argv += [word]
  }
  let result = process_lib.run_capture(argv, cwd: work, env: env)?
  if result.code != 0 {
    let shown = process_lib.command_strings(argv).join(separator: " ")
    return Err(error.failure(
      f"mutation command failed ({result.code}): {shown}\n{result.stdout.decode_lossy()}{result.stderr.decode_lossy()}"))
  }
  Ok()
}

proc write_header(work: Path, value: Int) -> Result[Unit, Error] {
  (work / "header.h").write(f"#pragma once\ninline int value() {{ return {value}; }}\n")?
  Ok()
}

proc build_pch(work: Path, env: Map[Bytes], clang: Path) -> Result[Unit, Error] {
  let result = process_lib.run_capture(
    [clang, "-x", "c++-header", "header.h", "-o", "header.pch"], cwd: work, env: env)?
  if result.code != 0 {
    return Err(error.failure(f"mutation command failed ({result.code}): pch\n{result.stderr.decode_lossy()}"))
  }
  Ok()
}

proc build_native_library(
  work: Path,
  env: Map[Bytes],
  clang: Path,
  ar: Path,
  value: Int,
) -> Result[Unit, Error] {
  (work / "native.c").write(f"int native_value(void) {{ return {value}; }}\n")?
  run_mutation_command(work, env, Path(""), [clang, "-c", "native.c", "-o", "native.o"], false)?
  run_mutation_command(work, env, Path(""), [ar, "rcs", "libnative.a", "native.o"], false)?
  Ok(())
}

proc mutation_case(
  name: Str,
  command: List[Any],
  output: Path,
  work: Path,
  env: Map[Bytes],
  kache: Path,
  runtime: Path,
  mutation: Str,
  value: Int,
  clang: Path,
  ar: Path,
) -> Result[Map[Any], Error] {
  run_mutation_command(work, env, kache, command, false)?
  let baseline = output.read_bytes()?
  output.remove()?
  let offset = event_offset(runtime)
  run_mutation_command(work, env, kache, command, true)?
  let original = output.read_bytes()?
  output.remove()?
  run_mutation_command(work, env, kache, command, true)?
  let restored = output.read_bytes()?
  if mutation == "header" {
    write_header(work, value)?
  } else if mutation == "pch" {
    write_header(work, value)?
    build_pch(work, env, clang)?
  } else if mutation == "rust_generated" {
    (work / "generated.rs").write(f"pub fn value() -> i32 {{ {value} }}\n")?
  } else if mutation == "rust_native" {
    build_native_library(work, env, clang, ar, value)?
  }
  output.remove()?
  run_mutation_command(work, env, kache, command, false)?
  let expected = output.read_bytes()?
  output.remove()?
  run_mutation_command(work, env, kache, command, true)?
  let actual = output.read_bytes()?
  let events = read_events(runtime, after: offset)?
  var observed: List[Str] = []
  for item in events {
    let event = item.require(Map[Any])?
    observed += [event_text(event.get("result") ?? null)]
  }
  let expected_events = ["miss", "local_hit", "miss"]
  if observed != expected_events {
    let shown = observed.join(separator: ", ")
    return Err(error.failure(f"{name}: expected miss, local_hit, miss; got [{shown}]"))
  }
  if original != baseline or original != restored or expected != actual or original == expected {
    let b = if baseline == original { "True" } else { "False" }
    let r = if original == restored { "True" } else { "False" }
    let a = if expected == actual { "True" } else { "False" }
    let e = if original == expected { "True" } else { "False" }
    return Err(error.failure(
      f"{name}: baseline=original {b}, original=restored {r}, expected=actual {a}, original=expected {e}"))
  }
  var result: Map[Any] = {}
  result = result.set("events", observed)
  result = result.set("bytes_match", true)
  Ok(result)
}

proc mutation_body(
  work: Path,
  env: Map[Bytes],
  kache: Path,
  runtime: Path,
  clang: Path,
  ar: Path,
  rustc: Path,
  triple: Str,
) -> Result[Map[Any], Error] {
  var results: Map[Any] = {}
  (work / "header.h").write("#pragma once\ninline int value() { return 1; }\n")?
  (work / "use.cc").write("int result() { return value(); }\n")?
  let cxx = [clang, "-MMD", "-MT", "use.o", "-MF", "use.o.d", "-c", "use.cc", "-o", "use.o"]
  var generated: List[Any] = [clang, "-include", "header.h"]
  for word in cxx[1..] {
    generated += [word]
  }
  results = results.set("generated_header",
    mutation_case("generated_header", generated, work / "use.o", work, env, kache, runtime,
                  "header", 2, clang, ar)?)
  write_header(work, 1)?
  build_pch(work, env, clang)?
  let pch_command: List[Any] = [
    clang, "-Winvalid-pch", "-Xclang", "-include-pch", "-Xclang", "header.pch",
    "-Xclang", "-include", "-Xclang", "header.h", "-MMD", "-MT", "use.o", "-MF", "use.o.d",
    "-c", "use.cc", "-o", "use.o",
  ]
  results = results.set("pch",
    mutation_case("pch", pch_command, work / "use.o", work, env, kache, runtime,
                  "pch", 3, clang, ar)?)
  (work / "generated.rs").write("pub fn value() -> i32 { 1 }\n")?
  (work / "lib.rs").write("include!(concat!(env!(\"OUT_DIR\"), \"/generated.rs\"));\n")?
  var rust_env = process_lib.environment_set(env, "OUT_DIR", work.display())
  let remap = if triple.ends_with("linux-musl") { "/proc/self/cwd" } else { "/kache/workspace" }
  let rust_command: List[Any] = [
    rustc, "--crate-name", "fixture", "--crate-type", "rlib", "--emit=dep-info,link",
    "--out-dir", ".", f"--remap-path-prefix={work}={remap}", "lib.rs",
  ]
  results = results.set("rust_generated",
    mutation_case("rust_generated", rust_command, work / "libfixture.rlib", work, rust_env, kache, runtime,
                  "rust_generated", 2, clang, ar)?)
  (work / "native.c").write("int native_value(void) { return 1; }\n")?
  (work / "lib.rs").write(
    "extern \"C\" { fn native_value() -> i32; }\n"
    + "pub fn value() -> i32 { unsafe { native_value() } }\n")?
  build_native_library(work, rust_env, clang, ar, 1)?
  var native_command: List[Any] = []
  for word in rust_command {
    native_command += [word]
  }
  native_command += ["-L", "native=.", "-l", "static=native"]
  results = results.set("rust_native",
    mutation_case("rust_native", native_command, work / "libfixture.rlib", work, rust_env, kache, runtime,
                  "rust_native", 2, clang, ar)?)
  Ok(results)
}

## Exercise cache invalidation for headers, PCH, generated Rust and native inputs.
export proc mutation_checks(root: Path, triple: Str, prepared: bunbuild_lib.Prepared) -> Result[Map[Any], Error] {
  let llvm_bin = prepared.llvm_bin
  let rust = prepared.language.rust
  if prepared.kache == null {
    return Err(error.failure("mutation checks require kache"))
  }
  let kache = prepared.kache ?? root
  let work = root / ".work" / "cache-mutations" / triple
  remove_owned_tree(work, root / ".work")?
  work.mkdir(parents: true)?
  var env = bunbuild_lib.build_environment(prepared, triple, root)?
  env = process_lib.environment_set(env, "KACHE_CACHE_DIR", (work / "store").display())
  let runtime_value = process_lib.environment_get(env, "KACHE_RUNTIME_DIR") ?? ""
  let runtime = Path(runtime_value)
  let clang = llvm_bin / "clang++"
  let rustc = rust / "bin" / "rustc"
  let ar = llvm_bin / "llvm-ar"
  run_mutation_command(work, env, kache, [kache, "daemon", "start"], false)?
  let body = mutation_body(work, env, kache, runtime, clang, ar, rustc, triple)
  let stopped = process_lib.run_capture([kache, "daemon", "stop"], cwd: work, env: env)?
  match body {
    Ok(results) => {
      if stopped.code != 0 {
        return Err(error.failure(f"failed to stop mutation cache daemon: {stopped.stderr.decode_lossy()}"))
      }
      Ok(results)
    }
    Err(failure) => { Err(failure) }
  }
}

## Write the cache-equivalence report and return its path.
export proc write_report(
  root: Path,
  triple: Str,
  kache: Path,
  reference_artifacts: Int,
  reference_package: Str,
  runs: Map[Any],
  failures: List[Str],
  mutations: Map[Any],
) -> Result[Path, Error] {
  var report: Map[Any] = {}
  report = report.set("mutations", mutations)
  report = report.set("schema_version", 1)
  report = report.set("target", triple)
  report = report.set("kache", kache.display())
  report = report.set("reference_artifacts", reference_artifacts)
  report = report.set("reference_package_sha256", reference_package)
  report = report.set("runs", runs)
  report = report.set("failures", failures)
  let path = root / ".work" / "cache-equivalence" / triple / "report.json"
  common.write_json_atomic(path, report)?
  Ok(path)
}

## Compare cache-off, cold kache and warm kache builds of one tree.
export proc cache_equivalence(root: Path, triple: Str, jobs: Int) -> Result[Map[Any], Error] {
  let prepared = bunbuild_lib.prepare_build(root, triple, "kache")?
  let source = prepared.language.source
  let build_dir = prepared.build_dir
  if prepared.kache == null {
    return Err(error.failure("cache equivalence requires kache"))
  }
  let kache = prepared.kache ?? root
  let kache_env = bunbuild_lib.kache_environment(root, triple, kache)?
  let store = Path(kache_env.get("KACHE_CACHE_DIR")?)
  let runtime = Path(kache_env.get("KACHE_RUNTIME_DIR")?)
  remove_owned_tree(build_dir, source)?
  let _ = bunbuild_lib.build(root, triple, jobs, "off")?
  let reference = artifact_digests(build_dir)?
  let reference_package = package_digest(root, source, build_dir)?
  remove_owned_tree(store, root / ".work")?
  var runs: Map[Any] = {}
  var failures: List[Str] = []
  for name in ["cold", "warm"] {
    remove_owned_tree(build_dir, source)?
    let offset = event_offset(runtime)
    let _ = bunbuild_lib.build(root, triple, jobs, "kache")?
    let summary = summarize_events(read_events(runtime, after: offset)?)?
    let comparison = compare_artifacts(reference, artifact_digests(build_dir)?)
    let archive = package_digest(root, source, build_dir)?
    let package_matches = archive == reference_package
    var entry: Map[Any] = {}
    entry = entry.set("events", summary)
    entry = entry.set("artifacts", comparison)
    entry = entry.set("package_sha256", archive)
    entry = entry.set("package_matches", package_matches)
    runs = runs.set(name, entry)
    for failure in run_failures(name, comparison, package_matches)? {
      failures += [failure]
    }
  }
  let warm = runs.get("warm")?.require(Map[Any])?
  let warm_events = warm.get("events")?.require(Map[Any])?
  for failure in require_warm_restores(warm_events)? {
    failures += [failure]
  }
  var mutations: Map[Any] = {}
  if failures.len() == 0 {
    mutations = mutation_checks(root, triple, prepared)?
  }
  var report: Map[Any] = {}
  report = report.set("mutations", mutations)
  report = report.set("schema_version", 1)
  report = report.set("target", triple)
  report = report.set("kache", kache.display())
  report = report.set("reference_artifacts", reference.len())
  report = report.set("reference_package_sha256", reference_package)
  report = report.set("runs", runs)
  report = report.set("failures", failures)
  let _ = write_report(root, triple, kache, reference.len(), reference_package, runs, failures, mutations)?
  if failures.len() > 0 {
    return Err(error.failure("cache equivalence failed:\n" + failures.join(separator: "\n")))
  }
  Ok(report)
}
