##! Each release target's executable contract, configuration and CPU floor.

use bunbuild_lib
use common
use process_lib
use product_lib
use qualify_lib
use support
use targets
use toolchain_lib

proc any_list(items: List[Str]) -> List[Any] {
  var result: List[Any] = []
  for item in items {
    result += [item]
  }
  result
}

proc good_facts(triple: Str) -> Map[Any] {
  var facts: Map[Any] = {}
  facts = facts.set("pie", false)
  facts = facts.set("rpaths", any_list([]))
  facts = facts.set("leaked_paths", any_list([]))
  if triple.ends_with("apple-darwin") {
    facts = facts.set("arch", "arm64")
    facts = facts.set("pie", true)
    facts = facts.set("platform", "macos")
    facts = facts.set("minos", toolchain_lib.MACOS_DEPLOYMENT_TARGET)
    facts = facts.set("dependencies", any_list([
      "/usr/lib/libSystem.B.dylib", "/usr/lib/libc++.1.dylib",
      "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
    ]))
  } else {
    let pieces = triple.split(separator: "-")
    facts = facts.set("arch", pieces[0])
    facts = facts.set("stack_nx", true)
    facts = facts.set("dependencies", any_list([]))
    facts = facts.set("interpreter", null)
  }
  facts
}

test every_release_target_has_a_build_configuration {
  for triple in targets.TRIPLES {
    let config = bunbuild_lib.target_config(triple)?
    assert config.arch in ["x64", "aarch64"], triple
  }
}

test a_conforming_executable_passes_on_every_target {
  for triple in targets.TRIPLES {
    let failures = qualify_lib.binary_failures(triple, good_facts(triple))
    let listed = failures.join(separator: ", ")
    assert failures.len() == 0, f"{triple}: {listed}"
  }
}

test an_executable_for_another_architecture_fails {
  for triple in targets.TRIPLES {
    var facts = good_facts(triple)
    let arch = facts.get("arch")?.require(Str)?
    facts = facts.set("arch", if arch != "x86_64" { "x86_64" } else { "aarch64" })
    let failures = qualify_lib.binary_failures(triple, facts)
    let joined = failures.join(separator: " ")
    assert "architecture" in joined, triple
  }
}

test search_paths_fail_on_every_target {
  for triple in targets.TRIPLES {
    var facts = good_facts(triple)
    facts = facts.set("rpaths", any_list(["/opt/lib"]))
    let failures = qualify_lib.binary_failures(triple, facts)
    assert failures.len() == 1, triple
  }
}

test linux_must_be_fully_static_with_a_non_executable_stack {
  for triple in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"] {
    let pieces = triple.split(separator: "-")
    let arch = pieces[0]
    var facts = good_facts(triple)
    facts = facts.set("interpreter", f"/lib/ld-musl-{arch}.so.1")
    facts = facts.set("dependencies", any_list(["libc.so"]))
    facts = facts.set("stack_nx", false)
    assert qualify_lib.binary_failures(triple, facts).len() == 3, triple
  }
}

test portable_bun_loads_native_modules_with_only_musl {
  let triple = "x86_64-unknown-linux-musl"
  var facts = good_facts(triple)
  assert qualify_lib.binary_failures(triple, facts, portable: true).len() == 2
  facts = facts.set("interpreter", "/lib/ld-musl-x86_64.so.1")
  facts = facts.set("dependencies", any_list(["libc.musl-x86_64.so.1"]))
  assert qualify_lib.binary_failures(triple, facts, portable: true) == []
  assert qualify_lib.binary_failures(triple, facts).len() == 2
  facts = facts.set("dependencies", any_list(["libc.musl-x86_64.so.1", "libfoo.so"]))
  assert qualify_lib.binary_failures(triple, facts, portable: true).len() == 1
  var native: List[Str] = []
  for check in qualify_lib.functional_checks("1.5.0", support.repeated("0", 40), triple, portable: true) {
    if check.name in ["napi", "ffi"] and check.succeeds { native += [check.name] }
  }
  assert native == ["napi", "ffi"]
}

test linux_static_executables_need_not_be_position_independent {
  var facts = good_facts("x86_64-unknown-linux-musl")
  facts = facts.set("pie", false)
  assert qualify_lib.binary_failures("x86_64-unknown-linux-musl", facts) == []
}

test darwin_requires_position_independence {
  var facts = good_facts("aarch64-apple-darwin")
  facts = facts.set("pie", false)
  let failures = qualify_lib.binary_failures("aarch64-apple-darwin", facts)
  let joined = failures.join(separator: "; ")
  assert "position independent" in joined, joined
}

