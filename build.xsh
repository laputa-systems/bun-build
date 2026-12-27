##! Build-system controller for the pinned Bun release.

use scripts.bunbuild_lib
use scripts.cachecheck_lib
use scripts.common
use scripts.fetch_lib
use scripts.package_lib
use scripts.process_lib
use scripts.product_lib
use scripts.qualify_lib
use scripts.release_lib
use scripts.toolchain_lib
use scripts.update_tip_lib
use scripts.verify_lib
use scripts.webkit_lib
use targets

let repo_root = common.root()?
let interrupted_marker = common.work(repo_root) / "build-interrupted"
defer process_lib.reraise(interrupted_marker)

on SIGINT [fs, process, error] {
  common.work(repo_root).mkdir(parents: true)?
  process_lib.record_signal(interrupted_marker, "INT")?
  exit 130
}

on SIGHUP [fs, process, error] {
  common.work(repo_root).mkdir(parents: true)?
  process_lib.record_signal(interrupted_marker, "HUP")?
  exit 129
}

on SIGQUIT [fs, process, error] {
  common.work(repo_root).mkdir(parents: true)?
  process_lib.record_signal(interrupted_marker, "QUIT")?
  exit 131
}

on SIGTERM [fs, process, error] {
  common.work(repo_root).mkdir(parents: true)?
  process_lib.record_signal(interrupted_marker, "TERM")?
  exit 143
}

type OptionSpec = {name: Str, metavar: Str, help: Str, default: Str}
type CommandSpec = {name: Str, description: Str, example: Str, options: List[OptionSpec]}

const TARGET_OPTIONS: List[OptionSpec] = [
  OptionSpec(name: "--target", metavar: "TRIPLE", help: "target triple; defaults to the native target",
             default: "native target"),
]

const COMMAND_SPECS: List[CommandSpec] = [
  CommandSpec(name: "fetch",
    description: "verify pinned inputs and owned tools, then publish the target's ready state",
    example: "fetch --target aarch64-apple-darwin", options: TARGET_OPTIONS),
  CommandSpec(name: "doctor",
    description: "prepare the verified toolchain and run native compile/link/runtime probes",
    example: "doctor --target x86_64-unknown-linux-musl", options: TARGET_OPTIONS),
  CommandSpec(name: "configure",
    description: "configure the pinned Bun release-local graph from verified inputs",
    example: "configure --target x86_64-unknown-linux-musl", options: TARGET_OPTIONS),
  CommandSpec(name: "build",
    description: "configure and compile the pinned Bun release-local graph",
    example: "build --target x86_64-unknown-linux-musl --jobs 2",
    options: [
      OptionSpec(name: "--target", metavar: "TRIPLE", help: "target triple; defaults to the native target",
                 default: "native target"),
      OptionSpec(name: "--jobs", metavar: "N", help: "parallel executor jobs", default: "2"),
      OptionSpec(name: "--cache", metavar: "MODE", help: "compiler cache mode: off or kache", default: "off"),
    ]),
  CommandSpec(name: "package",
    description: "package a built Bun executable as a deterministic release archive and manifest",
    example: "package --target x86_64-unknown-linux-musl", options: TARGET_OPTIONS),
  CommandSpec(name: "verify",
    description: "extract and verify a packaged Bun archive",
    example: "verify --target x86_64-unknown-linux-musl",
    options: [
      OptionSpec(name: "--target", metavar: "TRIPLE", help: "target triple; defaults to the native target",
                 default: "native target"),
      OptionSpec(name: "--dist", metavar: "DIR",
                 help: "directory holding the archive, manifest and optional SHA256SUMS", default: "dist/<target>"),
    ]),
  CommandSpec(name: "candidate-id",
    description: "print the immutable identity of the locked input candidate",
    example: "candidate-id", options: []),
  CommandSpec(name: "release-preflight",
    description: "reject a release that is not a manual dispatch of the default branch",
    example: "release-preflight --event workflow_dispatch --ref refs/heads/main --default-branch main",
    options: [
      OptionSpec(name: "--event", metavar: "NAME", help: "triggering GitHub event", default: "none"),
      OptionSpec(name: "--ref", metavar: "REF", help: "triggering Git ref", default: "none"),
      OptionSpec(name: "--default-branch", metavar: "BRANCH", help: "repository default branch", default: "none"),
    ]),
  CommandSpec(name: "assemble",
    description: "collect verified per-target archives into dist/release with SHA256SUMS",
    example: "assemble --targets x86_64-unknown-linux-musl,aarch64-apple-darwin",
    options: [
      OptionSpec(name: "--targets", metavar: "TRIPLES", help: "comma-separated target triples",
                 default: "every release target"),
    ]),
  CommandSpec(name: "update-tip",
    description: "resolve the upstream Bun candidate once and rewrite changed input locks",
    example: "update-tip", options: []),
  CommandSpec(name: "controller-test",
    description: "run sealed controller tests without compiling Bun",
    example: "controller-test --case locks",
    options: [
      OptionSpec(name: "--case", metavar: "CASE", help: "test module suffix, or all", default: "all"),
    ]),
]

