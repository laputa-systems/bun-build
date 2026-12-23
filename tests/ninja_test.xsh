##! Differential parity tests between the Gluon executor and genuine Ninja.

use common
use process_lib
use support
use targets
use toolchain_lib

type NinjaSetup = {triple: Str, gluon: Path, oracle: Path, inputs: Map[Path]}
type CommandResult = {code: Int, stdout: Str, stderr: Str}

proc ninja_setup() -> Result[NinjaSetup, Error] {
  let repo = support.repo_root()?
  let configured = env.get_or("TARGET", "")?
  let triple = if configured != "" {
    configured
  } else {
    targets.native_target()?.triple
  }
  let gluon = toolchain_lib.owned_tool_bin(repo, "gluon", triple)? / "ninja"
  let inputs = toolchain_lib.input_paths(repo, triple)?
  let oracle = toolchain_lib.prepare_ninja(repo, triple, inputs)?
  Ok(NinjaSetup(triple:, gluon:, oracle:, inputs:))
}

proc run_program(argv: List[Any], cwd: Path, timeout_ms: Int) -> Result[CommandResult, Error] {
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  let words = process_lib.command_strings(argv)
  let plan = process.command_argv(words[0], words, cwd: cwd, new_session: true, stdout: out_path, stderr: err_path)
  let child = spawn plan ?
  let started = time.now()
  var code = 1
  var timed_out = false
  loop {
    let done = process.wait_timeout([child], 100ms)?
    if let completed = done {
      let status = completed.status
      if status.signaled() {
        code = 128 + (status.signal_number() ?? 0)
      } else {
        code = status.exit_code() ?? 1
      }
      break
    }
    if timeout_ms > 0 and time.now() - started >= timeout_ms {
      let _ = process.kill_group(child.pid, signal: "KILL")
      let _ = wait [child]
      timed_out = true
      break
    }
  }
  let stdout = if out_path.exists()? { out_path.read_text()? } else { "" }
  let stderr = if err_path.exists()? { err_path.read_text()? } else { "" }
  if timed_out {
    let listed = words.join(separator: " ")
    return Err(error.failure(f"command timed out after {timeout_ms}ms: {listed}"))
  }
  Ok(CommandResult(code:, stdout:, stderr:))
}

proc run_ninja(executable: Path, cwd: Path, extra: List[Str]) -> Result[CommandResult, Error] {
  var argv: List[Any] = [executable]
  for item in extra {
    argv += [item]
  }
  run_program(argv, cwd, 0)
}

proc run_isolated(argv: List[Any], cwd: Path) -> Result[CommandResult, Error] {
  run_program(argv, cwd, 15000)
}

proc command_lines(stdout: Str) -> List[Str] {
  var lines: List[Str] = []
  for line in stdout.lines() {
    if line.starts_with("[") and "] " in line {
      let parts = line.split(separator: "] ", maxsplit: 1)
      lines += [parts[1]]
    } else {
      lines += [line]
    }
  }
  lines
}

proc make_newer(path: Path, output: Path) -> Result[Unit, Error] {
  let path_time = fs.stat(path)?.mtime_ns
  let output_time = fs.stat(output)?.mtime_ns
  let stamp = if path_time > output_time + 1 { path_time } else { output_time + 1 }
  fs.set_times(path, mtime_ns: stamp)?
  Ok(())
}

proc write_validation_fixture(directory: Path, validation_command: Str) -> Result[Unit, Error] {
  directory.mkdir(parents: true)?
  (directory / "build.ninja").write(
    "rule make\n"
    + "  command = printf artifact > artifact && printf x >> artifact.count\n"
    + "rule check\n"
    + f"  command = {validation_command}\n"
    + "build artifact: make seed |@ artifact.validate\n"
    + "build artifact.validate: check artifact\n")?
  (directory / "seed").write("seed")?
  Ok(())
}