test linux_requires_native_loading_to_fail_cleanly_and_darwin_to_work {
  for triple in targets.TRIPLES {
    var checks: Map[Any] = {}
    for check in qualify_lib.functional_checks("1.4.6", support.repeated("0", 40), triple) {
      checks = checks.set(check.name, check)
    }
    for name in ["napi", "ffi"] {
      let check = checks.get(name)?.require(qualify_lib.Check)?
      if triple.ends_with("linux-musl") {
        assert !check.succeeds, name
        assert check.stderr == qualify_lib.STATIC_DLOPEN_ERROR, name
      } else {
        assert check.succeeds, name
      }
    }
  }
}

test a_crash_instead_of_a_dlopen_error_fails_qualification {
  var napi: qualify_lib.Check? = null
  for check in qualify_lib.functional_checks("1.4.6", support.repeated("0", 40), "x86_64-unknown-linux-musl") {
    if check.name == "napi" {
      napi = check
    }
  }
  let chosen = napi ?? qualify_lib.Check(
    name: "napi", argv: [], stdout: null, cwd: ".", succeeds: false, stderr: null)
  let crashed = qualify_lib.check_failure(chosen, qualify_lib.CheckResult(code: -11, stdout: "", stderr: ""))
  assert crashed != null
  assert "lacks" in (crashed ?? ""), crashed ?? ""
  let refused = qualify_lib.check_failure(chosen,
    qualify_lib.CheckResult(code: 1, stdout: "", stderr: f"error: {qualify_lib.STATIC_DLOPEN_ERROR}\n"))
  assert refused == null
}

test darwin_requires_the_pinned_deployment_target_and_system_libraries {
  let triple = "aarch64-apple-darwin"
  var newer = good_facts(triple)
  newer = newer.set("minos", "15.0")
  let failures = qualify_lib.binary_failures(triple, newer)
  let joined = failures.join(separator: " ;")
  let joined_message = failures.join(separator: "; ")
  assert "expected macos 13.0" in joined_message, joined_message
  var foreign = good_facts(triple)
  foreign = foreign.set("dependencies", any_list([
    "/usr/lib/libSystem.B.dylib", "/opt/homebrew/lib/libicuuc.77.dylib",
  ]))
  let foreign_failures = qualify_lib.binary_failures(triple, foreign)
  let foreign_joined = foreign_failures.join(separator: "; ")
  assert "/opt/homebrew/lib/libicuuc.77.dylib" in foreign_joined, foreign_joined
}

test linux_icu_uses_the_target_architecture {
  for item in [
    {triple: "x86_64-unknown-linux-musl", machine: "x86_64"},
    {triple: "aarch64-unknown-linux-musl", machine: "aarch64"},
  ] {
    let floor = product_lib.cflags(item.triple)?.join(separator: " ")
    let env = bunbuild_lib.icu_environment(item.triple, Path("/llvm/bin"), Path("/sysroot"), floor)?
    assert wrapping_prefix(env, "CC") == f"/llvm/bin/clang --target={item.machine}-alpine-linux-musl --sysroot=/sysroot"
    assert wrapping_prefix(env, "CXX") == f"/llvm/bin/clang++ --target={item.machine}-alpine-linux-musl --sysroot=/sysroot"
    assert floor in wrapping_prefix(env, "CFLAGS"), floor
    assert floor in wrapping_prefix(env, "CXXFLAGS"), floor
  }
}

proc wrapping_prefix(env: Map[Bytes], name: Str) -> Str {
  process_lib.environment_get(env, name) ?? ""
}

test icu_rejects_non_linux_targets {
  var inputs: Map[Path] = {}
  let root = Path("/root")
  match bunbuild_lib.prepare_icu(root, "aarch64-apple-darwin", inputs, Path("/webkit"), Path("/llvm/bin"), null) {
    Ok(_) => test.fail("ICU accepted a Darwin target")
    Err(failure) => assert "not yet qualified" in failure.message, failure.message
  }
}

test every_target_has_the_fleet_cpu_floor {
  let expected = targets.TRIPLES |> sort |> collect()
  assert (product_lib.CFLAGS.keys() |> sort |> collect()) == expected
  assert (product_lib.RUSTFLAGS.keys() |> sort |> collect()) == expected
  assert product_lib.cflags("x86_64-unknown-linux-musl")? == ["-march=x86-64-v3", "-madx", "-maes", "-mpclmul"]
  assert product_lib.cflags("aarch64-unknown-linux-musl")? == ["-march=armv8-a+crypto"]
  assert product_lib.cflags("aarch64-apple-darwin")? == ["-mcpu=apple-m1"]
}

