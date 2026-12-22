##! Cache artifact, event summary, kache environment and report behavior.

use bunbuild_lib
use cachecheck_lib
use common
use process_lib
use python_json
use support
use toolchain_lib

const TRIPLE = "x86_64-unknown-linux-musl"

proc cc_event(result: Str, reason: Str?) -> Map[Any] {
  var event: Map[Any] = {}
  event = event.set("result", result)
  event = event.set("object_output", "a.o")
  if reason != null {
    event = event.set("passthrough_reason", reason ?? "")
  }
  event
}

proc rust_event(result: Str) -> Map[Any] {
  var event: Map[Any] = {}
  event = event.set("result", result)
  event = event.set("crate_name", "x")
  event
}

proc strings_of(value: Any) -> List[Str] {
  let items = match value {
    list is List[Any] => list
    else => []
  }
  var result: List[Str] = []
  for item in items {
    match item {
      text is Str => { result += [text] }
      else => {}
    }
  }
  result
}

test artifact_digests_include_compiled_artifacts_and_top_level_executables { |ctx|
  let build = support.scratch(ctx, "digests")?
  (build / "obj" / "src").mkdir(parents: true)?
  (build / "obj" / "src" / "a.cpp.o").write("object")?
  (build / "rust-target" / "deps").mkdir(parents: true)?
  (build / "rust-target" / "deps" / "libx.rlib").write("rlib")?
  (build / "libdep.a").write("archive")?
  (build / "bun").write("exe")?
  (build / "bun").chmod(0o755)?
  (build / "build.ninja").write("rule x\n")?
  (build / "codegen").mkdir()?
  (build / "codegen" / "tool").write("nested executable")?
  (build / "codegen" / "tool").chmod(0o755)?
  let digests = cachecheck_lib.artifact_digests(build)?
  assert (digests.keys() |> sort |> collect()) == ["bun", "libdep.a", "obj/src/a.cpp.o", "rust-target/deps/libx.rlib"]
}

test compare_artifacts_reports_missing_unexpected_and_different {
  var reference: Map[Str] = {}
  reference = reference.set("a.o", "1")
  reference = reference.set("b.o", "2")
  reference = reference.set("c.o", "3")
  var candidate: Map[Str] = {}
  candidate = candidate.set("a.o", "1")
  candidate = candidate.set("b.o", "changed")
  candidate = candidate.set("d.o", "4")
  let comparison = cachecheck_lib.compare_artifacts(reference, candidate)
  assert json.encode(comparison.get("missing")?)? == "[\"c.o\"]"
  assert json.encode(comparison.get("unexpected")?)? == "[\"d.o\"]"
  assert json.encode(comparison.get("different")?)? == "[\"b.o\"]"
}

test event_summary_splits_languages_and_counts_passthrough_reasons {
  let events: List[Any] = [
    cc_event("miss", null),
    cc_event("passthrough", "unsupported|flag"),
    rust_event("local_hit"),
  ]
  let summary = cachecheck_lib.summarize_events(events)?
  assert json.encode(summary.get("results")?)? == "{\"cc\":{\"miss\":1,\"passthrough\":1},\"rust\":{\"local_hit\":1}}"
  assert json.encode(summary.get("passthrough_reasons")?)? == "{\"cc: unsupported|flag\":1}"
  let restored = cachecheck_lib.summarize_events([cc_event("local_hit", null), rust_event("local_hit")])?
  assert cachecheck_lib.require_warm_restores(restored)? == []
  let recompiled = cachecheck_lib.summarize_events([cc_event("local_hit", null), cc_event("miss", null)])?
  assert cachecheck_lib.require_warm_restores(recompiled)? == [
    "warm build recompiled 1 cc jobs", "warm build restored no rust job",
  ]
}

