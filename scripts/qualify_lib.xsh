##! Functional and binary qualification of one Bun executable.

use bunbuild_lib
use common
use elf_file
use macho_file
use process_lib
use product_lib
use python_json
use toolchain_lib

const TIMEOUT_SECONDS = 120
## The error shared libraries fail with when dynamic loading is unavailable.
export const STATIC_DLOPEN_ERROR = "Dynamic loading not supported"

## One functional check of the Bun executable.
export type Check = {
  name: Str,
  argv: List[Str],
  stdout: Str?,
  cwd: Str,
  succeeds: Bool,
  stderr: Str?,
}

## The captured result of one functional check.
export type CheckResult = {code: Int, stdout: Str, stderr: Str}

## The records and failures of a functional run.
export type FunctionalRun = {records: List[Map[Any]], failures: List[Str]}

proc simple_check(name: Str, argv: List[Str], stdout: Str?) -> Check {
  Check(name:, argv:, stdout:, cwd: ".", succeeds: true, stderr: null)
}

proc run_check(name: Str, argv: List[Str], stdout: Str?, cwd: Str, succeeds: Bool, stderr: Str?) -> Check {
  Check(name:, argv:, stdout:, cwd:, succeeds:, stderr:)
}

## The ordered functional checks for one target.
export proc functional_checks(upstream_version: Str, revision: Str, triple: Str, portable: Bool = false) -> List[Check] {
  let bun = "{bun}"
  var native: List[Check] = []
  if triple.ends_with("linux-musl") and !portable {
    native += [run_check("napi", [bun, "napi.ts"], null, ".", false, STATIC_DLOPEN_ERROR)]
    native += [run_check("ffi", [bun, "ffi.ts"], null, ".", false, STATIC_DLOPEN_ERROR)]
  } else {
    native += [simple_check("napi", [bun, "napi.ts"], "napi ok")]
    native += [simple_check("ffi", [bun, "ffi.ts"], "ffi 42")]
  }
  var checks: List[Check] = [
    simple_check("version", [bun, "--version"], upstream_version),
    simple_check("revision", [bun, "--revision"], f"{upstream_version}+{revision[0..9]}"),
    simple_check("maintainer", [bun, "maintainer.ts"], "maintainer ok"),
    simple_check("javascript", [bun, "-e", "console.log(6 * 7)"], "42"),
    simple_check("typescript", [bun, "-e", "const x: number = 21; console.log(x * 2)"], "42"),
    simple_check("imports", [bun, "imports.ts"], "imports esm cjs json"),
    simple_check("bundle-build", [bun, "build", "bundle.ts", "--target=bun", "--outfile", "out/bundle.js"], null),
    simple_check("bundle-run", [bun, "out/bundle.js"], "bundle esm"),
    simple_check("test-runner", [bun, "test", "sample.test.ts"], null),
    simple_check("compile-build", [bun, "build", "--compile", "compile.ts", "--outfile", "out/compiled"], null),
    simple_check("compile-run", ["out/compiled"], "compiled ok"),
    run_check("install", [bun, "install"], null, "app", true, null),
    run_check("install-run", [bun, "index.js"], "install local-dep", "app", true, null),
    run_check("package-script", [bun, "run", "hello"], "script ok", "app", true, null),
    run_check("frozen-lockfile", [bun, "install", "--frozen-lockfile"], null, "frozen", false, null),
    simple_check("http", [bun, "http.ts"], "http ok"),
    simple_check("tls", [bun, "tls.ts"], "tls ok"),
    simple_check("crypto", [bun, "crypto.ts"], "crypto ok"),
    simple_check("dns", [bun, "dns.ts"], "dns 127.0.0.1"),
    simple_check("worker", [bun, "worker.ts"], "worker 42"),
    simple_check("subprocess", [bun, "subprocess.ts"], "subprocess child 0"),
    simple_check("terminal", [bun, "terminal.ts"], "terminal tty 80x24"),
    simple_check("filesystem", [bun, "fs.ts"], "fs ok"),
    simple_check("sqlite", [bun, "sqlite.ts"], "sqlite ok"),
    simple_check("intl", [bun, "intl.ts"], "intl ok"),
  ]
  for item in native {
    checks += [item]
  }
  checks
}

