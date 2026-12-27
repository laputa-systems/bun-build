##! Deterministic packaging of a built Bun executable.

use bunbuild_lib
use common
use hashing
use product_lib
use release_assets
use release_lib

## Stage the built executable and license for archiving.
export proc stage_product(source: Path, build_dir: Path, stage: Path) -> Result[Path, Error] {
  let binary = build_dir / "bun"
  if !common.is_file(binary) or !(fs.access(binary, execute: true) ?? false) {
    return Err(error.failure(f"missing built Bun executable; build first: {binary}"))
  }
  let license_file = source / "LICENSE.md"
  if !common.is_file(license_file) {
    return Err(error.failure(f"pinned Bun source lacks LICENSE.md: {license_file}"))
  }
  let install_root = stage / "tree"
  if (stage.exists() ?? false) or (stage.is_symlink() ?? false) {
    if (stage.is_symlink() ?? false) or !(stage.is_dir() ?? false) {
      return Err(error.failure(f"refusing to replace non-directory package stage: {stage}"))
    }
    stage.remove()?
  }
  let install_bin = install_root / "bin"
  install_bin.mkdir(parents: true)?
  let _ = fs.copy_file(binary, install_bin / "bun", overwrite: true)?
  (install_bin / "bun").chmod(0o755)?
  let _ = fs.copy_file(license_file, install_root / "LICENSE.md", overwrite: true)?
  Ok(install_root)
}

## Package one target's built executable into the release archive and manifest.
export proc package(
  root: Path,
  triple: Str,
  prepared_override: bunbuild_lib.Prepared? = null,
) -> Result[Map[Any], Error] {
  let prepared = if let chosen = prepared_override { chosen } else { bunbuild_lib.prepare_build(root, triple, "off")? }
  let source = prepared.language.source
  let build_dir = prepared.build_dir
  let key = product_lib.build_key(triple)?
  let record_path = root / ".work" / "build-record" / f"{key}.json"
  let record = match common.read_json(record_path) {
    Ok(value) => value
    Err(failure) => {
      return Err(error.failure(f"cannot read successful build identity; build first: {failure.message}"))
    }
  }
  let provenance = match release_lib.provenance(root, triple) {
    Ok(value) => value
    Err(failure) => {
      return Err(error.failure(f"cannot read successful build identity; build first: {failure.message}"))
    }
  }
  let fields = match record {
    object is Map[Any] => object
    else => { return Err(error.failure("invalid successful build identity; build first")) }
  }
  for field in ["candidate_identity", "build_repository_revision"] {
    if (fields.get(field) ?? null) != (provenance.get(field) ?? null) {
      return Err(error.failure(f"built Bun does not match checkout {field}; rebuild first"))
    }
  }
  if (fields.get("target") ?? null) != triple {
    return Err(error.failure("built Bun target does not match; rebuild first"))
  }
  let stage = root / ".work" / "package" / key / "stage"
  let install_root = stage_product(source, build_dir, stage)?
  if (fields.get("sha256") ?? null) != hashing.sha256_file(install_root / "bin" / "bun")? {
    return Err(error.failure("built Bun executable does not match successful build; rebuild first"))
  }
  let facts = product_lib.upstream_facts(root)?
  let dist = root / "dist" / key
  dist.mkdir(parents: true)?
  let archive = dist / product_lib.archive_name(facts.version, triple)?
  let _ = release_assets.create_archive(install_root, archive, mtime: 0, prefix: product_lib.INSTALL_DIRNAME)?
  let archive_sha256 = hashing.sha256_file(archive)?
  let size = fs.stat(archive)?.size
  var extra: Map[Any] = {}
  extra = extra.set("archive", archive.name())
  extra = extra.set("sha256", archive_sha256)
  extra = extra.set("size", size)
  for key in provenance.keys() |> sort |> collect() {
    extra = extra.set(key, provenance.get(key)?)
  }
  let manifest = release_assets.build_manifest(
    product_lib.PRODUCT,
    facts.version,
    triple,
    facts.revision,
    hashing.sha256_file(root / "sources.lock.json")?,
    extra,
  )?
  let manifest_path = release_assets.write_manifest(dist, manifest)?
  var result: Map[Any] = {}
  result = result.set("archive", archive.display())
  result = result.set("manifest", manifest_path.display())
  result = result.set("sha256", archive_sha256)
  result = result.set("size", size)
  result = result.set("version", facts.version)
  result = result.set("target", triple)
  Ok(result)
}
