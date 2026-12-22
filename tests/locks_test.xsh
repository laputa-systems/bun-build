##! Lock contracts, fetch behavior, source facts and controller CLI.

use common
use fetch_lib
use hashing
use lock_model_lib
use locks
use process_lib
use support
use targets
use tool_cache
use update_tip_lib

const TRIPLE = "aarch64-apple-darwin"
const BOOTSTRAP_NAME = "bun-darwin-aarch64.zip"

proc fixture_download(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error] {
  let _ = timeout
  let without_fragment = url.split(separator: "#", maxsplit: 1)[0]
  let pieces = without_fragment.split(separator: "?", maxsplit: 1)
  let query = if pieces.len() > 1 { pieces[1] } else { "" }
  var data_name = ""
  var write_limit = 0
  for field in query.split(separator: "&") {
    let pair = field.split(separator: "=", maxsplit: 1)
    if pair.len() == 2 and pair[0] == "data" {
      data_name = pair[1]
    }
    if pair.len() == 2 and pair[0] == "limit" {
      write_limit = pair[1].parse_int() ?? 0
    }
  }
  let source = dest.parent().parent() / data_name
  let payload = source.read_bytes()?
  var count = payload.len()
  if write_limit > 0 and write_limit < count {
    count = write_limit
  }
  let bound = if let maximum = limit {
    if maximum < count { maximum } else { count }
  } else {
    count
  }
  dest.parent().mkdir(parents: true)?
  dest.write(payload.slice(0, bound))?
  Ok(())
}

proc write_payload(root: Path, name: Str, payload: Bytes) -> Result[Unit, Error] {
  let path = root / ".work" / "downloads" / name
  path.parent().mkdir(parents: true)?
  path.write(payload)?
  Ok(())
}

proc bootstrap_item(
  root: Path,
  payload: Bytes,
  data_name: Str,
  target: Str,
  filename: Str,
  digest_value: Str?,
  size_value: Int?,
  write_limit: Int,
) -> Result[locks.Input, Error] {
  write_payload(root, data_name, payload)?
  let digest = if digest_value != null { digest_value ?? "" } else { hash.sha256(payload).hex() }
  let size = if size_value != null { size_value ?? 0 } else { payload.len() }
  let url = f"https://fixture.invalid/fixture/{filename}?data={data_name}&limit={write_limit}"
  Ok(locks.Input(
    name: f"bun-bootstrap-{target}", version: "1.4.5", sha256: digest, urls: [url], size: size,
    role: "bootstrap", target: target, license: null, purpose: null, extra: {},
  ))
}

proc make_source_archive(ctx: TestContext, label: Str, webkit_version: Str) -> Result[Path, Error] {
  let work = support.scratch(ctx, label)?
  let directory = work / "bun-deadbeef"
  (directory / "scripts" / "build" / "deps").mkdir(parents: true)?
  (directory / "scripts" / "build" / "ci-images").mkdir(parents: true)?
  (directory / "package.json").write("{\"version\":\"1.4.6\"}")?
  (directory / "rust-toolchain.toml").write("[toolchain]\nchannel = \"nightly-2026-11-14\"\n")?
  (directory / "scripts" / "build" / "deps" / "webkit.ts").write(
    f"export const WEBKIT_VERSION = \"{webkit_version}\";\n")?
  (directory / "scripts" / "build" / "ci-images" / "spec.ts").write(
    "nodejs: {\n  version: \"26.12.1\",\n},\n")?
  let archive = work / "bun.tar.gz"
  let _ = process_lib.run_checked(["tar", "-czf", archive, "-C", work, "bun-deadbeef"])?
  Ok(archive)
}

test lock_schemas_and_candidate_identity {
  let root = support.repo_root()?
  for name in ["sources.lock.json", "bootstrap.lock.json"] {
    let document = support.json_object((root / name).read_text()?)?
    assert document.get("schema_version")? == 1, name
    assert "comment" not in document, name
  }
  let source_lock = lock_model_lib.validate_sources(root / "sources.lock.json")?
  let source = locks.find_input(source_lock, "bun")?
  let revision = source.extra.get("revision")?.require(Str)?
  assert rx"^[0-9a-f]{40}$".matches(revision), revision
  let bootstrap = support.json_object((root / "bootstrap.lock.json").read_text()?)?
  let upstream = bootstrap.get("upstream")?.require(Map[Any])?
  assert upstream.get("revision")?.require(Str)? == revision
  assert upstream.get("version")?.require(Str)? == source.version
  let bootstrap_revision = upstream.get("revision")?.require(Str)?
  assert rx"^[0-9a-f]{40}$".matches(revision)
  assert bootstrap_revision == revision
  let rust = bootstrap.get("rust")?.require(Map[Any])?
  let channel = rust.get("channel")?.require(Str)?
  assert rx"^nightly-[0-9]{4}-[0-9]{2}-[0-9]{2}$".matches(channel), channel
}

