##! Extraction and verification of a packaged Bun archive.

use common
use hashing
use product_lib
use qualify_lib
use release_assets
use release_lib
use safe_extract

## The callback that qualifies an extracted executable.
export type QualifyCallback = proc(
  root: Path, triple: Str, executable: Path, work: Path, upstream_version: Str, revision: Str,
) -> Result[Map[Any], Error]

proc safe_extract_archive(archive: Path, destination: Path) -> Result[Unit, Error] {
  if (destination.exists() ?? false) or (destination.is_symlink() ?? false) {
    if (destination.is_symlink() ?? false) or !(destination.is_dir() ?? false) {
      return Err(error.failure(f"refusing to replace non-directory verification tree: {destination}"))
    }
    destination.remove()?
  }
  match safe_extract.extract(archive, destination) {
    Ok(_) => Ok()
    Err(failure) => Err(error.failure(f"unsafe archive member: {failure.message}"))
  }
}

## Extract and verify a packaged Bun archive, then qualify its executable.
export proc verify(
  root: Path,
  triple: Str,
  dist: Path? = null,
  qualifier: QualifyCallback? = null,
) -> Result[Map[Any], Error] {
  let facts = product_lib.upstream_facts(root)?
  let key = product_lib.build_key(triple)?
  let directory = if dist != null { dist ?? root } else { root / "dist" / key }
  let checksums = directory / release_assets.CHECKSUMS_NAME
  if (checksums.exists() ?? false) or (checksums.is_symlink() ?? false) {
    match release_assets.verify_sha256sums(directory) {
      Ok(_) => {}
      Err(failure) => { return Err(error.failure(failure.message)) }
    }
  }
  let checked = match release_lib.check_archive(directory, triple) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  let archive = checked.archive
  let manifest = checked.manifest
  let expected_name = product_lib.archive_name(facts.version, triple)?
  if archive.name() != expected_name {
    return Err(error.failure(
      f"packaged archive {archive.name()} is not the pinned Bun version {facts.version}"))
  }
  if (manifest.get("source_revision") ?? null) != facts.revision {
    return Err(error.failure("package manifest does not name the pinned upstream Bun revision"))
  }
  if (manifest.get("sources_lock_sha256") ?? null) != hashing.sha256_file(root / "sources.lock.json")? {
    return Err(error.failure("package manifest does not name this checkout's sources.lock.json"))
  }
  match release_lib.check_provenance(root, triple, manifest) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  let archive_sha256 = hashing.sha256_file(archive)?
  let verification_root = root / ".work" / "verify" / key
  let extraction = verification_root / "extracted"
  safe_extract_archive(archive, extraction)?
  let executable = extraction / product_lib.INSTALL_DIRNAME / "bin" / "bun"
  if !common.is_file(executable) or !(fs.access(executable, execute: true) ?? false) {
    return Err(error.failure(
      f"archive extraction did not produce an executable bun: {executable}"))
  }
  let upstream_version = facts.version.split(separator: "-dev.", maxsplit: 1)[0]
  let qualification = if let callback = qualifier {
    match callback(root, triple, executable, verification_root / "qualification",
                   upstream_version, facts.revision) {
      Ok(value) => value
      Err(failure) => {
        return Err(error.failure(f"packaged Bun verification failed: {failure.message}"))
      }
    }
  } else {
    match qualify_lib.qualify(root, triple, executable, verification_root / "qualification",
                              upstream_version, facts.revision) {
      Ok(value) => value
      Err(failure) => {
        return Err(error.failure(f"packaged Bun verification failed: {failure.message}"))
      }
    }
  }
  var record: Map[Any] = {}
  record = record.set("archive", archive.display())
  record = record.set("sha256", archive_sha256)
  record = record.set("target", triple)
  record = record.set("qualification", qualification)
  let record_path = verification_root / "verify-record.json"
  common.write_json_atomic(record_path, record)?
  Ok(record)
}
