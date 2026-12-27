##! Candidate deduplication, release gating and exact asset assembly.

use common
use hashing
use product_lib
use release_assets
use release_lib
use support

let candidate = product_lib.upstream_facts(support.repo_root()?)?
let REVISION = candidate.revision
let VERSION = candidate.version
const TRIPLES = ["aarch64-apple-darwin", "x86_64-unknown-linux-musl"]

proc workflow_text(workflow: Str) -> Result[Str, Error] {
  let root = support.repo_root()?
  (root / ".github" / "workflows" / workflow).read_text()
}

proc job_names(text: Str) -> Result[List[Str], Error] {
  let marker = text.find("\njobs:\n")
  if marker == null {
    return Ok([])
  }
  let rest = text.byte_slice((marker ?? 0) + 7)
  var names: List[Str] = []
  for line in rest.lines() {
    if line.starts_with("  ") and !line.starts_with("   ") and line.trim().ends_with(":") {
      names += [common.drop_suffix(line.trim(), ":")]
    }
  }
  Ok(names)
}

proc job(workflow: Str, name: Str) -> Result[Str, Error] {
  let text = workflow_text(workflow)?
  let needle = f"\n  {name}:\n"
  let start = text.find(needle)
  if start == null {
    return Err(error.failure(f"workflow {workflow} has no job {name}"))
  }
  let begin = start ?? 0
  var end = text.byte_len()
  for other in job_names(text)? {
    if other == name {
      continue
    }
    let found = text.find(f"\n  {other}:\n", start: begin + 1)
    if found != null {
      let at = found ?? end
      if at > begin and at < end {
        end = at
      }
    }
  }
  Ok(text.byte_slice(begin, end - begin))
}

proc candidate_root(ctx: TestContext, name: Str) -> Result[Path, Error] {
  support.fixture_root(ctx, name)
}

proc dist_root(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = support.fixture_root(ctx, name)?
  for triple in TRIPLES {
    let parent = root / "tree" / triple
    let bin = parent / "bin"
    bin.mkdir(parents: true)?
    (bin / "bun").write(f"bun for {triple}\n")?
    let dist = root / "dist" / triple
    dist.mkdir(parents: true)?
    let archive = dist / product_lib.archive_name(VERSION, triple)?
    let _ = release_assets.create_archive(parent, archive, mtime: 0, prefix: "bun")?
    var extra: Map[Any] = {}
    extra = extra.set("archive", archive.name())
    extra = extra.set("sha256", hashing.sha256_file(archive)?)
    extra = extra.set("size", fs.stat(archive)?.size)
    let provenance = release_lib.provenance(root, triple)?
    for key in provenance.keys() |> sort |> collect() {
      extra = extra.set(key, provenance.get(key)?)
    }
    let manifest = release_assets.build_manifest(
      "bun", VERSION, triple, REVISION, hashing.sha256_file(root / "sources.lock.json")?, extra)?
    let _ = release_assets.write_manifest(dist, manifest)?
  }
  Ok(root)
}