test required_input_roles_cover_every_target {
  let root = support.repo_root()?
  let lock = lock_model_lib.validate_sources(root / "sources.lock.json")?
  var by_name: Map[Any] = {}
  for item in lock.inputs {
    by_name = by_name.set(item.name, item)
  }
  for triple in targets.TRIPLES {
    for prefix in ["bun-bootstrap", "ninja-oracle", "kache", "kache-engine", "rust-rustc", "rust-cargo", "rust-std"] {
      let name = f"{prefix}-{triple}"
      assert name in by_name, name
      let item = by_name.get(name)?.require(locks.Input)?
      assert item.target == triple, name
      assert item.size != null, name
    }
  }
  assert "rust-src" in by_name
  let rust_src = by_name.get("rust-src")?.require(locks.Input)?
  assert rust_src.target == null
}

test owned_tool_lock_covers_every_tool_on_every_target {
  let root = support.repo_root()?
  let lock_path = root / ".github" / "tools.lock.json"
  let entries = tool_cache.validated_entries(lock_path)?
  assert (entries.keys() |> sort |> collect()) == ["cmake", "git", "gluon", "llvm"]
  let document = support.json_object(lock_path.read_text()?)?
  let tools = document.get("tools")?.require(Map[Any])?
  let expected_targets = targets.TRIPLES |> sort |> collect()
  for name in tools.keys() |> sort |> collect() {
    let entry = tools.get(name)?.require(Map[Any])?
    let assets = entry.get("assets")?.require(Map[Any])?
    assert (assets.keys() |> sort |> collect()) == expected_targets, name
    for triple in expected_targets {
      let pin = assets.get(triple)?.require(Map[Any])?
      assert pin.get("size")?.require(Int)? > 0, name
      let digest = pin.get("sha256")?.require(Str)?
      assert hashing.is_sha256(digest), name
    }
  }
}

test bootstrap_locks_pin_the_same_runtime_and_no_python_pins {
  let root = support.repo_root()?
  let tasks_lock = (root / "bootstrap" / "buildlib-tasks.lock").read_text()?
  let xsht_lock = (root / "bootstrap" / "xsht-runtime.lock").read_text()?
  var revisions: Set[Str] = set.empty()
  var runtime_rows = 0
  for line in tasks_lock.lines() {
    let fields = line.fields()
    if fields.len() == 5 {
      revisions = revisions.add(fields[4])
      runtime_rows += 1
    } else if fields.len() == 4 {
      assert fields[0] == "archive", line
      assert fields[1].starts_with("https://"), line
    } else if fields.len() == 3 {
      assert fields[0] == "module", line
      assert hashing.is_sha256(fields[2]), line
    } else {
      test.fail(f"unexpected lock line: {line}")
    }
  }
  assert runtime_rows == 3, f"{runtime_rows}"
  var xsht_rows = 0
  for line in xsht_lock.lines() {
    let fields = line.fields()
    assert fields.len() == 5, line
    revisions = revisions.add(fields[4])
    xsht_rows += 1
  }
  assert xsht_rows == 3, f"{xsht_rows}"
  assert revisions.to_list().len() == 1, "bootstrap locks disagree on the XSH runtime revision"
  let source_lock = locks.load_sources(root / "sources.lock.json")?
  assert locks.find_input(source_lock, "laputa-buildlib") is Err(_)
  let tools_document = support.json_object((root / ".github" / "tools.lock.json").read_text()?)?
  let tools = tools_document.get("tools")?.require(Map[Any])?
  assert "cpython" not in tools
}

test json_writer_is_deterministic { |ctx|
  let root = support.scratch(ctx, "json")?
  let path = root / "nested" / "lock.json"
  var document: Map[Any] = {}
  let items: List[Any] = [1, true]
  document = document.set("z", items)
  document = document.set("a", "café")
  assert common.write_json_if_changed(path, document)? == true
  let first = path.read_bytes()?
  assert common.write_json_if_changed(path, document)? == false
  assert path.read_bytes()? == first
  let expected = bytes.from_text(r"""{
  "a": "caf\u00e9",
  "z": [
    1,
    true
  ]
}
""")
  assert first == expected, first.decode_lossy()
}

