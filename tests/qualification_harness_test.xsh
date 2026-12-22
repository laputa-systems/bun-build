##! Qualification harness failures: identity, capabilities and cache mismatches.

use cachecheck_lib
use common
use process_lib
use qualify_lib
use support

const REVISION = "eb788fcfeac80f6e701a25086672237775e02fe3"
const TRIPLE = "x86_64-unknown-linux-musl"

const FAKE_BUN = r"""#!/bin/sh
case "$1" in
  --version) echo 1.4.6 ;;
  --revision) echo "${FAKE_REVISION:-1.4.6+eb788fcfe}" ;;
  sqlite.ts) echo "error: Cannot find module bun:sqlite" >&2; exit 1 ;;
  install) [ "$2" = --frozen-lockfile ] && exit "${FAKE_FROZEN_EXIT:-1}"; exit 0 ;;
  *) echo "${FAKE_STDOUT:-}" ;;
esac
"""

proc fake_bun(directory: Path) -> Result[Path, Error] {
  let executable = directory / "bun"
  executable.write(FAKE_BUN)?
  executable.chmod(0o755)?
  Ok(executable)
}

proc run_checks(ctx: TestContext, names: List[Str], pairs: List[support.StrPair]) -> Result[List[Str], Error] {
  let work = support.scratch(ctx, "harness")?
  let executable = fake_bun(work)?
  let repository = support.repo_root()?
  let fixtures = qualify_lib.prepare_workspace(repository, work / "qualify")?
  (fixtures / "app" / "bun.lock").write("{}\n")?
  var checks: List[qualify_lib.Check] = []
  for check in qualify_lib.functional_checks("1.4.6", REVISION, TRIPLE) {
    if check.name in names {
      checks += [check]
    }
  }
  let env = support.test_environment(pairs)
  let outcome = qualify_lib.run_functional(executable, checks, fixtures, env)?
  Ok(outcome.failures)
}

test a_wrong_source_revision_fails { |ctx|
  let failures = run_checks(ctx, ["version", "revision"], [
    support.StrPair(key: "FAKE_REVISION", value: "1.4.6+0123456789"),
  ])?
  assert failures.len() == 1, failures.join(separator: "; ")
  assert "revision" in failures[0], failures[0]
}

test a_missing_capability_fails { |ctx|
  let failures = run_checks(ctx, ["sqlite"], [])?
  assert failures.len() == 1, failures.join(separator: "; ")
  assert "sqlite: expected to succeed" in failures[0], failures[0]
}

test a_frozen_lockfile_that_installs_anyway_fails { |ctx|
  assert run_checks(ctx, ["frozen-lockfile"], [])? == []
  let failures = run_checks(ctx, ["frozen-lockfile"], [
    support.StrPair(key: "FAKE_FROZEN_EXIT", value: "0"),
  ])?
  assert "frozen-lockfile: expected to fail" in failures[0], failures[0]
}

test output_must_contain_the_expected_line {
  let check = qualify_lib.Check(
    name: "http", argv: ["{bun}", "http.ts"], stdout: "http ok", cwd: ".", succeeds: true, stderr: null)
  assert qualify_lib.check_failure(check, qualify_lib.CheckResult(code: 0, stdout: "noise\nhttp ok\n", stderr: "")) == null
  let failure = qualify_lib.check_failure(check,
    qualify_lib.CheckResult(code: 0, stdout: "http okay\n", stderr: ""))
  assert failure != null
  assert "lacks 'http ok'" in (failure ?? ""), failure ?? ""
}

test root_home_is_distinct_from_virtual_roots_and_icu_resources {
  let home = Path("/root")
  let zero = bytes.from_ints([0])?
  let embedded = bytes.concat([
    bytes.from_text(r"/$bunfs/root/compiled.js"), zero,
    bytes.from_text(r"B:/~BUN/root/"), zero,
    bytes.from_text(r"icudt79l/root.res"), zero,
    bytes.from_text(r"crypto/root_certs.cpp"),
  ])?
  assert !qualify_lib.contains_build_path(embedded, home)
  for leaked in [r"/root", r"source=/root/.cargo/registry", r"-I/root/include"] {
    let contents = bytes.concat([embedded, zero, bytes.from_text(leaked)])?
    assert qualify_lib.contains_build_path(contents, home), leaked
  }
}

proc good_facts() -> Map[Any] {
  var facts: Map[Any] = {}
  facts = facts.set("arch", "x86_64")
  facts = facts.set("stack_nx", true)
  facts = facts.set("rpaths", blob_list())
  facts = facts.set("interpreter", null)
  facts = facts.set("dependencies", blob_list())
  facts = facts.set("leaked_paths", blob_list())
  facts
}

proc blob_list() -> List[Any] {
  let empty: List[Any] = []
  empty
}

test a_loader_shared_libraries_and_leaked_paths_fail {
  let good = good_facts()
  assert qualify_lib.binary_failures(TRIPLE, good) == []
  var bad = good
  bad = bad.set("interpreter", "/lib/ld-musl-x86_64.so.1")
  let dependencies: List[Any] = ["libc.so"]
  bad = bad.set("dependencies", dependencies)
  let leaked: List[Any] = ["/home/builder"]
  bad = bad.set("leaked_paths", leaked)
  let failures = qualify_lib.binary_failures(TRIPLE, bad)
  assert failures.len() == 3, failures.join(separator: "; ")
}

test package_mismatch_fails_even_when_build_artifacts_match { |ctx|
  let root = support.scratch(ctx, "package-mismatch")?
  let comparison = cachecheck_lib.compare_artifacts(map_digest("a.o", "1"), map_digest("a.o", "1"))
  let failures = cachecheck_lib.run_failures("cold", comparison, false)?
  assert "cold: package archive differs" in failures, failures.join(separator: "; ")
  var runs: Map[Any] = {}
  var cold: Map[Any] = {}
  cold = cold.set("package_matches", false)
  runs = runs.set("cold", cold)
  var warm: Map[Any] = {}
  warm = warm.set("package_matches", true)
  runs = runs.set("warm", warm)
  var mutations: Map[Any] = {}
  let report_path = cachecheck_lib.write_report(root, TRIPLE, root / "kache", 1, "reference",
                                                runs, ["cold: package archive differs"], mutations)?
  let document = support.json_object(report_path.read_text()?)?
  let runs_value = document.get("runs")?.require(Map[Any])?
  assert runs_value.get("cold")?.require(Map[Any])?.get("package_matches")? == false
  assert runs_value.get("warm")?.require(Map[Any])?.get("package_matches")? == true
}

proc map_digest(name: Str, digest: Str) -> Map[Str] {
  var result: Map[Str] = {}
  result = result.set(name, digest)
  result
}