proc option_usage(option: OptionSpec) -> Str {
  f"[{option.name} {option.metavar}]"
}

proc command_usage(spec: CommandSpec) -> Str {
  let option_text = [option_usage(option) for option in spec.options]
  if option_text.len() == 0 {
    return f"usage: build.xsh {spec.name} [-h]"
  }
  let joined = option_text.join(separator: " ")
  f"usage: build.xsh {spec.name} [-h] {joined}"
}

proc main_usage() -> Str {
  "usage: build.xsh [-h] {fetch,doctor,configure,build,package,verify,candidate-id,release-preflight,assemble,update-tip,controller-test} ..."
}

proc command_reference() -> Str {
  var lines: List[Str] = ["command reference:"]
  for spec in COMMAND_SPECS {
    let option_text = [option_usage(option) for option in spec.options]
    let suffix = if option_text.len() == 0 { "" } else { " " + option_text.join(separator: " ") }
    lines += [f"  {spec.name}{suffix}"]
    lines += [f"      {spec.description}"]
    lines += [f"      example: build.xsh {spec.example}"]
    for option in spec.options {
      lines += [f"      {option.name} {option.metavar}: {option.help} (default: {option.default})"]
    }
  }
  lines.join(separator: "\n")
}

proc print_help() {
  var lines: List[Str] = [
    main_usage(),
    "",
    "Bun build-system controller",
    "",
    "commands:",
  ]
  for spec in COMMAND_SPECS {
    lines += [f"  {spec.name}  {spec.description}"]
  }
  lines += ["", command_reference()]
  print (lines.join(separator: "\n"))
}

proc print_command_help(spec: CommandSpec) {
  var lines: List[Str] = [command_usage(spec), "", spec.description, "", "options:"]
  lines += ["  -h, --help  show this help message and exit"]
  for option in spec.options {
    lines += [f"  {option.name} {option.metavar}: {option.help} (default: {option.default})"]
  }
  lines += ["", f"example: build.xsh {spec.example}"]
  print (lines.join(separator: "\n"))
}

proc parser_error(command: Str, message: Str) {
  if command == "" {
    eprint (main_usage())
    eprint f"build.xsh: error: {message}"
  } else {
    for spec in COMMAND_SPECS {
      if spec.name == command {
        eprint (command_usage(spec))
      }
    }
    eprint f"build.xsh {command}: error: {message}"
  }
  exit 2
}

proc find_spec(command: Str) -> CommandSpec? {
  for spec in COMMAND_SPECS {
    if spec.name == command {
      return spec
    }
  }
  null
}