proc set_list(value: Any) -> List[Str] {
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

test unchanged_candidate_keeps_identity_and_deduplicates { |ctx|
  let root = candidate_root(ctx, "unchanged")?
  let repository = support.repo_root()?
  assert release_lib.candidate_identity(root)? == release_lib.candidate_identity(repository)?
  assert release_lib.candidate_identity(root)? == release_lib.candidate_identity(root)?
  let resolve_job = job("tip-check.yml", "resolve")?
  assert r"key: qualified-${{ steps.identity.outputs.candidate }}" in resolve_job
  assert "lookup-only: true" in resolve_job
  let qualify_job = job("tip-check.yml", "qualify")?
  assert "if: needs.resolve.outputs.qualified != 'true'" in qualify_job
}

test changed_input_requires_requalification { |ctx|
  let root = candidate_root(ctx, "changed")?
  let original = release_lib.candidate_identity(root)?
  let lock = root / "sources.lock.json"
  lock.write(bytes.concat([lock.read_bytes()?, bytes.from_text(" ")])?)
  let changed_lock = release_lib.candidate_identity(root)?
  assert changed_lock != original
  (root / "patches" / "bun" / "added.patch").write("--- a\n+++ b\n")?
  let changed_patch = release_lib.candidate_identity(root)?
  assert changed_patch != original and changed_patch != changed_lock
  let qualify_job = job("tip-check.yml", "qualify")?
  assert r"""test "$(sh bootstrap/buildlib-tasks build.xsh candidate-id)" = "$CANDIDATE""" in qualify_job
}

test missing_candidate_input_is_an_error { |ctx|
  let root = candidate_root(ctx, "missing-input")?
  (root / "bootstrap.lock.json").remove()?
  match release_lib.candidate_identity(root) {
    Ok(_) => test.fail("a missing candidate input was hashed")
    Err(failure) => assert "missing" in failure.message, failure.message
  }
}

test resolved_candidate_preserves_identity_after_artifact_transfer { |ctx|
  let resolve_job = job("tip-check.yml", "resolve")?
  let after = resolve_job.split(separator: "path: |\n", maxsplit: 1)
  assert after.len() == 2
  let block = after[1].split(separator: "          include-hidden-files: true\n", maxsplit: 1)[0]
  var paths: List[Str] = []
  for line in block.lines() {
    if line.trim() != "" {
      paths += [line.trim()]
    }
  }
  assert paths.len() == 3, paths.join(separator: ",")
  for path in paths {
    assert path in ["sources.lock.json", "bootstrap.lock.json", ".github/tools.lock.json"], path
  }
  let resolved = candidate_root(ctx, "resolved")?
  let qualified = candidate_root(ctx, "qualified")?
  for path in paths {
    let locked = resolved / path
    locked.write(bytes.concat([locked.read_bytes()?, bytes.from_text(" ")])?)
    let _ = fs.copy_file(locked, qualified / path, overwrite: true)?
  }
  assert release_lib.candidate_identity(qualified)? == release_lib.candidate_identity(resolved)?
}

test failed_candidate_is_preserved_and_never_recorded { |ctx|
  let _ = ctx
  let qualify_job = job("tip-check.yml", "qualify")?
  assert "if: failure()" in qualify_job
  assert r"name: failed-candidate-${{ needs.resolve.outputs.candidate }}-${{ matrix.target }}-${{ github.run_attempt }}" in qualify_job
  for preserved in ["sources.lock.json", "bootstrap.lock.json", "qualification.json"] {
    assert preserved in qualify_job, preserved
  }
  let record = job("tip-check.yml", "record")?
  assert "needs: [resolve, qualify]" in record
  assert !("always()" in record)
  assert !("failure()" in record)
  assert r"key: qualified-${{ needs.resolve.outputs.candidate }}" in record
}

test only_a_dispatch_of_the_default_branch_releases {
  release_lib.check_release_ref("workflow_dispatch", "refs/heads/main", "main")?
  for item in [
    {event: "push", ref: "refs/heads/main", branch: "main"},
    {event: "workflow_dispatch", ref: "refs/heads/feature", branch: "main"},
    {event: "workflow_dispatch", ref: "refs/tags/release-1", branch: "main"},
    {event: "workflow_dispatch", ref: "refs/heads/main", branch: ""},
  ] {
    match release_lib.check_release_ref(item.event, item.ref, item.branch) {
      Ok(_) => test.fail(f"accepted {item.event} on {item.ref} against {item.branch}")
      Err(_) => {}
    }
  }
}

test every_release_job_waits_for_the_preflight {
  let text = workflow_text("release.yml")?
  assert "on:\n  workflow_dispatch:\n\n" in text
  let preflight = job("release.yml", "preflight")?
  let checkout_at = preflight.find("uses: actions/checkout")
  assert checkout_at != null
  let before_checkout = preflight.byte_slice(0, checkout_at ?? 0)
  assert "if: github.ref != format('refs/heads/{0}', github.event.repository.default_branch)\n        run: exit 1" in before_checkout
  assert "build.xsh release-preflight" in preflight
  assert "build.xsh release-preflight" in job("release.yml", "release")?
  for name in job_names(text)? {
    if name != "preflight" {
      let body = job("release.yml", name)?
      assert "needs: preflight" in body or "needs: [preflight" in body, name
    }
  }
}

test assembled_bytes_are_the_built_bytes { |ctx|
  let root = dist_root(ctx, "assemble")?
  let destination = release_lib.assemble(root, TRIPLES)?
  for triple in TRIPLES {
    let built = root / "dist" / triple / product_lib.archive_name(VERSION, triple)?
    assert hashing.sha256_file(destination / built.name())? == hashing.sha256_file(built)?
  }
  let manifests = release_lib.check_release(root, destination, TRIPLES)?
  let keys = manifests.keys() |> sort |> collect()
  assert keys == (TRIPLES |> sort |> collect())
  let lines = (destination / "SHA256SUMS").read_text()?.lines()
  assert lines.len() == 2 * TRIPLES.len(), f"{lines.len()}"
}

test changed_byte_after_assembly_fails { |ctx|
  let root = dist_root(ctx, "changed-byte")?
  let destination = release_lib.assemble(root, TRIPLES)?
  let archive = destination / product_lib.archive_name(VERSION, TRIPLES[0])?
  let data = archive.read_bytes()?
  let last = data.byte_at(data.len() - 1) ?? 0
  archive.write(bytes.concat([data.slice(0, data.len() - 1), bytes.from_ints([if last == 1 { 0 } else { 1 }])?])?)?
  match release_lib.check_release(root, destination, TRIPLES) {
    Ok(_) => test.fail("a changed archive byte passed checksums")
    Err(failure) => assert "digest mismatch" in failure.message, failure.message
  }
}

test an_unlisted_asset_fails { |ctx|
  let root = dist_root(ctx, "unlisted")?
  let destination = release_lib.assemble(root, TRIPLES)?
  (destination / "extra.txt").write("extra\n")?
  match release_lib.check_release(root, destination, TRIPLES) {
    Ok(_) => test.fail("an unlisted asset passed")
    Err(failure) => assert "does not cover" in failure.message, failure.message
  }
}

test targets_built_from_different_sources_do_not_assemble { |ctx|
  let root = dist_root(ctx, "different-sources")?
  let manifest_path = root / "dist" / TRIPLES[1] / product_lib.manifest_name(VERSION, TRIPLES[1])?
  var manifest = support.json_object(manifest_path.read_text()?)?
  manifest = manifest.set("source_revision", support.repeated("0", 40))
  common.write_json_atomic(manifest_path, manifest)?
  match release_lib.assemble(root, TRIPLES) {
    Ok(_) => test.fail("targets from different sources assembled")
    Err(failure) => assert "disagree on source_revision" in failure.message, failure.message
  }
}

test assemble_rejects_changed_candidate_and_manifest_provenance { |ctx|
  for field in ["candidate_identity", "build_repository_revision", "toolchain"] {
    let root = dist_root(ctx, f"provenance-{field}")?
    let manifest_path = root / "dist" / TRIPLES[1] / product_lib.manifest_name(VERSION, TRIPLES[1])?
    var manifest = support.json_object(manifest_path.read_text()?)?
    manifest = manifest.set(field, "changed")
    common.write_json_atomic(manifest_path, manifest)?
    match release_lib.assemble(root, TRIPLES) {
      Ok(_) => test.fail(f"a changed {field} assembled")
      Err(failure) => assert field in failure.message, failure.message
    }
  }
  let root = dist_root(ctx, "changed-tools")?
  let tools = root / ".github" / "tools.lock.json"
  tools.write(bytes.concat([tools.read_bytes()?, bytes.from_text(" ")])?)
  match release_lib.assemble(root, TRIPLES) {
    Ok(_) => test.fail("a changed candidate assembled")
    Err(failure) => assert "candidate_identity" in failure.message, failure.message
  }
}

test a_missing_target_does_not_assemble { |ctx|
  let root = dist_root(ctx, "missing-target")?
  (root / "dist" / TRIPLES[1]).remove()?
  match release_lib.assemble(root, TRIPLES) {
    Ok(_) => test.fail("a missing target assembled")
    Err(failure) => assert "expected one" in failure.message, failure.message
  }
}

test the_workflow_publishes_only_checked_assembled_bytes {
  let assemble_job = job("release.yml", "assemble")?
  assert "build.xsh assemble" in assemble_job
  assert "sha256sum -c SHA256SUMS" in assemble_job
  assert r"""build.xsh verify --target "$TARGET" --dist dist/release""" in job("release.yml", "smoke")?
  let publish = job("release.yml", "release")?
  assert "needs: [preflight, assemble, smoke]" in publish
  assert "sha256sum -c SHA256SUMS" in publish
  assert "cmp dist/release/SHA256SUMS" in publish
}
