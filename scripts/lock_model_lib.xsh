##! The Bun input lock contract and deterministic JSON writes.

use common
use hashing
use locks
use targets

## The schema version of every Bun lock document.
export const SCHEMA_VERSION = 1

## The upstream Bun bootstrap asset for each target.
export const BOOTSTRAP_ASSETS: Map[Str] = {
  "aarch64-apple-darwin": "bun-darwin-aarch64.zip",
  "aarch64-unknown-linux-musl": "bun-linux-aarch64-musl.zip",
  "x86_64-unknown-linux-musl": "bun-linux-x64-musl.zip",
}
## The upstream Ninja oracle asset for each target.
export const NINJA_ASSETS: Map[Str] = {
  "aarch64-apple-darwin": "ninja-mac.zip",
  "aarch64-unknown-linux-musl": "ninja-linux-aarch64.zip",
  "x86_64-unknown-linux-musl": "ninja-linux.zip",
}

const TARGETED_ROLES = ["bootstrap", "oracle", "tool", "toolchain"]

## The file name an input's URL must carry for its target.
export proc expected_asset_name(name: Str, triple: Str) -> Result[Str?, Error] {
  if name == f"bun-bootstrap-{triple}" {
    return Ok(BOOTSTRAP_ASSETS.get(triple)?)
  }
  if name == f"ninja-oracle-{triple}" {
    return Ok(NINJA_ASSETS.get(triple)?)
  }
  if name == f"linux-headers-{triple}" {
    return Ok("linux-headers-7.2.1-r0.apk")
  }
  if name == f"kache-{triple}" or name == f"kache-engine-{triple}" {
    let product = if name.starts_with("kache-engine-") { "kache-engine" } else { "kache" }
    let suffix = if triple.ends_with("linux-musl") { "-static" } else { "" }
    return Ok(f"{product}-{triple}{suffix}.tar.xz")
  }
  for package in ["cargo", "rustc", "rust-std"] {
    let short = common.drop_prefix(package, "rust-")
    if name == f"rust-{short}-{triple}" {
      return Ok(f"{package}-nightly-{triple}.tar.xz")
    }
  }
  Ok(null)
}

## Reject an input whose name, role and asset do not fit the target contract.
export proc validate_input_contract(item: locks.Input) -> Result[Unit, Error] {
  let target = item.target
  if target != null {
    let value = target ?? ""
    if value not in targets.TRIPLES {
      let shown = json.encode(value) ?? "null"
      return Err(error.failure(f"{item.name}: unsupported target {shown}"))
    }
  }
  let role = item.role ?? ""
  if role in TARGETED_ROLES and target == null and item.name not in ["rust-src", "musl"] {
    return Err(error.failure(f"{item.name}: {role} input needs a target"))
  }
  if target == null {
    return Ok()
  }
  let triple = target ?? ""
  let url = if item.urls.len() > 0 { item.urls[0] } else { "" }
  let actual = common.input_filename(url)?
  let expected = expected_asset_name(item.name, triple)?
  if expected == null {
    return Err(error.failure(f"{item.name}: no architecture contract for target-specific input"))
  }
  let wanted = expected ?? ""
  if actual != wanted {
    return Err(error.failure(
      f"{item.name}: architecture mismatch for {triple}: asset {actual}, expected {wanted}"))
  }
  if item.name == f"linux-headers-{triple}" {
    let machine = if triple.starts_with("aarch64-") { "aarch64" } else { "x86_64" }
    let located = common.url_path(url)
    if !(f"/{machine}/" in located) {
      return Err(error.failure(f"{item.name}: URL is not the Alpine {machine} package"))
    }
  }
  Ok(())
}

## Load sources.lock.json and validate every input's target contract.
export proc validate_sources(path: Path) -> Result[locks.SourcesLock, Error] {
  let lock = locks.load_sources(path)?
  for item in lock.inputs {
    validate_input_contract(item)?
  }
  Ok(lock)
}

## Write a JSON document atomically with sorted keys and a trailing newline.
export proc write_json_atomic(path: Path, data: Map[Any]) -> Result[Unit, Error] {
  common.write_json_atomic(path, data)
}

## Write a JSON document only when its bytes change.
export proc write_json_if_changed(path: Path, data: Map[Any]) -> Result[Bool, Error] {
  common.write_json_if_changed(path, data)
}

## The SHA-256 of a lock file.
export proc lock_digest(path: Path) -> Result[Str, Error] {
  hashing.sha256_file(path)
}