proc write_regeneration_fixture(directory: Path) -> Result[Unit, Error] {
  directory.mkdir(parents: true)?
  let manifest = "rule regen\n"
    + "  command = cp build.ninja.in build.ninja\n"
    + "rule copy\n"
    + "  command = cp seed out\n"
    + "build build.ninja: regen build.ninja.in\n"
    + "build out: copy seed\n"
    + "default out\n"
  (directory / "build.ninja.in").write(manifest)?
  (directory / "build.ninja").write(manifest)?
  (directory / "seed").write("seed")?
  fs.set_times(directory / "build.ninja", mtime_sec: 1000000)?
  fs.set_times(directory / "build.ninja.in", mtime_sec: 2000000)?
  Ok(())
}

const EDGE_SH = r"""#!/bin/sh
action=$1
echo "$action" >> trace
if [ "$action" = generate ]; then
  content=$(head -n 1 generator.in)
  if [ ! -f generated.h ] || [ "$(cat generated.h)" != "$content" ]; then
    printf '%s' "$content" > generated.h
  fi
elif [ "$action" = compile ]; then
  inputs=$(cat "$2")
  result=""
  for name in $inputs; do
    if [ -n "$result" ]; then result="$result|"; fi
    result="$result$(cat "$name")"
  done
  printf '%s' "$result" > object
  printf 'object: %s\n' "$inputs" > object.d
elif [ "$action" = finish ]; then
  if [ ! -f permit ]; then exit 1; fi
  result=$(cat object)
  if [ "$#" -gt 1 ]; then result="$result|$2"; fi
  printf '%s' "$result" > result
fi
"""

proc write_incremental_fixture(directory: Path) -> Result[Unit, Error] {
  directory.mkdir(parents: true)?
  (directory / "build.ninja").write(
    "rule generate\n"
    + "  command = sh edge.sh generate\n"
    + "  restat = 1\n"
    + "rule compile\n"
    + "  command = sh edge.sh compile $out.rsp\n"
    + "  rspfile = $out.rsp\n"
    + "  rspfile_content = generated.h header.h source.cc\n"
    + "  depfile = $out.d\n"
    + "  deps = gcc\n"
    + "rule finish\n"
    + "  command = sh edge.sh finish\n"
    + "build generated.h: generate generator.in\n"
    + "build object: compile source.cc || generated.h\n"
    + "build result: finish object\n"
    + "default result\n")?
  (directory / "edge.sh").write(EDGE_SH)?
  (directory / "generator.in").write("generated\n")?
  (directory / "header.h").write("header")?
  (directory / "source.cc").write("source")?
  Ok(())
}

proc interrupt_script(kill_command: Str) -> Str {
  "#!/bin/sh\n"
    + "if [ ! -e started ]; then\n"
    + "  printf '%s' \"$$\" > command.pid\n"
    + "  printf started > started\n"
    + f"  {kill_command}\n"
    + "  while :; do sleep 1; done\n"
    + "fi\n"
    + "printf complete > result\n"
}

proc running_command(directory: Path) -> Result[Int?, Error] {
  let recorded = directory / "command.pid"
  return Ok(null) when !recorded.exists()?
  let pid = recorded.read_text()?.parse_int()?
  match process.kill(pid, signal: "0") {
    Err(failure) if failure.errno == 3 => Ok(null)
    Err(failure) => Err(failure)
    Ok(_) => Ok(pid)
  }
}

proc kill_command(directory: Path) -> Result[Unit, Error] {
  if let pid = running_command(directory)? {
    process.kill(pid, signal: "KILL")?
  }
  Ok(())
}

proc assert_command_stopped(directory: Path, executor: Str) -> Result[Unit, Error] {
  assert (directory / "command.pid").exists()?, f"{executor}: the command did not record its process"
  for _ in range(50) {
    if running_command(directory)? == null {
      (directory / "command.pid").remove()?
      return Ok(())
    }
    time.sleep(100ms)?
  }
  test.fail(f"{executor}: the command outlived the interrupted build")
}