test events_are_read_after_the_recorded_offset { |ctx|
  let runtime = support.scratch(ctx, "events")?
  let log = runtime / "events.jsonl"
  let first = rust_event("miss")
  log.write(json.encode(first)? + "\n")?
  let offset = fs.stat(log)?.size
  log.write(json.encode(first)? + "\n" + json.encode(rust_event("local_hit"))? + "\n")?
  let events = cachecheck_lib.read_events(runtime, after: offset)?
  assert events.len() == 1
  let event = events[0].require(Map[Any])?
  assert event.get("result")?.require(Str)? == "local_hit"
}

test cache_mode_rejects_unknown_modes {
  assert bunbuild_lib.cache_mode("kache")? == "kache"
  match bunbuild_lib.cache_mode("ccache") {
    Ok(_) => test.fail("ccache was accepted")
    Err(failure) => assert "expected one of: off, kache" in failure.message, failure.message
  }
}

test kache_environment_is_hermetic_and_short { |ctx|
  let root = support.scratch(ctx, "kache-env")?
  let kache = root / "kache"
  let kache_env = bunbuild_lib.kache_environment(root, TRIPLE, kache)?
  assert kache_env.get("BUN_BUILD_COMPILER_LAUNCHER")? == kache.display()
  assert kache_env.get("BUN_BUILD_RUSTC_WRAPPER")? == kache.display()
  assert Path(kache_env.get("KACHE_CONFIG")?).read_text()? == ""
  assert kache_env.get("KACHE_CONFIG")? == kache_env.get("KACHE_HOST_CONFIG")?
  let store = Path(kache_env.get("KACHE_CACHE_DIR")?)
  assert store.starts_with(root / ".work")
  let runtime = Path(kache_env.get("KACHE_RUNTIME_DIR")?)
  assert runtime.is_dir() ?? false
  let relative = runtime.relative_to(root).display()
  assert relative.byte_len() < 20, relative
}

proc environment_prepared(root: Path, source: Path, cache_dir: Path, sysroot: Path, icu: Path,
                          kache: Path?) -> bunbuild_lib.Prepared {
  let work = root / ".work"
  var vendor: Map[Path] = {}
  let language = toolchain_lib.LanguageInputs(
    rust: work / "rust", bootstrap_bun: work / "bin" / "bun", source: source,
    cargo_home: work / "cargo", inventory: work / "inventory.json",
    bun_install_cache: work / "bun-install-cache", vendor: vendor,
  )
  var inputs: Map[Path] = {}
  bunbuild_lib.Prepared(
    inputs: inputs, language: language, webkit: work / "src" / "webkit-source",
    llvm_bin: work / "tools" / "llvm" / "bin", gluon_bin: work / "bin", cmake_bin: work / "bin",
    git_bin: work / "bin", sysroot: sysroot, build_dir: source / "build" / "release-local",
    cache: "off", kache: kache, cache_dir: cache_dir, nodejs_headers: cache_dir, icu: icu,
  )
}

