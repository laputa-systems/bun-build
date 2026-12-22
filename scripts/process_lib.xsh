##! Owned child processes, captured output and interrupt markers.

## The notice printed when Ctrl-C interrupts the controller.
export const INTERRUPTED = "interrupted: verified state is retained; re-running resumes"

## A captured command result.
export type RunResult = {code: Int, stdout: Bytes, stderr: Bytes, timed_out: Bool}

proc status_code(status: Status) -> Result[Int, Error] {
  return Ok(0 - status.signal_number()?) when status.signaled()
  Ok(status.exit_code()?)
}

## Render command words the way a diagnostic prints them.
export pure command_strings(command: List[Any]) -> List[Str] {
  [match item {
    path is Path => path.display()
    text is Str => text
    else => json.encode(item) ?? "?"
  } for item in command]
}

## Read every environment variable into a raw-byte map.
export proc current_environment() [env, error] -> Result[Map[Bytes], Error] {
  var kept: Map[Bytes] = {}
  for entry in env.entries()? {
    kept = kept.set(entry.name.utf8()?, entry.value)
  }
  Ok(kept)
}

## Add or replace a UTF-8 variable in a raw-byte environment map.
export pure environment_set(environment: Map[Bytes], name: Str, value: Str) -> Map[Bytes] {
  environment.set(name, bytes.from_text(value))
}

## Read a UTF-8 variable from a raw-byte environment map.
export pure environment_get(environment: Map[Bytes], name: Str) -> Str? {
  if name not in environment {
    return null
  }
  match environment.get(name)?.utf8() {
    Ok(text) => text
    Err(_) => null
  }
}

## Drop one variable from a raw-byte environment map.
export pure environment_remove(environment: Map[Bytes], name: Str) -> Map[Bytes] {
  environment.remove(name)
}

proc plan_for(
  command: List[Any],
  cwd: Path,
  environment: Map[Bytes],
  stdin: Bytes?,
  stdout: Path,
  stderr: Path,
  new_session: Bool,
) -> Result[Command, Error] {
  let words = command_strings(command)
  if words.len() == 0 {
    return Err(error.failure("cannot execute an empty command"))
  }
  let target = words[0]
  let rest = words[1..]
  if stdin != null {
    let payload = stdin ?? bytes.from_text("")
    return Ok(process.command_argv(target, [target, @rest], cwd:, env: environment, env_clear: true,
                                  stdin: payload, stdout:, stderr:, new_session:))
  }
  Ok(process.command_argv(target, [target, @rest], cwd:, env: environment, env_clear: true,
                         stdout:, stderr:, new_session:))
}

## Run one owned command to completion, capturing stdout and stderr separately.
export proc run_capture(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
  stdin: Bytes? = null,
  timeout_ms: Int? = null,
  new_session: Bool = true,
) -> Result[RunResult, Error] {
  let working = cwd ?? Path(".")
  let environment = env ?? current_environment()?
  let out_file = fs.tempfile()?
  let err_file = fs.tempfile()?
  let out_path = out_file.root.host_path()? / out_file.path
  let err_path = err_file.root.host_path()? / err_file.path
  let plan = plan_for(command, working, environment, stdin, out_path, err_path, new_session)?
  let child = match spawn plan {
    Ok(handle) => handle
    Err(failure) => {
      let name = command_strings(command)[0]
      return Err(error.failure(f"cannot execute {name}: {failure.message}"))
    }
  }
  let started = time.now()
  var timed_out = false
  var signal_code: Int? = null
  loop {
    match process.wait_timeout([child], 100ms) {
      Ok(completed) => {
        if let done = completed {
          signal_code = status_code(done.status)?
          break
        }
      }
      Err(failure) => {
        return Err(error.failure(f"cannot wait for command: {failure.message}"))
      }
    }
    if let limit = timeout_ms {
      if time.now() - started >= limit {
        let _ = child.cancel(signal: "KILL", kill_after: 0ms)
        let _ = wait [child]
        timed_out = true
        break
      }
    }
  }
  let stdout = out_path.read_bytes()?
  let stderr = err_path.read_bytes()?
  let code = signal_code ?? 124
  Ok(RunResult(code: if timed_out { 124 } else { code }, stdout:, stderr:, timed_out:))
}

## Run a command and fail with its combined output unless `check` accepts its exit status.
export proc run_checked(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
  stdin: Bytes? = null,
  timeout_ms: Int? = null,
) -> Result[RunResult, Error] {
  let result = run_capture(command, cwd:, env:, stdin:, timeout_ms:)?
  if result.code != 0 {
    let shown = command_strings(command).join(separator: " ")
    let output = result.stdout.utf8()? + result.stderr.utf8()?
    return Err(error.failure(f"command failed ({result.code}): {shown}\n{output}"))
  }
  Ok(result)
}

## Run a command and return its trimmed stdout text.
export proc output_text(
  command: List[Any],
  cwd: Path? = null,
  env: Map[Bytes]? = null,
) -> Result[Str, Error] {
  let result = run_checked(command, cwd:, env:)?
  Ok(result.stdout.utf8()?.trim())
}

## Record a handled signal for the deferred re-raise; a repeat kills this process at once.
export proc record_signal(marker: Path, signal: Str) [fs, process, error] -> Result[Unit, Error] {
  if marker.exists()? {
    process.set_signal_action(signal, "default")?
    unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
  }
  marker.write(signal)?
  Ok(())
}

## Re-raise the captured signal after cleanup so the shell reports 128 + N.
export proc reraise(marker: Path) [fs, process, error] -> Result[Unit, Error] {
  if !(marker.exists() ?? false) {
    return Ok()
  }
  let signal = marker.read_text()?
  marker.remove()?
  if signal == "INT" {
    eprint $INTERRUPTED
  }
  process.set_signal_action(signal, "default")?
  unix.exec(process.command_argv("kill", ["kill", "-s", signal, f"{process.current_pid()?}"]))
  Ok(())
}