proc assert_validation_parity(oracle: Path, gluon: Path, oracle_dir: Path, gluon_dir: Path) -> Result[Unit, Error] {
  let first_oracle = run_ninja(oracle, oracle_dir, ["artifact"])?
  let first_gluon = run_ninja(gluon, gluon_dir, ["artifact"])?
  assert first_oracle.code == 0, first_oracle.stderr + first_oracle.stdout
  assert first_gluon.code == first_oracle.code, first_gluon.stderr + first_gluon.stdout
  assert command_lines(first_gluon.stdout) == command_lines(first_oracle.stdout)
  for directory in [oracle_dir, gluon_dir] {
    assert (directory / "artifact").read_text()? == "artifact"
    assert (directory / "artifact.validate").read_text()? == "checked"
    assert (directory / "artifact.count").read_text()? == "x"
  }
  let second_oracle = run_ninja(oracle, oracle_dir, ["artifact"])?
  let second_gluon = run_ninja(gluon, gluon_dir, ["artifact"])?
  assert "no work to do" in second_oracle.stdout, second_oracle.stdout
  assert second_gluon.code == second_oracle.code
  assert second_gluon.stdout == second_oracle.stdout
  for directory in [oracle_dir, gluon_dir] {
    (directory / "artifact.validate").remove()?
  }
  let third_oracle = run_ninja(oracle, oracle_dir, ["artifact"])?
  let third_gluon = run_ninja(gluon, gluon_dir, ["artifact"])?
  assert third_oracle.code == 0, third_oracle.stderr + third_oracle.stdout
  assert third_gluon.code == third_oracle.code, third_gluon.stderr + third_gluon.stdout
  assert command_lines(third_gluon.stdout) == command_lines(third_oracle.stdout)
  for directory in [oracle_dir, gluon_dir] {
    assert (directory / "artifact.validate").read_text()? == "checked"
    assert (directory / "artifact.count").read_text()? == "x"
  }
  Ok(())
}

test validation_that_depends_on_its_product_matches_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "validation-product")?
  let oracle = root / "oracle"
  let gluon = root / "gluon"
  let validation = "test -e artifact && printf checked > artifact.validate"
  write_validation_fixture(oracle, validation)?
  let _ = fs.copy_tree(oracle, gluon, parents: true, overwrite: true)?
  assert_validation_parity(setup.oracle, setup.gluon, oracle, gluon)?
}

test validation_failure_matches_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "validation-failure")?
  let oracle = root / "oracle"
  let gluon = root / "gluon"
  write_validation_fixture(oracle, "false")?
  write_validation_fixture(gluon, "false")?
  let oracle_result = run_ninja(setup.oracle, oracle, ["artifact"])?
  let gluon_result = run_ninja(setup.gluon, gluon, ["artifact"])?
  assert oracle_result.code != 0
  assert gluon_result.code == oracle_result.code
  for directory in [oracle, gluon] {
    assert (directory / "artifact").read_text()? == "artifact"
  }
}

test build_rule_may_follow_a_line_continuation_like_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "continuation")?
  var results: List[CommandResult] = []
  var dirs: List[Path] = []
  for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
    let directory = root / item.name
    directory.mkdir()?
    (directory / "build.ninja").write(
      "rule mkdir_stamp\n"
      + "  command = mkdir -p $dir && touch $out\n"
      + "build obj/.dir: $\n"
      + "    mkdir_stamp\n"
      + "  dir = obj\n")?
    let result = run_ninja(item.executable, directory, ["obj/.dir"])?
    results += [result]
    dirs += [directory]
  }
  assert results[0].code == 0, results[0].stderr + results[0].stdout
  assert results[1].code == results[0].code, results[1].stderr + results[1].stdout
  for directory in dirs {
    assert (directory / "obj").is_dir() ?? false
    assert common.is_file(directory / "obj" / ".dir")
  }
}

test manifest_regeneration_restat_and_second_noop_match_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "regeneration")?
  var second_stdouts: List[Str] = []
  for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
    let directory = root / item.name
    write_regeneration_fixture(directory)?
    let first = run_ninja(item.executable, directory, [])?
    assert first.code == 0, first.stderr + first.stdout
    let restat = run_ninja(item.executable, directory, ["-t", "restat", "build.ninja"])?
    assert restat.code == 0, restat.stderr + restat.stdout
    let second = run_ninja(item.executable, directory, [])?
    assert second.code == 0, second.stderr + second.stdout
    second_stdouts += [second.stdout]
    assert (directory / "out").read_text()? == "seed"
    assert (directory / "build.ninja").read_text()? == (directory / "build.ninja.in").read_text()?
  }
  assert second_stdouts[0] == second_stdouts[1]
  assert "no work to do" in second_stdouts[0]
}