proc run_one(argv: List[Str], cwd: Path, env: Map[Bytes]) -> CheckResult {
  var command: List[Any] = []
  for word in argv {
    command += [word]
  }
  match process_lib.run_capture(command, cwd: cwd, env: env, timeout_ms: TIMEOUT_SECONDS * 1000) {
    Ok(result) => {
      let stdout = result.stdout.decode_lossy()
      let stderr = result.stderr.decode_lossy()
      if result.timed_out {
        return CheckResult(code: 124, stdout: stdout, stderr: f"timed out after {TIMEOUT_SECONDS}s")
      }
      CheckResult(code: result.code, stdout:, stderr:)
    }
    Err(failure) => CheckResult(code: 127, stdout: "", stderr: failure.message)
  }
}

proc tail(text: Str, limit: Int) -> Str {
  if text.byte_len() <= limit {
    return text
  }
  text.byte_slice(text.byte_len() - limit)
}

## Describe why a functional check failed, or null when it passed.
export proc check_failure(check: Check, result: CheckResult) -> Str? {
  if check.succeeds != (result.code == 0) {
    let expectation = if check.succeeds { "succeed" } else { "fail" }
    let shown = tail(result.stderr, 2000)
    return f"{check.name}: expected to {expectation}, exit {result.code}, stderr {shown}"
  }
  if check.stdout != null {
    let expected = check.stdout ?? ""
    let lines = result.stdout.lines()
    if expected not in lines {
      let shown = tail(result.stdout, 2000)
      return f"{check.name}: stdout {shown} lacks '{expected}'"
    }
  }
  if check.stderr != null {
    let expected = check.stderr ?? ""
    if !(expected in result.stderr) {
      let shown = tail(result.stderr, 2000)
      return f"{check.name}: stderr {shown} lacks '{expected}'"
    }
  }
  null
}

## Copy the qualification fixtures into a clean workspace.
export proc prepare_workspace(root: Path, work: Path) -> Result[Path, Error] {
  if work.is_symlink() ?? false {
    return Err(error.failure(f"refusing to replace symbolic link {work}"))
  }
  if work.exists() ?? false {
    work.remove()?
  }
  let fixtures = work / "fixtures"
  let _ = fs.copy_tree(root / "tests" / "qualification", fixtures, parents: true, overwrite: true)?
  for directory in [work / "home", work / "tmp", work / "install-cache", fixtures / "frozen"] {
    directory.mkdir(parents: true)?
  }
  Ok(fixtures)
}

## The compiler flags for the native fixture addon and library.
export proc native_flags(triple: Str, sysroot: Path?) -> Result[List[Str], Error] {
  var flags = [f"--target={triple}"] + product_lib.cflags(triple)? + ["-O2", "-shared", "-fPIC"]
  if sysroot != null {
    let installed = sysroot ?? Path(".")
    flags += [f"--sysroot={installed}"]
  }
  if triple.ends_with("apple-darwin") {
    let sdk = toolchain_lib.darwin_sdk()?
    flags += ["-isysroot", sdk, "-undefined", "dynamic_lookup"]
  }
  Ok(flags)
}