test bun_driver_builds_at_the_fleet_cpu_floor {
  let root = support.repo_root()?
  let patch = (root / "patches" / "bun" / "cpu-floor.patch").read_text()?
  var added_lines: List[Str] = []
  var removed_lines: List[Str] = []
  for line in patch.lines() {
    if line.starts_with("+") {
      added_lines += [line]
    }
    if line.starts_with("-") {
      removed_lines += [line]
    }
  }
  let added = added_lines.join(separator: "\n")
  let removed = removed_lines.join(separator: "\n")
  let x64_flags = product_lib.cflags("x86_64-unknown-linux-musl")?
  var quoted_flags: List[Str] = []
  for flag in x64_flags {
    quoted_flags += [f"\"{flag}\""]
  }
  let x64 = quoted_flags.join(separator: ", ")
  assert f"flag: [{x64}]," in added
  assert "flag: \"-march=nehalem\"," in removed
  assert "flag: \"-march=armv8-a+crc+crypto\"," in added
  assert "\"-madx\": \"adx\", \"-maes\": \"aes\", \"-mpclmul\": \"pclmulqdq\"" in added
  assert "cpu-floor.patch" in toolchain_lib.BUN_PATCHES
  let args = bunbuild_lib.driver_args(
    Path("/bun"), "x86_64-unknown-linux-musl", Path("/build"), Path("/cache"))?
  var has_baseline = false
  for arg in args {
    if match arg { text is Str => text == "--baseline=off", else => false } {
      has_baseline = true
    }
  }
  assert has_baseline
  let darwin_args = bunbuild_lib.driver_args(
    Path("/bun"), "aarch64-apple-darwin", Path("/build"), Path("/cache"))?
  var has_target = false
  var has_canary = false
  for arg in darwin_args {
    if match arg { text is Str => text == "--osxDeploymentTarget=13.0", else => false } {
      has_target = true
    }
    if match arg { text is Str => text == "--canary=off", else => false } {
      has_canary = true
    }
  }
  assert has_target
  assert has_canary
}

proc darwin_environment(ctx: TestContext, name: Str) -> Result[Map[Bytes], Error] {
  let root = support.scratch(ctx, name)?
  var upstream: Map[Any] = {}
  upstream = upstream.set("revision", support.repeated("0", 40))
  var bootstrap: Map[Any] = {}
  bootstrap = bootstrap.set("upstream", upstream)
  common.write_json_atomic(root / "bootstrap.lock.json", bootstrap)?
  var vendor: Map[Path] = {}
  let language = toolchain_lib.LanguageInputs(
    rust: Path("/rust"), bootstrap_bun: Path("/bun/bun"), source: Path("/root/source"),
    cargo_home: Path("/cargo"), inventory: Path("/inventory.json"),
    bun_install_cache: Path("/bic"), vendor: vendor,
  )
  var inputs: Map[Path] = {}
  let prepared = bunbuild_lib.Prepared(
    inputs: inputs, language: language, webkit: Path("/webkit"), llvm_bin: Path("/llvm/bin"),
    gluon_bin: Path("/gluon"), cmake_bin: Path("/cmake"), git_bin: Path("/git"), sysroot: null,
    build_dir: Path("/build"), cache: "off", kache: null, cache_dir: Path("/cache"),
    nodejs_headers: Path("/cache"), icu: null,
  )
  bunbuild_lib.build_environment(prepared, "aarch64-apple-darwin", root, "/sdk")
}

test darwin_builds_against_the_pinned_deployment_target { |ctx|
  let env = darwin_environment(ctx, "darwin-env")?
  assert wrapping_prefix(env, "SDKROOT") == "/sdk"
  assert wrapping_prefix(env, "BUN_BUILD_SEPARATE_DSYM") == "off"
  assert wrapping_prefix(env, "MACOSX_DEPLOYMENT_TARGET") == "13.0"
}

test the_build_reports_the_pinned_bun_commit_on_every_ci_host { |ctx|
  let env = darwin_environment(ctx, "revision-env")?
  for name in ["BUILDKITE_COMMIT", "GITHUB_SHA", "GIT_SHA"] {
    assert wrapping_prefix(env, name) == support.repeated("0", 40), name
  }
}