test release_compiler_remaps_and_timestamps_match_between_cache_modes { |ctx|
  let root = support.scratch(ctx, "remaps")?
  var bootstrap: Map[Any] = {}
  var upstream: Map[Any] = {}
  upstream = upstream.set("revision", support.repeated("a", 40))
  bootstrap = bootstrap.set("upstream", upstream)
  common.write_json_atomic(root / "bootstrap.lock.json", bootstrap)?
  let work = root / ".work"
  let source = work / "src" / "bun-source"
  let webkit = work / "src" / "webkit-source"
  let sysroot = work / "sysroot"
  let cargo_home = work / "cargo"
  let llvm = work / "tools" / "llvm"
  let cache_dir = work / "cache"
  let prepared_direct = toolchain_lib.LanguageInputs(
    rust: work / "rust", bootstrap_bun: work / "bin" / "bun", source: source,
    cargo_home: cargo_home, inventory: work / "inventory.json",
    bun_install_cache: work / "bun-install-cache", vendor: blob_empty_paths(),
  )
  let direct_prepared = bunbuild_lib.Prepared(
    inputs: blob_empty_paths(), language: prepared_direct, webkit: webkit, llvm_bin: llvm / "bin",
    gluon_bin: work / "bin", cmake_bin: work / "bin", git_bin: work / "bin", sysroot: sysroot,
    build_dir: source / "build" / "release-local", cache: "off", kache: null, cache_dir: cache_dir,
    nodejs_headers: cache_dir, icu: work / "icu",
  )
  let cached_prepared = bunbuild_lib.Prepared(
    inputs: blob_empty_paths(), language: prepared_direct, webkit: webkit, llvm_bin: llvm / "bin",
    gluon_bin: work / "bin", cmake_bin: work / "bin", git_bin: work / "bin", sysroot: sysroot,
    build_dir: source / "build" / "release-local", cache: "kache", kache: work / "bin" / "kache",
    cache_dir: cache_dir, nodejs_headers: cache_dir, icu: work / "icu",
  )
  let direct = bunbuild_lib.build_environment(direct_prepared, TRIPLE, root)?
  let cached = bunbuild_lib.build_environment(cached_prepared, TRIPLE, root)?
  let direct_remaps_text = process_lib.environment_get(direct, "BUN_BUILD_PATH_REMAPS") ?? ""
  let cached_remaps_text = process_lib.environment_get(cached, "BUN_BUILD_PATH_REMAPS") ?? ""
  assert direct_remaps_text == cached_remaps_text
  assert (process_lib.environment_get(direct, "SOURCE_DATE_EPOCH") ?? "") == "0"
  assert (process_lib.environment_get(cached, "SOURCE_DATE_EPOCH") ?? "") == "0"
  assert (process_lib.environment_get(cached, "KACHE_CC_PATH_NORMALIZE") ?? "") == "0"
  assert (process_lib.environment_get(cached, "KACHE_RUSTC_PATH_NORMALIZE") ?? "") == "0"
  let remaps = strings_of(json.decode(direct_remaps_text)?)
  assert remaps[0] == f"{root}=/build/bun-build", remaps[0]
  let rest = remaps[1..]
  let icu_path = work / "icu"
  for expected in [
    f"{source}=.", f"{webkit}=WebKit", f"{cargo_home}=cargo", f"{llvm}=llvm",
    f"{sysroot}=sysroot", f"{icu_path}=icu",
  ] {
    assert expected in rest, expected
  }
}

proc blob_empty_paths() -> Map[Path] {
  var empty: Map[Path] = {}
  empty
}

test an_unexplained_cache_mismatch_fails { |ctx|
  let root = support.scratch(ctx, "cache-mismatch")?
  let comparison = cachecheck_lib.compare_artifacts(
    map_digests(["a.o", "b.o"], ["1", "2"]),
    map_digests(["a.o", "c.o"], ["1", "3"]),
  )
  let failures = cachecheck_lib.run_failures("cold", comparison, true)?
  assert "cold: missing b.o" in failures and "cold: unexpected c.o" in failures, failures.join(separator: "; ")
  let different = cachecheck_lib.compare_artifacts(map_digests(["a.o", "obj/a.o"], ["1", "2"]),
                                                  map_digests(["a.o", "obj/a.o"], ["1", "changed"]))
  let found = cachecheck_lib.run_failures("cold", different, true)?
  assert "cold: different obj/a.o" in found, found.join(separator: "; ")
  var kache: Map[Any] = {}
  var runs: Map[Any] = {}
  var cold: Map[Any] = {}
  cold = cold.set("package_matches", false)
  runs = runs.set("cold", cold)
  let report_path = cachecheck_lib.write_report(root, TRIPLE, root / "kache", 1, "reference", runs,
                                                ["cold: package archive differs"], kache)?
  assert common.is_file(report_path)
  let document = support.json_object(report_path.read_text()?)?
  let failures_value = document.get("failures")?.require(List[Any])?
  assert failures_value.len() == 1
  let runs_value = document.get("runs")?.require(Map[Any])?
  assert runs_value.get("cold")?.require(Map[Any])?.get("package_matches")? == false
}

proc map_digests(names: List[Str], digests: List[Str]) -> Map[Str] {
  var result: Map[Str] = {}
  for index in range(names.len()) {
    result = result.set(names[index], digests[index])
  }
  result
}