test incremental_dependencies_restat_and_failure_resume_match_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "incremental")?
  var observations: List[List[Str]] = []
  for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
    let directory = root / item.name
    write_incremental_fixture(directory)?
    var codes: List[Str] = []
    var command_log: List[Str] = []
    let first = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{first.code}"]
    command_log += [command_lines(first.stdout).join(separator: "\n")]
    assert first.code != 0, first.stdout + first.stderr
    assert !((directory / "result").exists() ?? false)
    assert (directory / "trace").read_text()?.lines() == ["generate", "compile", "finish"]
    (directory / "permit").write("yes")?
    let resumed = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{resumed.code}"]
    command_log += [command_lines(resumed.stdout).join(separator: "\n")]
    assert resumed.code == 0, resumed.stdout + resumed.stderr
    assert (directory / "trace").read_text()?.lines() == ["generate", "compile", "finish", "finish"]
    assert (directory / "result").read_text()? == "generated|header|source"
    let noop = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{noop.code}"]
    command_log += [command_lines(noop.stdout).join(separator: "\n")]
    assert noop.code == 0, noop.stdout + noop.stderr
    assert "no work to do" in noop.stdout
    (directory / "generator.in").write("generated\nunchanged output\n")?
    make_newer(directory / "generator.in", directory / "generated.h")?
    let restat = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{restat.code}"]
    command_log += [command_lines(restat.stdout).join(separator: "\n")]
    assert restat.code == 0, restat.stdout + restat.stderr
    let after_restat = (directory / "trace").read_text()?.lines()
    assert after_restat[after_restat.len() - 1] == "generate"
    let restat_noop = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{restat_noop.code}"]
    command_log += [command_lines(restat_noop.stdout).join(separator: "\n")]
    assert "no work to do" in restat_noop.stdout
    (directory / "header.h").write("changed")?
    make_newer(directory / "header.h", directory / "object")?
    let changed = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{changed.code}"]
    command_log += [command_lines(changed.stdout).join(separator: "\n")]
    assert changed.code == 0, changed.stdout + changed.stderr
    let trace_lines = (directory / "trace").read_text()?.lines()
    assert trace_lines[trace_lines.len() - 2] == "compile"
    assert trace_lines[trace_lines.len() - 1] == "finish"
    assert (directory / "result").read_text()? == "generated|changed|source"
    let changed_noop = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{changed_noop.code}"]
    assert "no work to do" in changed_noop.stdout
    (directory / "object").remove()?
    let restored = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{restored.code}"]
    command_log += [command_lines(restored.stdout).join(separator: "\n")]
    assert restored.code == 0, restored.stdout + restored.stderr
    let restored_trace = (directory / "trace").read_text()?.lines()
    assert restored_trace[restored_trace.len() - 2] == "compile"
    assert restored_trace[restored_trace.len() - 1] == "finish"
    let manifest_path = directory / "build.ninja"
    manifest_path.write(manifest_path.read_text()?.replace(
      from: "sh edge.sh finish", with: "sh edge.sh finish configured"))?
    let configured = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{configured.code}"]
    command_log += [command_lines(configured.stdout).join(separator: "\n")]
    assert configured.code == 0, configured.stdout + configured.stderr
    let configured_trace = (directory / "trace").read_text()?.lines()
    assert configured_trace[configured_trace.len() - 1] == "finish"
    assert (directory / "result").read_text()? == "generated|changed|source|configured"
    let final_noop = run_ninja(item.executable, directory, ["-j4", "-v"])?
    codes += [f"{final_noop.code}"]
    assert "no work to do" in final_noop.stdout
    observations += [codes]
    var summary: List[Str] = [codes.join(separator: ","), (directory / "trace").read_text()?,
      (directory / "result").read_text()?]
    var python_lines: List[Str] = []
    for text in command_log {
      for line in text.lines() {
        if line.starts_with("sh edge.sh ") {
          python_lines += [line]
        }
      }
    }
    summary += [python_lines.join(separator: "\n")]
    observations += [summary]
  }
  assert observations[0] == observations[2]
  assert observations[1] == observations[3]
}

