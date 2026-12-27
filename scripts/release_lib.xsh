##! Candidate identity, release ref gating and exact release asset assembly.

use common
use fetch_lib
use hashing
use locks
use process_lib
use product_lib
use release_assets
use targets
use tool_cache

const CANDIDATE_FILES = [
  "sources.lock.json", "bootstrap.lock.json", ".github/tools.lock.json", "bootstrap/buildlib-tasks.lock",
]
const CANDIDATE_TREES = ["patches"]
const SHARED_MANIFEST_FIELDS = [
  "product", "version", "source_revision", "sources_lock_sha256",
  "candidate_identity", "build_repository_revision", "patches",
]

## One verified target archive pair.
export type ArchiveCheck = {archive: Path, manifest_path: Path, manifest: Map[Any]}

## Every candidate input file, in hashing order.
export proc candidate_inputs(root: Path) -> Result[List[Path], Error] {
  var paths: List[Path] = []
  for name in CANDIDATE_FILES {
    paths += [root / name]
  }
  for tree in CANDIDATE_TREES {
    let directory = root / tree
    if common.is_dir(directory) {
      let entries = fs.walk(directory, gitignore: false, hidden: true)? |> collect()
      let files = entries
        |> where .kind == "file"
        |> sort-by { |entry| entry.path.display() }
        |> map .path
        |> collect()
      for path in files {
        paths += [path]
      }
    }
  }
  var missing: List[Str] = []
  for path in paths {
    if !common.is_file(path) {
      missing += [path.display()]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(f"candidate inputs are missing: {listed}"))
  }
  Ok(paths)
}

## The immutable identity of the locked input candidate.
export proc candidate_identity(root: Path) -> Result[Str, Error] {
  var chunks: List[Bytes] = []
  if product_lib.portable_profile()? { chunks += [bytes.from_text("portable-x86_64-dynamic-musl\n")] }
  for path in candidate_inputs(root)? {
    let relative = path.relative_to(root).display()
    let digest = hashing.sha256_file(path)?
    chunks += [bytes.from_text(f"{relative}\u{0}{digest}\n")]
  }
  Ok(hash.sha256(bytes.concat(chunks)?).hex())
}

## The candidate identity and the build repository revision it was built from.
export proc build_identity(root: Path) -> Result[Map[Any], Error] {
  let revision = match process_lib.output_text(["git", "rev-parse", "HEAD"], cwd: root) {
    Ok(text) => text
    Err(_) => { return Err(error.failure("cannot determine build repository revision")) }
  }
  if revision.byte_len() != 40 {
    return Err(error.failure("cannot determine build repository revision"))
  }
  var result: Map[Any] = {}
  result = result.set("candidate_identity", candidate_identity(root)?)
  result = result.set("build_repository_revision", revision)
  Ok(result)
}

proc tools_lock_document(lock_path: Path) -> Result[Map[Any], Error] {
  let _ = tool_cache.validated_entries(lock_path)?
  let document = match json.decode(lock_path.read_text()?) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"{lock_path}: invalid JSON: {failure.message}")) }
  }
  document.require(Map[Any])
}