test source_facts_read_both_webkit_pin_forms { |ctx|
  let revision = "0a29185701b5388b499ea9112f5003a3549e3423"
  for version in [revision, f"autobuild-{revision}"] {
    let archive = make_source_archive(ctx, "facts", version)?
    let facts = update_tip_lib.read_source_facts(archive)?
    assert facts.version == "1.4.6", facts.version
    assert facts.rust_channel == "nightly-2026-11-14", facts.rust_channel
    assert facts.webkit_revision == revision, facts.webkit_revision
    assert facts.nodejs_version == "26.12.1", facts.nodejs_version
  }
}

test source_facts_refuse_a_webkit_preview { |ctx|
  let archive = make_source_archive(ctx, "preview", "autobuild-preview-pr-123-0a291857")?
  match update_tip_lib.read_source_facts(archive) {
    Ok(_) => test.fail("a WebKit preview was accepted")
    Err(failure) => assert "incomplete" in failure.message, failure.message
  }
}

test update_keeps_the_hand_pinned_linux_headers { |ctx|
  let root = support.repo_root()?
  let kept = update_tip_lib.locked_linux_headers(root)?
  let names = [item.get("name")?.require(Str)? for item in kept]
  let expected = [f"linux-headers-{triple}" for triple in targets.TRIPLES if triple.ends_with("-linux-musl")]
  assert names == expected, names.join(separator: ",")
  let empty = support.scratch(ctx, "no-headers")?
  (empty / "sources.lock.json").write("{\"schema_version\": 1, \"inputs\": []}")?
  match update_tip_lib.locked_linux_headers(empty) {
    Ok(_) => test.fail("missing kernel headers were accepted")
    Err(failure) => assert "linux-headers" in failure.message, failure.message
  }
}

test parse_sums_requires_sha256_lines {
  let digest = support.repeated("a", 64)
  let parsed = update_tip_lib.parse_sums(f"{digest}  asset.zip\n")?
  assert parsed.get("asset.zip")? == digest
  match update_tip_lib.parse_sums("not a checksum\n") {
    Ok(_) => test.fail("a malformed checksum line was accepted")
    Err(failure) => assert "checksum" in failure.message, failure.message
  }
}

test fetch_writes_ready_once_and_reuses_verified_cache { |ctx|
  let root = support.scratch(ctx, "fetch-warm")?
  let payload = support.macho_zip()?
  let item = bootstrap_item(root, payload, "warm.zip", TRIPLE, BOOTSTRAP_NAME, null, null, 0)?
  let first = fetch_lib.fetch_input_set(root, TRIPLE, [item], false, fixture_download)?
  let ready = fetch_lib.ready_path(root, TRIPLE)
  let initial = ready.read_bytes()?
  let second = fetch_lib.fetch_input_set(root, TRIPLE, [item], false, fixture_download)?
  assert first.get("target")? == TRIPLE
  assert second.get("target")? == TRIPLE
  assert ready.read_bytes()? == initial
  assert common.is_file(root / ".work" / "downloads" / item.sha256 / BOOTSTRAP_NAME)
}

test fetch_rejects_a_bad_digest { |ctx|
  let root = support.scratch(ctx, "fetch-digest")?
  let payload = bytes.from_text("actual")
  let item = bootstrap_item(root, payload, "digest.zip", TRIPLE, BOOTSTRAP_NAME, support.repeated("0", 64), null, 0)?
  match fetch_lib.fetch_input_set(root, TRIPLE, [item], false, fixture_download) {
    Ok(_) => test.fail("a wrong digest was accepted")
    Err(failure) => assert "sha256" in failure.message, failure.message
  }
  assert !(fetch_lib.ready_path(root, TRIPLE).exists() ?? false)
}

test fetch_rejects_a_bad_size { |ctx|
  let root = support.scratch(ctx, "fetch-size")?
  let payload = bytes.from_text("actual")
  let item = bootstrap_item(root, payload, "size.zip", TRIPLE, BOOTSTRAP_NAME, null, 1, 0)?
  match fetch_lib.fetch_input_set(root, TRIPLE, [item], false, fixture_download) {
    Ok(_) => test.fail("a wrong size was accepted")
    Err(failure) => assert "pinned 1 bytes" in failure.message, failure.message
  }
  assert !(fetch_lib.ready_path(root, TRIPLE).exists() ?? false)
}

test fetch_rejects_a_wrong_architecture_before_ready { |ctx|
  let root = support.scratch(ctx, "fetch-arch")?
  let payload = support.macho_zip()?
  let target = "x86_64-unknown-linux-musl"
  let item = bootstrap_item(root, payload, "arch.zip", target, "bun-linux-x64-musl.zip", null, null, 0)?
  match fetch_lib.fetch_input_set(root, target, [item], false, fixture_download) {
    Ok(_) => test.fail("a Mach-O executable was accepted for Linux")
    Err(failure) => assert "executable architecture" in failure.message, failure.message
  }
  assert !(fetch_lib.ready_path(root, target).exists() ?? false)
}