proc parse_options(spec: CommandSpec, rest: List[Str]) -> Map[Str] {
  var options: Map[Str] = {}
  var index = 0
  while index < rest.len() {
    let arg = rest[index]
    var name = arg
    var value: Str? = null
    if arg.starts_with("--") and "=" in arg {
      let parts = arg.split(separator: "=", maxsplit: 1)
      name = parts[0]
      value = parts[1]
    }
    var known = false
    for option in spec.options {
      if option.name == name {
        known = true
      }
    }
    if !known {
      parser_error(spec.name, f"unrecognized arguments: {arg}")
    }
    if value == null {
      if index + 1 >= rest.len() {
        parser_error(spec.name, f"argument {name}: expected one argument")
      }
      value = rest[index + 1]
      index += 1
    }
    options = options.set(name, value ?? "")
    index += 1
  }
  options
}

proc option_value(options: Map[Str], name: Str) -> Str? {
  if name in options {
    return options.get(name)?
  }
  null
}

proc resolve_target(raw: Str?) -> Result[Str, Error] {
  if raw != null {
    let triple = raw ?? ""
    let target = match targets.target_for_triple(triple) {
      Ok(value) => value
      Err(failure) => { return Err(error.failure(failure.message)) }
    }
    return Ok(target.triple)
  }
  match targets.native_target() {
    Ok(target) => Ok(target.triple)
    Err(_) => {
      let shown = "[" + [f"'{triple}'" for triple in targets.TRIPLES].join(separator: ", ") + "]"
      Err(error.failure(
        f"no --target given and this machine has no target description (supported: {shown})"))
    }
  }
}

proc require_target(raw: Str?) -> Str {
  match resolve_target(raw) {
    Ok(triple) => { return triple }
    Err(failure) => {
      eprint f"error: {failure.message}"
      exit 2
    }
  }
  ""
}

proc cmd_fetch(triple: Str) -> Result[Unit, Error] {
  let ready = fetch_lib.fetch_target(repo_root, triple)?
  let input_records = ready.get("inputs")?.require(List[Any])?
  let tool_records = ready.get("tools")?.require(List[Any])?
  let _ = toolchain_lib.prepare_language_inputs(repo_root, triple)?
  let _ = webkit_lib.prepare_webkit(repo_root, triple)?
  print f"ready: {input_records.len()} inputs, {tool_records.len()} owned tools for {triple}; cargo/npm caches verified"
  Ok(())
}

proc cmd_doctor(triple: Str) -> Result[Unit, Error] {
  let report = toolchain_lib.doctor(repo_root, triple)?
  let inputs = report.get("input_sha256")?.require(Map[Any])?
  print f"doctor ok: {triple} ({inputs.len()} verified inputs)"
  Ok(())
}

proc cmd_configure(triple: Str) -> Result[Unit, Error] {
  let configured = bunbuild_lib.configure(repo_root, triple, "off")?
  let build_dir = configured.manifest.get("build_dir")?.require(Str)?
  print f"configured: {build_dir}"
  Ok(())
}

proc cmd_build(triple: Str, jobs_value: Str?, cache_value: Str?) -> Result[Unit, Error] {
  let jobs_text = jobs_value ?? "2"
  let jobs = match jobs_text.parse_int() {
    Ok(number) => number
    Err(_) => 0
  }
  if jobs < 1 {
    eprint f"error: --jobs must be a positive integer"
    exit 2
  }
  let cache_text = cache_value ?? "off"
  let cache = match bunbuild_lib.cache_mode(cache_text) {
    Ok(value) => value
    Err(failure) => {
      eprint f"error: {failure.message}"
      exit 2
    }
  }
  let built = bunbuild_lib.build(repo_root, triple, jobs, cache)?
  let first = if built.executables.len() > 0 { built.executables[0] } else { Path("") }
  print f"built: {first.display()}"
  Ok(())
}

proc cmd_package(triple: Str) -> Result[Unit, Error] {
  let record = package_lib.package(repo_root, triple)?
  let archive = record.get("archive")?.require(Str)?
  print f"packaged: {archive}"
  Ok(())
}

