##! Shared helpers for the native controller test suite.

use common
use process_lib
use release_lib

## One captured child command result.
export type RunResult = {code: Int, stdout: Str, stderr: Str}
## One stored ZIP archive member.
export type ZipEntry = {name: Str, data: Bytes}
## One string map entry.
export type StrPair = {key: Str, value: Str}

## The repository root of the test run.
export proc repo_root() -> Result[Path, Error] {
  fs.cwd()?.resolve()
}

## A fresh scratch directory owned by a test.
export proc scratch(ctx: TestContext, name: Str) -> Result[Path, Error] {
  test.temp_dir(ctx, name: name)
}

## Repeat text a fixed number of times.
export pure repeated(text: Str, count: Int) -> Str {
  var output = ""
  for _ in range(count) {
    output += text
  }
  output
}

## Exit status normalized like a shell reports it.
export proc status_code(status: Status) -> Result[Int, Error] {
  return Ok(128 + (status.signal_number() ?? 0)) when status.signaled()
  Ok(status.exit_code() ?? 1)
}

## Run `sh bootstrap/buildlib-tasks build.xsh ...` and capture its result.
export proc run_build(
  ctx: TestContext,
  command_args: List[Str],
  cwd: Path,
  extra_env: List[StrPair] = [],
  use_extra_env: Bool = false,
) -> Result[RunResult, Error] {
  let root = repo_root()?
  let bootstrap = root / "bootstrap" / "buildlib-tasks"
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var argv = ["sh", bootstrap.display(), "build.xsh"]
  for arg in command_args {
    argv += [arg]
  }
  var environment = process_lib.current_environment()?
  if use_extra_env {
    for pair in extra_env {
      environment = process_lib.environment_set(environment, pair.key, pair.value)
    }
  }
  let plan = process.command_argv("sh", argv, cwd: cwd, env: environment, env_clear: true,
                                  stdout: out_path, stderr: err_path)
  let status = process.run(plan)?
  let code = status_code(status)?
  Ok(RunResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}

## Run a catalog script through the pinned bootstrap and capture its result.
export proc run_catalog(
  ctx: TestContext,
  script: Str,
  script_args: List[Str],
  cwd: Path,
  extra_env: List[StrPair] = [],
) -> Result[RunResult, Error] {
  let root = repo_root()?
  let bootstrap = root / "bootstrap" / "buildlib-tasks"
  let out = fs.tempfile()?
  let err = fs.tempfile()?
  let out_path = out.root.host_path()? / out.path
  let err_path = err.root.host_path()? / err.path
  var argv = ["sh", bootstrap.display(), script]
  for arg in script_args {
    argv += [arg]
  }
  var environment = process_lib.current_environment()?
  for pair in extra_env {
    environment = process_lib.environment_set(environment, pair.key, pair.value)
  }
  let plan = process.command_argv("sh", argv, cwd: cwd, env: environment, env_clear: true,
                                  stdout: out_path, stderr: err_path)
  let status = process.run(plan)?
  let code = status_code(status)?
  Ok(RunResult(code:, stdout: out_path.read_text()?, stderr: err_path.read_text()?))
}

## Build a clean test environment from pairs plus PATH.
export pure test_environment(pairs: List[StrPair]) -> Map[Bytes] {
  var environment: Map[Bytes] = {}
  environment = environment.set("PATH", bytes.from_text("/usr/bin:/bin"))
  for pair in pairs {
    environment = environment.set(pair.key, bytes.from_text(pair.value))
  }
  environment
}

## Decode a JSON object.
export proc json_object(text: Str) -> Result[Map[Any], Error] {
  Ok(json.decode(text)?.require(Map[Any])?)
}

## Copy the candidate input files of this checkout into a fixture root.
export proc fixture_root(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = scratch(ctx, name)?
  for path in release_lib.candidate_inputs(repo_root()?)? {
    let relative = path.relative_to(repo_root()?)
    let destination = root / relative
    destination.parent().mkdir(parents: true)?
    let _ = fs.copy_file(path, destination, overwrite: true)?
  }
  Ok(root)
}

proc u16(value: Int) -> Result[Bytes, Error] {
  bytes.pack_le(value, 2)
}

proc u32(value: Int) -> Result[Bytes, Error] {
  bytes.pack_le(value.bit_and(4294967295), 4)
}

## Write a stored-method ZIP archive.
export proc make_zip(path: Path, entries: List[ZipEntry]) -> Result[Unit, Error] {
  var chunks: List[Bytes] = []
  var central: List[Bytes] = []
  var offset = 0
  let count = entries.len()
  for entry in entries {
    let name = bytes.from_text(entry.name)
    let data = entry.data
    let crc = hash.crc32(data)
    let local = bytes.concat([
      u32(67324752)?, u16(20)?, u16(0)?, u16(0)?, u16(0)?, u16(0)?,
      u32(crc)?, u32(data.len())?, u32(data.len())?, u16(name.len())?, u16(0)?,
      name, data,
    ])?
    chunks += [local]
    let directory = bytes.concat([
      u32(33639248)?, u16(20)?, u16(20)?, u16(0)?, u16(0)?, u16(0)?, u16(0)?,
      u32(crc)?, u32(data.len())?, u32(data.len())?, u16(name.len())?, u16(0)?,
      u16(0)?, u16(0)?, u16(0)?, u32(0)?, u32(offset)?, name,
    ])?
    central += [directory]
    offset += local.len()
  }
  let directory_bytes = bytes.concat(central)?
  let end = bytes.concat([
    u32(101010256)?, u16(0)?, u16(0)?, u16(count)?, u16(count)?,
    u32(directory_bytes.len())?, u32(offset)?, u16(0)?,
  ])?
  chunks += [directory_bytes]
  chunks += [end]
  path.write(bytes.concat(chunks)?)?
  Ok()
}

## A minimal 64-bit Mach-O header carrying one CPU type.
export pure macho_bytes(cputype: Int) -> Result[Bytes, Error] {
  var values: List[Int] = []
  for _ in range(36) {
    values += [0]
  }
  values[0] = 207
  values[1] = 250
  values[2] = 237
  values[3] = 254
  values[4] = cputype.bit_and(255)
  values[5] = (cputype / 256).bit_and(255)
  values[6] = (cputype / 65536).bit_and(255)
  values[7] = (cputype / 16777216).bit_and(255)
  bytes.from_ints(values)
}

## A minimal 64-bit little-endian ELF header for one machine code.
export pure elf_bytes(machine: Int) -> Result[Bytes, Error] {
  var values: List[Int] = []
  for _ in range(64) {
    values += [0]
  }
  values[0] = 127
  values[1] = 69
  values[2] = 76
  values[3] = 70
  values[4] = 2
  values[5] = 1
  values[6] = 1
  values[18] = machine.bit_and(255)
  values[19] = (machine / 256).bit_and(255)
  bytes.from_ints(values)
}

## A bootstrap Mach-O archive for the Darwin triple.
export proc macho_zip() -> Result[Bytes, Error] {
  let root = fs.tempdir()?
  defer { let _ = root.close() }
  let directory = root.host_path()?
  let path = directory / "fixture.zip"
  make_zip(path, [ZipEntry(name: "bun/bun", data: macho_bytes(16777228)?)])?
  path.read_bytes()
}