test rust_multi_output_and_absolute_alias_match_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "rust-alias")?
  var observations: List[Str] = []
  for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
    let directory = root / item.name
    directory.mkdir()?
    let alias = directory / "libfixture.rlib"
    (directory / "build.ninja").write(
      "rule rustc\n"
      + "  command = printf rlib > libfixture.rlib && printf rmeta > libfixture.rmeta && printf x >> trace\n"
      + "rule use\n"
      + "  command = cat libfixture.rmeta > result\n"
      + "build libfixture.rlib libfixture.rmeta: rustc | unit.json\n"
      + "  early_output_prefix = @ninja-early-output@\n"
      + "build result: use libfixture.rmeta\n"
      + f"build {alias}: phony libfixture.rlib\n"
      + "default result\n")?
    (directory / "unit.json").write("{}")?
    let first = run_ninja(item.executable, directory, ["-j4", "result", alias.display()])?
    assert first.code == 0, first.stdout + first.stderr
    assert (directory / "result").read_text()? == "rmeta"
    assert (directory / "libfixture.rlib").read_text()? == "rlib"
    let noop = run_ninja(item.executable, directory, ["result", alias.display()])?
    assert "no work to do" in noop.stdout
    (directory / "libfixture.rmeta").remove()?
    let rebuilt = run_ninja(item.executable, directory, ["result", alias.display()])?
    assert rebuilt.code == 0, rebuilt.stdout + rebuilt.stderr
    assert (directory / "trace").read_text()? == "xx"
    let result_text = (directory / "result").read_text()?
    observations += [f"{first.code},{rebuilt.code},{result_text}"]
  }
  assert observations[0] == observations[1]
}

test depth_one_pool_serializes_independent_jobs { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "pool")?
  for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
    let directory = root / item.name
    directory.mkdir()?
    fs.mkfifo(directory / "started", 0o600)?
    fs.mkfifo(directory / "release", 0o600)?
    (directory / "build.ninja").write(
      "pool single\n"
      + "  depth = 1\n"
      + "rule first\n"
      + "  command = printf 'x\\n' > started && read x < release && printf done > first\n"
      + "  pool = single\n"
      + "rule second\n"
      + "  command = test -f first && printf done > second\n"
      + "  pool = single\n"
      + "rule release\n"
      + "  command = read x < started && printf 'x\\n' > release && printf done > released\n"
      + "build first: first\n"
      + "build second: second\n"
      + "build released: release\n"
      + "default first second released\n")?
    let result = run_isolated([item.executable, "-j3"], directory)?
    assert result.code == 0, result.stdout + result.stderr
    assert (directory / "second").read_text()? == "done"
  }
}

test interrupted_build_resumes_like_oracle { |ctx|
  let setup = ninja_setup()?
  let root = support.scratch(ctx, "interrupt")?
  var observations: List[Str] = []
  for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
    let directory = root / item.name
    directory.mkdir()?
    (directory / "build.ninja").write(
      "rule interrupted\n"
      + "  command = exec sh interrupt.sh\n"
      + "build result: interrupted\n"
      + "default result\n")?
    (directory / "interrupt.sh").write(interrupt_script(r"""kill -INT "$PPID" """))?
    defer { kill_command(directory)? }
    let interrupted = run_isolated([item.executable], directory)?
    assert interrupted.code != 0, interrupted.stdout + interrupted.stderr
    assert_command_stopped(directory, item.name)?
    assert !((directory / "result").exists() ?? false)
    let resumed = run_ninja(item.executable, directory, [])?
    assert resumed.code == 0, resumed.stdout + resumed.stderr
    assert (directory / "result").read_text()? == "complete"
    let noop = run_ninja(item.executable, directory, [])?
    assert "no work to do" in noop.stdout
    let result_text = (directory / "result").read_text()?
    observations += [f"{interrupted.code},{resumed.code},{result_text}"]
  }
  assert observations[0] == observations[1]
}