proc cmd_verify(triple: Str, dist: Str?) -> Result[Unit, Error] {
  var directory: Path? = null
  if dist != null {
    directory = path.absolute(Path(dist ?? ""))?
  }
  let record = verify_lib.verify(repo_root, triple, directory)?
  let archive = record.get("archive")?.require(Str)?
  print f"verified: {archive}"
  Ok(())
}

proc cmd_candidate_id() -> Result[Unit, Error] {
  print (release_lib.candidate_identity(repo_root)?)
  Ok(())
}

proc cmd_release_preflight(event: Str?, ref: Str?, default_branch: Str?) -> Result[Unit, Error] {
  release_lib.check_release_ref(event ?? "", ref ?? "", default_branch ?? "")?
  let shown = ref ?? ""
  print f"release ref ok: {shown}"
  Ok(())
}

proc cmd_assemble(triples_text: Str?) -> Result[Unit, Error] {
  var triples: List[Str] = []
  if triples_text != null {
    let text = triples_text ?? ""
    for raw in text.split(separator: ",") {
      let target = match targets.target_for_triple(raw) {
        Ok(value) => value
        Err(failure) => { return Err(error.failure(failure.message)) }
      }
      triples += [target.triple]
    }
  } else if product_lib.portable_profile()? {
    triples += ["x86_64-unknown-linux-musl"]
  } else {
    for triple in targets.TRIPLES {
      triples += [triple]
    }
  }
  let destination = release_lib.assemble(repo_root, triples)?
  print f"assembled: {destination} ({triples.len()} targets)"
  Ok(())
}

proc cmd_update_tip() -> Result[Unit, Error] {
  let changed = update_tip_lib.update(repo_root)?
  if changed.len() > 0 {
    let listed = changed.join(separator: ", ")
    print f"updated: {listed}"
  } else {
    print "unchanged: locks already match the resolved candidate"
  }
  Ok(())
}

proc cmd_offline_graph(raw_target: Str?) -> Result[Unit, Error] {
  let resolved = require_target(raw_target)
  let result = bunbuild_lib.offline_graph(repo_root, resolved, 2)?
  let built = result.offline_targets.join(separator: ", ")
  print f"offline-graph ok: {resolved} built {built}"
  Ok(())
}

proc cmd_cache_case(raw_target: Str?, jobs_value: Str?) -> Result[Unit, Error] {
  let resolved = require_target(raw_target)
  let jobs_text = jobs_value ?? "2"
  let jobs = match jobs_text.parse_int() {
    Ok(number) => number
    Err(_) => 0
  }
  if jobs < 1 {
    eprint "error: JOBS must be a positive integer"
    exit 2
  }
  let report = cachecheck_lib.cache_equivalence(repo_root, resolved, jobs)?
  let reference_count = report.get("reference_artifacts")?.require(Int)?
  print f"cache ok: {resolved} matched {reference_count} cache-off artifacts"
  let runs = report.get("runs")?.require(Map[Any])?
  for name in runs.keys() |> sort |> collect() {
    let entry = runs.get(name)?.require(Map[Any])?
    let events = entry.get("events")?.require(Map[Any])?
    let results = events.get("results")?
    print f"  {name}: {json.encode(results, spaced: true)?}"
  }
  Ok(())
}

proc cmd_product_case(raw_target: Str?) -> Result[Unit, Error] {
  let resolved = require_target(raw_target)
  let facts = product_lib.upstream_facts(repo_root)?
  let prepared = bunbuild_lib.prepare_build(repo_root, resolved, "off")?
  let build_dir = prepared.build_dir
  let executable = build_dir / "bun"
  if !common.is_file(executable) {
    eprint f"error: no built Bun executable at {executable}; run make build first"
    exit 1
  }
  let upstream_version = facts.version.split(separator: "-dev.", maxsplit: 1)[0]
  let record = qualify_lib.qualify(
    repo_root, resolved, executable, repo_root / ".work" / "qualify" / resolved,
    upstream_version, facts.revision)?
  let checks = record.get("checks")?.require(List[Any])?
  print f"product ok: {resolved} passed {checks.len()} functional checks and binary inspection"
  Ok(())
}