## Build the N-API addon and FFI library fixtures with the owned compiler.
export proc build_native_fixtures(root: Path, triple: Str, fixtures: Path) -> Result[Map[Str], Error] {
  let inputs = toolchain_lib.input_paths(root, triple)?
  let llvm_bin = toolchain_lib.owned_tool_bin(root, "llvm", triple)?
  let headers = bunbuild_lib.prepare_nodejs_headers(
    root, triple, inputs, root / ".work" / "build-cache" / product_lib.build_key(triple)?)?
  var sysroot: Path? = null
  if triple.ends_with("linux-musl") {
    sysroot = toolchain_lib.prepare_musl_sysroot(root, triple, inputs, llvm_bin)?
  }
  let suffix = if triple.ends_with("apple-darwin") { "dylib" } else { "so" }
  let addon = fixtures / "out" / "addon.node"
  let library = fixtures / "out" / f"libffi-fixture.{suffix}"
  addon.parent().mkdir(parents: true)?
  let flags = native_flags(triple, sysroot)?
  let include = headers / "include" / "node"
  let commands: List[List[Any]] = [
    [llvm_bin / "clang", @flags, f"-I{include}", fixtures / "native" / "addon.c", "-o", addon],
    [llvm_bin / "clang", @flags, fixtures / "native" / "ffi.c", "-o", library],
  ]
  for argv in commands {
    let result = process_lib.run_capture(argv)?
    if result.code != 0 {
      let shown = process_lib.command_strings(argv).join(separator: " ")
      return Err(error.failure(f"native fixture build failed: {shown}\n{result.stderr.decode_lossy()}"))
    }
  }
  var result: Map[Str] = {}
  result = result.set("QUALIFY_ADDON", addon.display())
  result = result.set("QUALIFY_FFI_LIBRARY", library.display())
  Ok(result)
}

