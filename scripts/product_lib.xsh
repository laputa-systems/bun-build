##! Fleet CPU floors, the Bun product identity and release asset names.

use common
use release_assets

## The C/C++ CPU floor each release target is compiled for.
export const CFLAGS: Map[List[Str]] = {
  "x86_64-unknown-linux-musl": ["-march=x86-64-v3", "-madx", "-maes", "-mpclmul"],
  "aarch64-unknown-linux-musl": ["-march=armv8-a+crypto"],
  "aarch64-apple-darwin": ["-mcpu=apple-m1"],
}

## The Rust CPU floor each release target is compiled for.
export const RUSTFLAGS: Map[List[Str]] = {
  "x86_64-unknown-linux-musl": ["-C", "target-cpu=x86-64-v3", "-C", "target-feature=+adx,+aes,+pclmulqdq"],
  "aarch64-unknown-linux-musl": ["-C", "target-feature=+aes,+sha2"],
  "aarch64-apple-darwin": ["-C", "target-cpu=apple-m1"],
}

## The product name printed in manifests and archive names.
export const PRODUCT = "bun"
## The top-level directory inside a packaged Bun archive.
export const INSTALL_DIRNAME = "bun"
## The release assembly directory under dist/.
export const RELEASE_DIRNAME = "release"

## The pinned upstream Bun identity.
export type UpstreamFacts = {revision: Str, version: Str, webkit_revision: Str}

## Whether this build uses dynamic musl and the plain x86-64 CPU floor.
export proc portable_profile() -> Result[Bool, Error] {
  let profile = env.get_or("BUN_BUILD_PROFILE", "fleet")?
  if profile == "fleet" { return Ok(false) }
  if profile == "portable" { return Ok(true) }
  Err(error.failure(f"unsupported Bun profile {profile}"))
}

## Select the portable ABI only for its supported native target.
export proc portable(triple: Str) -> Result[Bool, Error] {
  if !portable_profile()? { return Ok(false) }
  if triple == "x86_64-unknown-linux-musl" { return Ok(true) }
  Err(error.failure(f"unsupported portable Bun target {triple}"))
}

## Keep generated code, build records and products separate across CPU floors.
export proc build_key(triple: Str) -> Result[Str, Error] {
  Ok(if portable(triple)? { f"portable-{triple}" } else { triple })
}

## The C flags for one target's CPU floor.
export proc cflags(triple: Str) -> Result[List[Str], Error] {
  if portable(triple)? { return Ok(["-march=x86-64"]) }
  if triple not in CFLAGS {
    return Err(error.failure(f"no CPU floor for {triple}"))
  }
  Ok(CFLAGS.get(triple)?)
}

## The Rust flags for one target's fleet CPU floor.
export proc rustflags(triple: Str) -> Result[List[Str], Error] {
  if portable(triple)? { return Ok(["-C", "target-cpu=x86-64"]) }
  if triple not in RUSTFLAGS {
    return Err(error.failure(f"no CPU floor for {triple}"))
  }
  Ok(RUSTFLAGS.get(triple)?)
}

## Read the upstream product identity from bootstrap.lock.json.
export proc upstream_facts(root: Path) -> Result[UpstreamFacts, Error] {
  let document = match common.read_json(root / "bootstrap.lock.json") {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read upstream product identity: {failure.message}")) }
  }
  let fields = match document.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("cannot read upstream product identity: expected an object")) }
  }
  let upstream = match fields.get("upstream")?.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(error.failure("cannot read upstream product identity: upstream must be an object")) }
  }
  let raw_revision = upstream.get("revision") ?? null
  let revision = match raw_revision {
    text is Str => text
    else => {
      let shown = json.encode(raw_revision) ?? "null"
      return Err(error.failure(f"invalid upstream Bun revision: {shown}"))
    }
  }
  let raw_version = upstream.get("distribution_version") ?? null
  let version = match raw_version {
    text is Str => text
    else => {
      let shown = json.encode(raw_version) ?? "null"
      return Err(error.failure(f"invalid upstream Bun distribution version: {shown}"))
    }
  }
  let raw_webkit = upstream.get("webkit_revision") ?? null
  let webkit = match raw_webkit {
    text is Str => text
    else => {
      let shown = json.encode(raw_webkit) ?? "null"
      return Err(error.failure(f"invalid upstream WebKit revision: {shown}"))
    }
  }
  if revision.byte_len() != 40 {
    return Err(error.failure(f"invalid upstream Bun revision: {revision}"))
  }
  if version == "" {
    return Err(error.failure(f"invalid upstream Bun distribution version: {version}"))
  }
  if webkit.byte_len() != 40 {
    return Err(error.failure(f"invalid upstream WebKit revision: {webkit}"))
  }
  let portable_build = portable_profile()?
  Ok(UpstreamFacts(revision:, version: if portable_build { f"{version}-portable" } else { version }, webkit_revision: webkit))
}

## The release archive name for one target.
export proc archive_name(version: Str, triple: Str) -> Result[Str, Error] {
  release_assets.archive_name(PRODUCT, version, triple)
}

## The release manifest name for one target.
export proc manifest_name(version: Str, triple: Str) -> Result[Str, Error] {
  release_assets.manifest_name(PRODUCT, version, triple)
}