proc run_xsht_filter(filter: Str) -> Result[Unit, Error] {
  let xsht = repo_root / "bootstrap" / "xsht"
  var argv: List[Any] = ["sh", xsht, "test"]
  if filter != "" {
    argv += [filter]
  }
  let plan = process.command_argv("sh", process_lib.command_strings(argv), cwd: repo_root)
  let status = match process.run(plan) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  let code = if status.signaled() { 128 + (status.signal_number() ?? 1) } else { status.exit_code()? }
  if code != 0 {
    return Err(error.failure(f"controller test failed with exit status {code}"))
  }
  Ok(())
}

proc cmd_controller_test(case_name: Str?) -> Result[Unit, Error] {
  let selected = case_name ?? "all"
  if selected == "offline-graph" {
    return cmd_offline_graph(env.get_or("TARGET", "")?)
  }
  if selected == "cache" {
    return cmd_cache_case(env.get_or("TARGET", "")?, env.get_or("JOBS", "")?)
  }
  if selected == "product" {
    return cmd_product_case(env.get_or("TARGET", "")?)
  }
  var filter = ""
  if selected != "all" {
    let stem = selected.replace("-", with: "_")
    let path = repo_root / "tests" / f"{stem}_test.xsh"
    if !common.is_file(path) {
      eprint f"error: unknown test case {selected}"
      exit 2
    }
    filter = f"tests/{stem}_test.xsh"
  }
  if selected in ["all", "ninja"] {
    let configured = env.get_or("TARGET", "")?
    let triple = resolve_target(if configured == "" { null } else { configured })?
    let _ = toolchain_lib.prepare_ninja(repo_root, triple, toolchain_lib.input_paths(repo_root, triple)?)?
  }
  run_xsht_filter(filter)
}

proc dispatch(arguments: List[Str]) -> Result[Int, Error] {
  if arguments.len() == 0 {
    print_help()
    return Ok(0)
  }
  let first = arguments[0]
  if first == "-h" or first == "--help" {
    print_help()
    return Ok(0)
  }
  if first.starts_with("-") {
    parser_error("", f"unrecognized arguments: {first}")
  }
  let spec = if let found = find_spec(first) {
    found
  } else {
    parser_error("", f"invalid choice: '{first}'")
    CommandSpec(name: first, description: "", example: "", options: [])
  }
  let rest = arguments[1..]
  for arg in rest {
    if arg == "-h" or arg == "--help" {
      print_command_help(spec)
      return Ok(0)
    }
  }
  let options = parse_options(spec, rest)
  if first == "fetch" {
    cmd_fetch(require_target(option_value(options, "--target")))?
  } else if first == "doctor" {
    cmd_doctor(require_target(option_value(options, "--target")))?
  } else if first == "configure" {
    cmd_configure(require_target(option_value(options, "--target")))?
  } else if first == "build" {
    cmd_build(
      require_target(option_value(options, "--target")),
      option_value(options, "--jobs"),
      option_value(options, "--cache"),
    )?
  } else if first == "package" {
    cmd_package(require_target(option_value(options, "--target")))?
  } else if first == "verify" {
    cmd_verify(require_target(option_value(options, "--target")), option_value(options, "--dist"))?
  } else if first == "candidate-id" {
    cmd_candidate_id()?
  } else if first == "release-preflight" {
    cmd_release_preflight(
      option_value(options, "--event"), option_value(options, "--ref"), option_value(options, "--default-branch"))?
  } else if first == "assemble" {
    cmd_assemble(option_value(options, "--targets"))?
  } else if first == "update-tip" {
    cmd_update_tip()?
  } else if first == "controller-test" {
    cmd_controller_test(option_value(options, "--case"))?
  }
  Ok(0)
}

match dispatch(args) {
  Ok(code) => { exit code }
  Err(failure) => {
    eprint f"error: {failure.message}"
    exit 1
  }
}