proc write_frozen_fixture(fixtures: Path) -> Result[Unit, Error] {
  let app = fixtures / "app"
  let frozen = fixtures / "frozen"
  for name in ["package.json", "index.js", "bun.lock"] {
    let _ = fs.copy_file(app / name, frozen / name, overwrite: true)?
  }
  let manifest = match json.decode((frozen / "package.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { return Err(error.failure(f"invalid fixture package.json: {failure.message}")) }
  }
  let dependencies = manifest.get("dependencies")?.require(Map[Any])?
  let updated = dependencies.set("added-after-lock", "file:../pkg")
  let changed = manifest.set("dependencies", updated)
  (frozen / "package.json").write(python_json.render(changed)? + "\n")?
  Ok()
}

## Run the functional checks against one executable.
export proc run_functional(
  executable: Path,
  checks: List[Check],
  fixtures: Path,
  env: Map[Bytes],
) -> Result[FunctionalRun, Error] {
  var records: List[Map[Any]] = []
  var failures: List[Str] = []
  for check in checks {
    if check.name == "frozen-lockfile" {
      write_frozen_fixture(fixtures)?
    }
    var argv = [if part == "{bun}" { executable.display() } else { part } for part in check.argv]
    let cwd = fixtures / check.cwd
    if argv.len() > 0 and argv[0].starts_with("out/") {
      argv[0] = (cwd / argv[0]).display()
    }
    let result = run_one(argv, cwd, env)
    let failure = check_failure(check, result)
    var row: Map[Any] = {}
    row = row.set("name", check.name)
    row = row.set("argv", argv)
    row = row.set("exit", result.code)
    row = row.set("stdout", tail(result.stdout, 4000))
    row = row.set("stderr", tail(result.stderr, 4000))
    row = row.set("ok", failure == null)
    records += [row]
    if failure != null {
      failures += [failure ?? ""]
    }
  }
  Ok(FunctionalRun(records:, failures:))
}

const DARWIN_SYSTEM_PREFIXES = ["/usr/lib/", "/System/Library/"]

proc word_byte(value: Int) -> Bool {
  (value >= 65 and value <= 90) or (value >= 97 and value <= 122)
    or (value >= 48 and value <= 57) or value == 95
}

## True when the binary contents record a path with a real boundary.
export proc contains_build_path(contents: Bytes, target: Path) -> Bool {
  let directory = target.bytes()
  if directory.len() == 0 {
    return false
  }
  var cursor = 0
  loop {
    let found = contents.find(directory, start: cursor)
    if found == null {
      return false
    }
    let at = found ?? 0
    let after = at + directory.len()
    var boundary = after == contents.len()
    if after < contents.len() {
      let next = contents.byte_at(after) ?? 0
      boundary = next == 47 or !(word_byte(next) or next in [46, 126, 45])
    }
    if !boundary {
      cursor = at + 1
      continue
    }
    if target.display() == "/root" {
      let prefix = contents.slice(0, at)
      if prefix.ends_with(bytes.from_text("/$bunfs")) or prefix.ends_with(bytes.from_text("B:/~BUN")) {
        cursor = after
        continue
      }
    }
    return true
  }
  false
}

proc fact_text(facts: Map[Any], key: Str) -> Str? {
  match facts.get(key) ?? null {
    text is Str => text
    else => null
  }
}

proc fact_flag(facts: Map[Any], key: Str) -> Bool {
  match facts.get(key) ?? null {
    value is Bool => value
    else => false
  }
}

proc fact_strings(facts: Map[Any], key: Str) -> List[Str] {
  let value = facts.get(key) ?? null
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

## Read the binary inspection report and leaked build paths.
export proc binary_facts(root: Path, triple: Str, executable: Path) -> Result[Map[Any], Error] {
  var facts: Map[Any] = {}
  if triple.ends_with("apple-darwin") {
    let report = match macho_file.inspect(executable) {
      Ok(value) => value
      Err(failure) => {
        return Err(error.failure(f"cannot inspect {executable}: {failure.message}"))
      }
    }
    facts = facts.set("arch", report.arch)
    facts = facts.set("kind", report.kind)
    facts = facts.set("is_64", report.is_64)
    facts = facts.set("pie", report.pie)
    facts = facts.set("platform", report.platform)
    facts = facts.set("minos", report.minos)
    facts = facts.set("sdk", report.sdk)
    facts = facts.set("install_name", report.install_name)
    facts = facts.set("dependencies", report.dependencies)
    facts = facts.set("rpaths", report.rpaths)
  } else {
    let report = match elf_file.inspect(executable) {
      Ok(value) => value
      Err(failure) => {
        return Err(error.failure(f"cannot inspect {executable}: {failure.message}"))
      }
    }
    facts = facts.set("arch", report.arch)
    facts = facts.set("kind", report.kind)
    facts = facts.set("pie", report.pie)
    facts = facts.set("interpreter", report.interpreter)
    facts = facts.set("dependencies", report.dependencies)
    facts = facts.set("rpaths", report.rpaths)
    facts = facts.set("relro", report.relro)
    facts = facts.set("bind_now", report.bind_now)
    facts = facts.set("stack_nx", report.stack_nx)
  }
  let contents = executable.read_bytes()?
  let resolved_root = root.resolve()?
  var candidates: List[Path] = [resolved_root]
  let home_text = env.get_or("HOME", "/")?
  let resolved_home = Path(home_text).resolve()?
  if resolved_home != resolved_root {
    candidates += [resolved_home]
  }
  var leaked: List[Str] = []
  for path in candidates {
    if contains_build_path(contents, path) and !(path.display() in leaked) {
      leaked += [path.display()]
    }
  }
  leaked = leaked |> sort |> collect()
  facts = facts.set("leaked_paths", leaked)
  Ok(facts)
}

## List every binary contract violation of one target executable.
export proc binary_failures(triple: Str, facts: Map[Any], portable: Bool = false) -> List[Str] {
  var failures: List[Str] = []
  let pieces = triple.split(separator: "-")
  let arch = pieces[0]
  let expected_arch = if triple.ends_with("apple-darwin") { "arm64" } else { arch }
  let actual_arch = fact_text(facts, "arch") ?? "none"
  if actual_arch != expected_arch {
    failures += [f"architecture is {actual_arch}, expected {expected_arch}"]
  }
  let rpaths = fact_strings(facts, "rpaths")
  if rpaths.len() > 0 {
    let listed = rpaths.join(separator: ", ")
    failures += [f"executable carries search paths: {listed}"]
  }
  let dependencies = fact_strings(facts, "dependencies")
  if triple.ends_with("linux-musl") {
    let interpreter = fact_text(facts, "interpreter")
    if portable {
      if interpreter != "/lib/ld-musl-x86_64.so.1" {
        failures += ["portable Bun requires the x86-64 musl loader"]
      }
      if dependencies != ["libc.musl-x86_64.so.1"] and dependencies != ["libc.so"] {
        failures += ["portable Bun must depend only on musl"]
      }
    } else if interpreter != null {
      let shown = interpreter ?? ""
      failures += [f"executable requests ELF interpreter {shown}; expected a fully static executable"]
    }
    if !portable and dependencies.len() > 0 {
      let listed = dependencies.join(separator: ", ")
      failures += [
        f"executable needs shared libraries {listed}; expected a fully static executable",
      ]
    }
    if !fact_flag(facts, "stack_nx") {
      failures += ["stack is executable"]
    }
  } else {
    if !fact_flag(facts, "pie") {
      failures += ["executable is not position independent"]
    }
    let platform = fact_text(facts, "platform") ?? "none"
    let minos = fact_text(facts, "minos") ?? "none"
    if platform != "macos" or minos != toolchain_lib.MACOS_DEPLOYMENT_TARGET {
      failures += [
        f"Mach-O targets {platform} {minos}, expected macos {toolchain_lib.MACOS_DEPLOYMENT_TARGET}",
      ]
    }
    var unexpected: List[Str] = []
    for name in dependencies {
      var allowed = false
      for prefix in DARWIN_SYSTEM_PREFIXES {
        if name.starts_with(prefix) {
          allowed = true
        }
      }
      if !allowed {
        unexpected += [name]
      }
    }
    if unexpected.len() > 0 {
      let listed = unexpected.join(separator: ", ")
      failures += [f"unexpected runtime dependencies: {listed}"]
    }
  }
  let leaked = fact_strings(facts, "leaked_paths")
  if leaked.len() > 0 {
    let listed = leaked.join(separator: ", ")
    failures += [f"build paths leak into the executable: {listed}"]
  }
  failures
}

## Run the functional and binary qualification suite for one executable.
export proc qualify(
  root: Path,
  triple: Str,
  executable: Path,
  work: Path,
  upstream_version: Str,
  revision: Str,
) -> Result[Map[Any], Error] {
  let fixtures = prepare_workspace(root, work)?
  var environment = process_lib.current_environment()?
  let fallback_path = process_lib.environment_get(environment, "PATH") ?? "/usr/bin:/bin"
  environment = process_lib.environment_set(environment, "PATH", fallback_path)
  environment = process_lib.environment_set(environment, "HOME", (work / "home").display())
  environment = process_lib.environment_set(environment, "TMPDIR", (work / "tmp").display())
  environment = process_lib.environment_set(environment, "QUALIFY_TMPDIR", (work / "tmp").display())
  environment = process_lib.environment_set(environment, "BUN_INSTALL_CACHE_DIR", (work / "install-cache").display())
  environment = process_lib.environment_set(environment, "NO_COLOR", "1")
  let native_env = build_native_fixtures(root, triple, fixtures)?
  for key in native_env.keys() |> sort |> collect() {
    environment = process_lib.environment_set(environment, key, native_env.get(key)?)
  }
  let portable = product_lib.portable(triple)?
  let functional = run_functional(executable, functional_checks(upstream_version, revision, triple, portable:), fixtures, environment)?
  let facts = binary_facts(root, triple, executable)?
  var failures = functional.failures
  for failure in binary_failures(triple, facts, portable:) {
    failures += [failure]
  }
  var document: Map[Any] = {}
  document = document.set("schema_version", 1)
  document = document.set("target", triple)
  document = document.set("executable", executable.display())
  document = document.set("checks", functional.records)
  document = document.set("binary", facts)
  document = document.set("failures", failures)
  common.write_json_atomic(work / "qualification.json", document)?
  if failures.len() > 0 {
    return Err(error.failure("qualification failed:\n" + failures.join(separator: "\n")))
  }
  Ok(document)
}