## The provenance fields a package manifest records for one target.
export proc provenance(root: Path, triple: Str) -> Result[Map[Any], Error] {
  let source_lock = match locks.load_sources(root / "sources.lock.json") {
    Ok(lock) => lock
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  let lock_path = root / ".github" / "tools.lock.json"
  let tool_document = tools_lock_document(lock_path)?
  let tool_entries = tool_document.get("tools")?.require(Map[Any])?
  var owned_tools: Map[Any] = {}
  for name in tool_entries.keys() |> sort |> collect() {
    let entry = tool_entries.get(name)?.require(Map[Any])?
    let assets = entry.get("assets")?.require(Map[Any])?
    if triple not in assets {
      return Err(error.failure(f"{name}: no asset for target {triple}"))
    }
    let pin = assets.get(triple)?.require(Map[Any])?
    var asset: Map[Any] = {}
    asset = asset.set("name", pin.get("name")?.require(Str)?)
    asset = asset.set("sha256", pin.get("sha256")?.require(Str)?)
    asset = asset.set("size", pin.get("size")?.require(Int)?)
    var record: Map[Any] = {}
    record = record.set("repository", entry.get("repository")?.require(Str)?)
    record = record.set("tag", entry.get("tag")?.require(Str)?)
    record = record.set("product", entry.get("product")?.require(Str)?)
    record = record.set("version", entry.get("version")?.require(Str)?)
    record = record.set("asset", asset)
    owned_tools = owned_tools.set(name, record)
  }
  var inputs: List[Map[Any]] = []
  for item in fetch_lib.applicable_inputs(source_lock.inputs, triple) {
    var record: Map[Any] = {}
    record = record.set("name", item.name)
    record = record.set("version", item.version)
    record = record.set("sha256", item.sha256)
    record = record.set("size", item.size)
    record = record.set("target", item.target)
    record = record.set("role", item.role)
    record = record.set("url", if item.urls.len() > 0 { item.urls[0] } else { "" })
    inputs += [record]
  }
  let patch_root = root / "patches"
  var patches: Map[Any] = {}
  for path in candidate_inputs(root)? {
    if path.starts_with(patch_root) {
      patches = patches.set(path.relative_to(root).display(), hashing.sha256_file(path)?)
    }
  }
  let facts = product_lib.upstream_facts(root)?
  let identity = build_identity(root)?
  var toolchain: Map[Any] = {}
  toolchain = toolchain.set("owned_tools", owned_tools)
  toolchain = toolchain.set("inputs", inputs)
  var result: Map[Any] = {}
  result = result.set("upstream_revision", facts.revision)
  result = result.set("webkit_revision", facts.webkit_revision)
  result = result.set("candidate_identity", identity.get("candidate_identity")?)
  result = result.set("build_repository_revision", identity.get("build_repository_revision")?)
  result = result.set("patches", patches)
  result = result.set("toolchain", toolchain)
  Ok(result)
}

## Reject a manifest whose provenance differs from the checkout.
export proc check_provenance(root: Path, triple: Str, manifest: Map[Any]) -> Result[Unit, Error] {
  var expected = provenance(root, triple)?
  let facts = product_lib.upstream_facts(root)?
  expected = expected.set("product", product_lib.PRODUCT)
  expected = expected.set("version", facts.version)
  expected = expected.set("source_revision", facts.revision)
  expected = expected.set("sources_lock_sha256", hashing.sha256_file(root / "sources.lock.json")?)
  for field in expected.keys() {
    let wanted = expected.get(field)?
    let actual = manifest.get(field) ?? null
    if (json.encode(actual) ?? "") != (json.encode(wanted) ?? "") {
      return Err(error.failure(f"{triple} manifest does not match checkout {field}"))
    }
  }
  Ok()
}

## Reject a release that is not a manual dispatch of the default branch.
export proc check_release_ref(event: Str, ref: Str, default_branch: Str) -> Result[Unit, Error] {
  if default_branch == "" {
    return Err(error.failure("the repository default branch is unknown"))
  }
  if event != "workflow_dispatch" or ref != f"refs/heads/{default_branch}" {
    return Err(error.failure(
      f"release rejected: expected workflow_dispatch on refs/heads/{default_branch}, got {event} on {ref}"))
  }
  Ok()
}

## Read one manifest object.
export proc read_manifest(path: Path) -> Result[Map[Any], Error] {
  let document = match common.read_json(path) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  match document {
    fields is Map[Any] => Ok(fields)
    else => Err(error.failure(f"invalid manifest {path}: expected an object"))
  }
}

## Find and verify the single archive and manifest for one target.
export proc check_archive(directory: Path, triple: Str) -> Result[ArchiveCheck, Error] {
  let suffix = f"-{triple}.manifest.json"
  var manifests: List[Path] = []
  if common.is_dir(directory) {
    for entry in fs.children(directory)? |> collect() {
      if entry.name.starts_with(f"{product_lib.PRODUCT}-") and entry.name.ends_with(suffix) {
        manifests += [entry.path]
      }
    }
  }
  manifests = manifests |> sort-by { |path| path.name() } |> collect()
  if manifests.len() != 1 {
    return Err(error.failure(f"expected one {triple} manifest in {directory}, found {manifests.len()}"))
  }
  let manifest_path = manifests[0]
  let manifest = read_manifest(manifest_path)?
  if (manifest.get("target") ?? null) != triple {
    return Err(error.failure(f"{manifest_path.name()} is not for target {triple}"))
  }
  let archive_name = match manifest.get("archive") ?? null {
    text is Str => text
    else => ""
  }
  if archive_name == "" or "/" in archive_name {
    return Err(error.failure(f"{manifest_path.name()} names no archive"))
  }
  let archive = directory / archive_name
  if !common.is_file(archive) or (archive.is_symlink() ?? false) {
    return Err(error.failure(f"missing archive {archive}"))
  }
  if (manifest.get("sha256") ?? null) != hashing.sha256_file(archive)? {
    return Err(error.failure(f"{archive.name()} does not match its manifest SHA-256"))
  }
  let size = fs.stat(archive)?.size
  if (manifest.get("size") ?? null) != size {
    return Err(error.failure(f"{archive.name()} does not match its manifest size"))
  }
  Ok(ArchiveCheck(archive:, manifest_path:, manifest:))
}

## Require every target manifest to name the same candidate.
export proc check_shared_identity(manifests: Map[Any]) -> Result[Unit, Error] {
  for field in SHARED_MANIFEST_FIELDS {
    var seen: Set[Str] = set.empty()
    for {key: _triple, value: manifest_value} in manifests {
      let manifest = manifest_value.require(Map[Any])?
      let rendered = json.encode(manifest.get(field) ?? null)?
      seen = seen.add(rendered)
    }
    if seen.to_list().len() != 1 {
      let shown = json.encode(manifests)?
      return Err(error.failure(f"targets disagree on {field}: {shown}"))
    }
  }
  Ok()
}

## Collect verified per-target archives into dist/release, then recheck the release.
export proc assemble(root: Path, triples: List[Str]) -> Result[Path, Error] {
  if triples.len() == 0 {
    return Err(error.failure("no targets to assemble"))
  }
  let portable = product_lib.portable_profile()?
  if portable and triples != ["x86_64-unknown-linux-musl"] {
    return Err(error.failure("portable assembly requires only x86_64-unknown-linux-musl"))
  }
  let directory = if portable {
    let revision = build_identity(root)?.get("build_repository_revision")?.require(Str)?
    f"portable-{revision}"
  } else { product_lib.RELEASE_DIRNAME }
  let destination = root / "dist" / directory
  if (destination.is_symlink() ?? false) or ((destination.exists() ?? false) and !(destination.is_dir() ?? false)) {
    return Err(error.failure(f"refusing to replace {destination}"))
  }
  if destination.exists() ?? false {
    destination.remove()?
  }
  destination.mkdir(parents: true)?
  for triple in triples {
    let checked = check_archive(root / "dist" / product_lib.build_key(triple)?, triple)?
    let _ = fs.copy_file(checked.archive, destination / checked.archive.name(), overwrite: true)?
    let _ = fs.copy_file(checked.manifest_path, destination / checked.manifest_path.name(), overwrite: true)?
  }
  let _ = release_assets.write_sha256sums(destination)?
  let _ = check_release(root, destination, triples)?
  Ok(destination)
}

## Verify checksums, shared identity and provenance for one release directory.
export proc check_release(root: Path, directory: Path, triples: List[Str]) -> Result[Map[Any], Error] {
  match release_assets.verify_sha256sums(directory) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  var manifests: Map[Any] = {}
  for triple in triples {
    let checked = check_archive(directory, triple)?
    manifests = manifests.set(triple, checked.manifest)
  }
  check_shared_identity(manifests)?
  for triple in triples {
    let manifest = manifests.get(triple)?.require(Map[Any])?
    check_provenance(root, triple, manifest)?
  }
  Ok(manifests)
}