test bun_driver_propagates_executor_and_process_group_interrupts { |ctx|
  let setup = ninja_setup()?
  let repo = support.repo_root()?
  let inputs = setup.inputs
  let source_dir = support.scratch(ctx, "bun-driver-source")?
  (source_dir / "scripts").mkdir(parents: true)?
  let bun_archive = inputs.get("bun")?
  let entries = archive.list(bun_archive, .Tar, compression: .Gzip)? |> collect()
  var member: Path? = null
  for entry in entries {
    if entry.kind == .File {
      let pieces = entry.path.display().split(separator: "/")
      if pieces.len() == 3 and entry.path.display().ends_with("/scripts/build.ts") {
        member = entry.path
      }
    }
  }
  if member == null {
    return Err(error.failure("Bun source archive lacks scripts/build.ts"))
  }
  let work = fs.tempdir()?
  defer { let _ = work.close() }
  let tree = work.host_path()? / "tree"
  let selected = [member ?? Path("")]
  match archive.extract(bun_archive, tree, .Tar, compression: .Gzip, members: selected,
                        collision: .Replace, links: .Refuse, special: .Refuse, modes: .Plain) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(f"cannot extract scripts/build.ts: {failure.message}")) }
  }
  (source_dir / "scripts" / "build.ts").write((tree / (member ?? Path(""))).read_bytes()?)?
  let patch_text = (repo / "patches" / "bun" / "controlled-ninja.patch").read_text()?
  let file_header = "--- a/scripts/build.ts\n"
  let after_header = patch_text.split(separator: file_header, maxsplit: 1)[1]
  var section = after_header.split(separator: "\n--- a/", maxsplit: 1)[0]
  while section.ends_with("\n") {
    section = section.byte_slice(0, length: section.byte_len() - 1)
  }
  let driver_patch = file_header + section + "\n"
  let applied = process_lib.run_capture(["patch", "-p1"], cwd: source_dir, stdin: bytes.from_text(driver_patch))?
  assert applied.code == 0, applied.stderr.decode_lossy()
  let driver_source = (source_dir / "scripts" / "build.ts").read_text()?
  let start_marker = "    if (ninja.status !== 0) {"
  let end_marker = "\n\n    if (args.timings)"
  let after_start = driver_source.split(separator: start_marker, maxsplit: 1)[1]
  let branch_body = after_start.split(separator: end_marker, maxsplit: 1)[0]
  let branch = "if (ninja.status !== 0) {" + branch_body
  let bun = toolchain_lib.prepare_bootstrap_bun(repo, setup.triple, inputs)?
  for mode in ["executor", "group"] {
    let kill_line = if mode == "executor" { r"""kill -INT "$PPID" """ } else { "kill -INT 0" }
    for item in [{name: "oracle", executable: setup.oracle}, {name: "gluon", executable: setup.gluon}] {
      let directory = support.scratch(ctx, f"{mode}-{item.name}")?
      (directory / "build.ninja").write(
        "rule interrupted\n  command = exec sh interrupt.sh\nbuild result: interrupted\ndefault result\n")?
      (directory / "interrupt.sh").write(interrupt_script(kill_line))?
      (directory / "driver.ts").write(
        "import { spawnSync } from 'node:child_process';\n"
        + "const ninja = spawnSync(process.argv[2], [], { stdio: 'inherit' });\n"
        + "const quiet = false;\n"
        + f"function finish() {{ {branch} }}\n"
        + "finish();\n")?
      let argv: List[Any] = [bun, "driver.ts", item.executable]
      defer { kill_command(directory)? }
      let interrupted = run_isolated(argv, directory)?
      assert interrupted.code == 130, interrupted.stdout + interrupted.stderr
      assert_command_stopped(directory, f"{mode}: {item.name}")?
      assert !((directory / "result").exists() ?? false)
      let resumed = run_isolated(argv, directory)?
      assert resumed.code == 0, resumed.stdout + resumed.stderr
      assert (directory / "result").read_text()? == "complete"
    }
  }
}