test incomplete_fetch_fails_without_ready { |ctx|
  let root = support.scratch(ctx, "fetch-short")?
  let payload = bytes.from_text("complete payload")
  let item = bootstrap_item(root, payload, "short.zip", TRIPLE, BOOTSTRAP_NAME, null, null, 4)?
  match fetch_lib.fetch_input_set(root, TRIPLE, [item], false, fixture_download) {
    Ok(_) => test.fail("truncated bytes were accepted")
    Err(failure) => assert "served 4 bytes" in failure.message, failure.message
  }
  assert !(fetch_lib.ready_path(root, TRIPLE).exists() ?? false)
}

test failed_refetch_preserves_the_last_verified_ready_state { |ctx|
  let root = support.scratch(ctx, "fetch-preserve")?
  let good = bootstrap_item(root, support.macho_zip()?, "good.zip", TRIPLE, BOOTSTRAP_NAME, null, null, 0)?
  let _ = fetch_lib.fetch_input_set(root, TRIPLE, [good], false, fixture_download)?
  let before = fetch_lib.ready_path(root, TRIPLE).read_bytes()?
  let bad = bootstrap_item(root, bytes.from_text("bad"), "bad.zip", TRIPLE, BOOTSTRAP_NAME,
                           support.repeated("0", 64), null, 0)?
  assert fetch_lib.fetch_input_set(root, TRIPLE, [bad], false, fixture_download) is Err(_)
  assert fetch_lib.ready_path(root, TRIPLE).read_bytes()? == before
}

test bare_invocation_prints_schema_driven_help { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, [], root)?
  assert result.code == 0, result.stderr
  assert "command reference:" in result.stdout, result.stdout
  let examples = [
    "fetch --target aarch64-apple-darwin",
    "doctor --target x86_64-unknown-linux-musl",
    "configure --target x86_64-unknown-linux-musl",
    "build --target x86_64-unknown-linux-musl --jobs 2",
    "package --target x86_64-unknown-linux-musl",
    "verify --target x86_64-unknown-linux-musl",
    "candidate-id",
    "release-preflight --event workflow_dispatch --ref refs/heads/main --default-branch main",
    "assemble --targets x86_64-unknown-linux-musl,aarch64-apple-darwin",
    "update-tip",
    "controller-test --case locks",
  ]
  for example in examples {
    assert f"example: build.xsh {example}" in result.stdout, example
  }
}

test usage_error_exits_two_without_a_traceback { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, ["fetch", "--bad-option"], root)?
  assert result.code == 2, result.stderr
  assert result.stdout == "", result.stdout
  assert "error:" in result.stderr, result.stderr
  assert !("traceback" in result.stderr.lower()), result.stderr
}

test target_rejection_exits_two { |ctx|
  let root = support.repo_root()?
  let result = support.run_build(ctx, ["fetch", "--target", "not-a-target"], root)?
  assert result.code == 2, result.stderr
  assert "target not supported" in result.stderr, result.stderr
}

test interrupt_notice_dies_by_sigint { |ctx|
  let root = support.repo_root()?
  let directory = support.scratch(ctx, "interrupt")?
  let marker = directory / "interrupted"
  let out = directory / "out"
  let err = directory / "err"
  let script = root / "scripts" / "fixtures" / "cancel_controller.xsh"
  let bootstrap = root / "bootstrap" / "buildlib-tasks"
  let plan = process.command_argv("sh", ["sh", bootstrap.display(), script.display(), marker.display()],
                                  cwd: root, stdout: out, stderr: err)
  let controller = spawn plan?
  defer { let _ = controller.cancel(signal: "KILL", kill_after: 1s) }
  var tries = 0
  var started = false
  while tries < 500 and !started {
    if (out.exists() ?? false) and "\n" in (out.read_text() ?? "") {
      started = true
    } else {
      time.sleep(10ms)?
      tries += 1
    }
  }
  assert started, "the interrupt fixture did not start"
  let line = out.read_text()?.lines()[0]
  let child_pid = line.parse_int() ?? 0
  assert child_pid > 0, line
  process.kill(controller.pid, signal: "INT")?
  let status = wait controller ?
  assert status.signaled(), "the controller did not terminate by signal"
  assert status.signal_number()? == 2
  assert status.shell_code()? == 130
  let diagnostic = err.read_text()?
  assert "interrupted: verified state is retained; re-running resumes" in diagnostic, diagnostic
  match process.stats(child_pid) {
    Ok(_) => test.fail("the cancelled controller left an unreaped child process")
    Err(_) => {}
  }
}
