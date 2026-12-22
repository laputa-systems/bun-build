##! Resolve the upstream Bun candidate once and rewrite changed input locks.

use common
use hashing
use locks
use process_lib
use targets
use tool_lock

# The upstream Bun repository and the pinned producer releases.
const BUN_REPOSITORY = "oven-sh/bun"
const LLVM_TAG = "release-79a87118ebaa6b68726504cd2e65522c18da149d"
const GLUON_TAG = "release-eb585f078e592bcfb36e6d8190b9ba8365ff88a2"
const CMAKE_TAG = "release-973009dec3f690c9d41122d27c6e8f93ef7f7e70"
const GIT_TAG = "release-de7a318531a35ad7bca91afcb54b7963780eb931"
const KACHE_REPOSITORY = "joshuarli/kache"
const KACHE_TAG = "release-1757c99e3ca8a3b1c0adda7d9cf1d9df11f9fb67"
const NINJA_TAG = "v1.13.2"
const USER_AGENT = "laputa-bun-build/0.1"

const BOOTSTRAP_ASSETS: Map[Str] = {
  "aarch64-apple-darwin": "bun-darwin-aarch64.zip",
  "aarch64-unknown-linux-musl": "bun-linux-aarch64-musl.zip",
  "x86_64-unknown-linux-musl": "bun-linux-x64-musl.zip",
}
const NINJA_ASSETS: Map[Str] = {
  "aarch64-apple-darwin": "ninja-mac.zip",
  "aarch64-unknown-linux-musl": "ninja-linux-aarch64.zip",
  "x86_64-unknown-linux-musl": "ninja-linux.zip",
}
const KACHE_PRODUCTS = ["kache", "kache-engine"]
const RUST_PACKAGES = ["rustc", "cargo", "rust-std"]
const DEPENDENCY_SOURCES = [
  {name: "dep-boringssl", repository: "oven-sh/boringssl", commit: "fe703e9faa3bfd22b04eb192066856557b7e015c"},
  {name: "dep-highway", repository: "google/highway", commit: "2607d3b5b0113992fe84d3848859eae13b3b52c1"},
  {name: "dep-lolhtml", repository: "oven-sh/lol-html", commit: "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e"},
  {name: "dep-lsqpack", repository: "litespeedtech/ls-qpack", commit: "91567706c41c0d97ab8dc576873ecd472d7869fa"},
  {name: "dep-lsquic", repository: "litespeedtech/lsquic", commit: "f52c00172e04f9b889ab9e28d21e5d1805133cfb"},
  {name: "dep-mimalloc", repository: "oven-sh/mimalloc", commit: "5945551d9ea1e3c83dbf5b198b00a3ec51aee395"},
  {name: "dep-rust-argon2", repository: "sru-systems/rust-argon2", commit: "ed81866f163f0c7026aa6fd8388adf37242eb32a"},
  {name: "dep-tinycc", repository: "oven-sh/tinycc", commit: "05f0fafaa3be31e31d7b4b5c17dc60f62c991171"},
]

type Header = {name: Str, value: Str}
type HeadRef = {branch: Str, revision: Str}
type ArchiveMeta = {sha256: Str, size: Int}
type CachedSource = {path: Path, sha256: Str, size: Int}
## The facts read from one Bun source archive.
export type SourceFacts = {version: Str, rust_channel: Str, webkit_revision: Str, nodejs_version: Str}
type IcuFacts = {version: Str, sha256: Str}
type Resolution = {entries: List[Map[Any]], info: Map[Any]}
type Documents = {sources: Map[Any], bootstrap: Map[Any], tools: Map[Any]}

proc url_quote(text: Str) -> Str {
  let data = bytes.from_text(text)
  let digits = "0123456789ABCDEF".split("")
  var encoded = ""
  for offset in range(data.len()) {
    let byte = data.byte_at(offset) ?? 0
    if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57)
       or byte in [45, 46, 47, 95, 126] {
      encoded += data.slice(offset, 1).utf8() ?? ""
    } else {
      encoded += "%" + digits[byte / 16] + digits[byte % 16]
    }
  }
  encoded
}

proc request_headers(url: Str) -> Result[List[Header], Error] {
  var headers = [Header(name: "User-Agent", value: USER_AGENT)]
  if url.starts_with("https://api.github.com/") {
    let token = env.get_or("GITHUB_TOKEN", "")?
    if token != "" {
      headers += [Header(name: "Authorization", value: f"Bearer {token}")]
    }
  }
  Ok(headers)
}

proc fetch_bytes(url: Str, head: Bool = false) -> Result[Bytes, Error] {
  let headers = request_headers(url)?
  let method = if head { "HEAD" } else { "GET" }
  let response = match net.request({
    method: method, url: url, redirects: 10, fail_status: true, max_body_bytes: 67108864,
    connect_timeout: 120s, headers_timeout: 120s, body_idle_timeout: 120s, headers: headers,
  }) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(failure.message)) }
  }
  Ok(response.body)
}

proc fetch_json(url: Str) -> Result[Map[Any], Error] {
  let body = match fetch_bytes(url) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot fetch JSON {url}: {failure.message}")) }
  }
  let text = match body.utf8() {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot fetch JSON {url}: {failure.message}")) }
  }
  let value = match json.decode(text) {
    Ok(decoded) => decoded
    Err(failure) => { return Err(error.failure(f"cannot fetch JSON {url}: {failure.message}")) }
  }
  match value {
    fields is Map[Any] => Ok(fields)
    else => Err(error.failure(f"{url}: expected a JSON object"))
  }
}

proc content_length(url: Str) -> Result[Int, Error] {
  let headers = [Header(name: "User-Agent", value: USER_AGENT)]
  let response = match net.request({
    method: "HEAD", url: url, redirects: 10, fail_status: true, max_body_bytes: 67108864,
    connect_timeout: 60s, headers_timeout: 60s, body_idle_timeout: 60s, headers: headers,
  }) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot size {url}: {failure.message}")) }
  }
  var found: Str? = null
  for header in response.headers {
    if header.name.lower() == "content-length" {
      found = header.value
    }
  }
  let value = found ?? ""
  if value == "" or !rx"^[0-9]+$".matches(value) {
    return Err(error.failure(f"{url}: missing numeric content-length"))
  }
  let parsed = match value.parse_int() {
    Ok(number) => number
    Err(_) => { return Err(error.failure(f"{url}: missing numeric content-length")) }
  }
  Ok(parsed)
}

proc resolve_head() -> Result[HeadRef, Error] {
  let command: List[Any] = ["git", "ls-remote", "--symref", f"https://github.com/{BUN_REPOSITORY}.git", "HEAD"]
  let result = match process_lib.run_capture(command, timeout_ms: 120000) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"git ls-remote failed: {failure.message}")) }
  }
  let stderr = result.stderr.decode_lossy()
  if result.code != 0 {
    return Err(error.failure(f"git ls-remote failed: {stderr.trim()}"))
  }
  let stdout = result.stdout.decode_lossy()
  let branch_re = regex.compile("(?m)^ref: refs/heads/(\\S+)\\s+HEAD$")?
  let revision_re = regex.compile("(?m)^([0-9a-f]{40})\\s+HEAD$")?
  let branch = branch_re.captures(stdout)
  let revision = revision_re.captures(stdout)
  if branch.len() < 2 or revision.len() < 2 {
    return Err(error.failure("git ls-remote did not resolve a default branch HEAD"))
  }
  Ok(HeadRef(branch: branch[1], revision: revision[1]))
}

proc input_entry(
  name: Str,
  version: Str,
  url: Str,
  sha256: Str,
  size: Int,
  role: Str,
  target: Str?,
) -> Map[Any] {
  var entry: Map[Any] = {}
  entry = entry.set("name", name)
  entry = entry.set("version", version)
  entry = entry.set("url", url)
  entry = entry.set("sha256", sha256)
  entry = entry.set("size", size)
  entry = entry.set("role", role)
  if target != null {
    entry = entry.set("target", target ?? "")
  }
  entry
}

proc url_filename(url: Str) -> Result[Str, Error] {
  let path = common.url_path(url)
  let pieces = path.split(separator: "/")
  Ok(pieces[pieces.len() - 1])
}

proc download_to_cache(url: Str, root: Path, label: Str, timeout: Duration) -> Result[CachedSource, Error] {
  let scratch = root / ".work" / "update"
  scratch.mkdir(parents: true)?
  let temporary_dir = fs.tempdir_in(scratch)?
  defer { let _ = temporary_dir.close() }
  let temporary = temporary_dir.host_path()? / "download"
  let headers = [Header(name: "User-Agent", value: USER_AGENT)]
  match net.download({
    url: url, dest: temporary, redirects: 10, fail_status: true, max_body_bytes: 1073741824,
    timeout: timeout, headers: headers,
  }) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(f"cannot download {label}: {failure.message}")) }
  }
  let digest = hashing.digest_file(temporary)?
  let filename = url_filename(url)?
  let final = root / ".work" / "downloads" / digest.sha256 / filename
  final.parent().mkdir(parents: true)?
  if final.exists() ?? false {
    final.remove()?
  }
  temporary.rename(to: final, overwrite: true)?
  Ok(CachedSource(path: final, sha256: digest.sha256, size: digest.size))
}

proc verified_archive_metadata(root: Path, name: Str, url: Str) -> Result[ArchiveMeta, Error] {
  let lock_path = root / "sources.lock.json"
  if lock_path.exists() ?? false {
    match locks.load_sources(lock_path) {
      Ok(lock) => {
        match locks.find_input(lock, name) {
          Ok(existing) => {
            let existing_url = if existing.urls.len() > 0 { existing.urls[0] } else { "" }
            if existing_url == url {
              let filename = url_filename(url)?
              let destination = root / ".work" / "downloads" / existing.sha256 / filename
              match locks.fetch_input(existing, destination) {
                Ok(_) => {}
                Err(failure) => { return Err(error.failure(failure.message)) }
              }
              if existing.size == null {
                return Err(error.failure(f"locked input {name} lacks a byte size"))
              }
              return Ok(ArchiveMeta(sha256: existing.sha256, size: existing.size ?? 0))
            }
          }
          Err(_) => {}
        }
      }
      Err(_) => {}
    }
  }
  let measured = download_to_cache(url, root, name, 300s)?
  Ok(ArchiveMeta(sha256: measured.sha256, size: measured.size))
}

proc cached_source(root: Path, revision: Str, url: Str) -> Result[CachedSource, Error] {
  let lock_path = root / "sources.lock.json"
  if lock_path.exists() ?? false {
    match locks.load_sources(lock_path) {
      Ok(lock) => {
        match locks.find_input(lock, "bun") {
          Ok(existing) => {
            let locked_revision = match existing.extra.get("revision") ?? null {
              text is Str => text
              else => ""
            }
            if locked_revision == revision {
              let filename = url_filename(url)?
              let destination = root / ".work" / "downloads" / existing.sha256 / filename
              match locks.fetch_input(existing, destination) {
                Ok(_) => {}
                Err(failure) => { return Err(error.failure(failure.message)) }
              }
              if existing.size == null {
                return Err(error.failure("locked Bun source lacks a byte size"))
              }
              return Ok(CachedSource(path: destination, sha256: existing.sha256, size: existing.size ?? 0))
            }
          }
          Err(_) => {}
        }
      }
      Err(_) => {}
    }
  }
  download_to_cache(url, root, "Bun source archive", 180s)
}

## Read the pinned version, Rust channel, WebKit revision and Node.js version.
export proc read_source_facts(source_archive: Path) -> Result[SourceFacts, Error] {
  let wanted_keys = [
    "package.json", "rust-toolchain.toml",
    "scripts/build/deps/webkit.ts", "scripts/build/ci-images/spec.ts",
  ]
  let entries = match archive.list(source_archive, .Tar, compression: .Gzip) {
    Ok(listing) => listing |> collect()
    Err(failure) => { return Err(error.failure(f"cannot read Bun source archive: {failure.message}")) }
  }
  var selected_paths: Map[Str] = {}
  var selected_members: List[Path] = []
  for entry in entries {
    if entry.kind != .File {
      continue
    }
    let pieces = entry.path.display().split(separator: "/")
    if pieces.len() < 2 {
      continue
    }
    let relative = pieces[1..].join(separator: "/")
    if relative not in wanted_keys or relative in selected_paths {
      continue
    }
    selected_paths = selected_paths.set(relative, entry.path.display())
    selected_members += [entry.path]
  }
  var missing: List[Str] = []
  for key in wanted_keys {
    if key not in selected_paths {
      missing += [key]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(f"Bun source archive lacks [{listed}]"))
  }
  let temporary = fs.tempdir_in(source_archive.parent())?
  defer { let _ = temporary.close() }
  let tree = temporary.host_path()? / "tree"
  match archive.extract(source_archive, tree, .Tar, compression: .Gzip, members: selected_members,
                        collision: .Replace, links: .Refuse, special: .Refuse, modes: .Plain) {
    Ok(_) => {}
    Err(failure) => { return Err(error.failure(f"cannot read Bun source archive: {failure.message}")) }
  }
  var contents: Map[Str] = {}
  for key in wanted_keys {
    let member = Path(selected_paths.get(key)?)
    let data = (tree / member).read_bytes()?
    match data.utf8() {
      Ok(text) => { contents = contents.set(key, text) }
      Err(failure) => { return Err(error.failure(f"cannot parse Bun source facts: {failure.message}")) }
    }
  }
  let package_text = contents.get("package.json")?
  let package = match json.decode(package_text) {
    Ok(decoded) => match decoded.require(Map[Any]) {
      Ok(fields) => fields
      Err(_) => { return Err(error.failure("cannot parse Bun source facts: package.json must be an object")) }
    }
    Err(failure) => { return Err(error.failure(f"cannot parse Bun source facts: {failure.message}")) }
  }
  let version = match package.get("version") ?? null {
    text is Str => text
    else => { return Err(error.failure("cannot parse Bun source facts: package.json lacks a version")) }
  }
  let rust_text = contents.get("rust-toolchain.toml")?
  let webkit_text = contents.get("scripts/build/deps/webkit.ts")?
  let spec_text = contents.get("scripts/build/ci-images/spec.ts")?
  let channel_re = regex.compile("(?m)^\\s*channel\\s*=\\s*\"([^\"]+)\"")?
  let webkit_re = regex.compile("WEBKIT_VERSION\\s*=\\s*\"(?:autobuild-)?([0-9a-f]{40})\"")?
  let nodejs_re = regex.compile("nodejs:\\s*\\{\\s*version:\\s*\"([^\"]+)\"")?
  let channel_matches = channel_re.captures(rust_text)
  let webkit_matches = webkit_re.captures(webkit_text)
  let nodejs_matches = nodejs_re.captures(spec_text)
  if version == "" or channel_matches.len() < 2 or webkit_matches.len() < 2 or nodejs_matches.len() < 2 {
    return Err(error.failure("Bun source facts are incomplete"))
  }
  Ok(SourceFacts(
    version: version,
    rust_channel: channel_matches[1],
    webkit_revision: webkit_matches[1],
    nodejs_version: nodejs_matches[1],
  ))
}

proc read_icu_facts(webkit_revision: Str) -> Result[IcuFacts, Error] {
  let url = f"https://raw.githubusercontent.com/oven-sh/WebKit/{webkit_revision}/icu/source.json"
  let document = fetch_json(url)?
  let raw_version = document.get("version") ?? null
  let version = match raw_version {
    text is Str => text
    else => {
      let shown = json.encode(raw_version) ?? "null"
      return Err(error.failure(f"WebKit ICU source facts have invalid version: {shown}"))
    }
  }
  if !rx"^[0-9]+\.[0-9]+$".matches(version) {
    return Err(error.failure(f"WebKit ICU source facts have invalid version: {version}"))
  }
  let raw_sha = document.get("sha256") ?? null
  let sha256 = match raw_sha {
    text is Str => text
    else => {
      let shown = json.encode(raw_sha) ?? "null"
      return Err(error.failure(f"WebKit ICU source facts have invalid sha256: {shown}"))
    }
  }
  if !rx"^[0-9a-f]{64}$".matches(sha256) {
    return Err(error.failure(f"WebKit ICU source facts have invalid sha256: {sha256}"))
  }
  Ok(IcuFacts(version:, sha256:))
}

## Parse a SHA-256 checksum file into asset names and digests.
export proc parse_sums(text: Str) -> Result[Map[Str], Error] {
  var result: Map[Str] = {}
  for line in text.lines() {
    let parts = line.fields()
    if parts.len() == 2 and rx"^[0-9a-f]{64}$".matches(parts[0]) {
      result = result.set(parts[1], parts[0])
    }
  }
  if result.len() == 0 {
    return Err(error.failure("checksum file has no SHA-256 entries"))
  }
  Ok(result)
}

proc release_asset_map(repository: Str, tag: Str) -> Result[Map[Any], Error] {
  let api = fetch_json(f"https://api.github.com/repos/{repository}/releases/tags/{url_quote(tag)}")?
  let raw_assets = match api.get("assets") ?? null {
    items is List[Any] => items
    else => []
  }
  var assets: Map[Any] = {}
  for item in raw_assets {
    let fields = match item.require(Map[Any]) {
      Ok(value) => value
      Err(_) => { continue }
    }
    let name = match fields.get("name") ?? null {
      text is Str => text
      else => { continue }
    }
    let size = match fields.get("size") ?? null {
      number is Int => number
      else => { continue }
    }
    let url = match fields.get("browser_download_url") ?? null {
      text is Str => text
      else => { continue }
    }
    let digest = match fields.get("digest") ?? null {
      text is Str => text
      else => ""
    }
    let sha256 = common.drop_prefix(digest, "sha256:")
    var metadata: Map[Any] = {}
    metadata = metadata.set("size", size)
    metadata = metadata.set("url", url)
    metadata = metadata.set("sha256", sha256)
    assets = assets.set(name, metadata)
  }
  Ok(assets)
}

proc resolve_bootstrap() -> Result[Resolution, Error] {
  let api = fetch_json(f"https://api.github.com/repos/{BUN_REPOSITORY}/releases/latest")?
  let raw_tag = api.get("tag_name") ?? null
  let tag = match raw_tag {
    text is Str => text
    else => ""
  }
  if !tag.starts_with("bun-v") {
    return Err(error.failure("latest Bun release has no bun-v tag"))
  }
  let version = common.drop_prefix(tag, "bun-v")
  let sums_url = f"https://github.com/{BUN_REPOSITORY}/releases/download/{tag}/SHASUMS256.txt"
  let sums_text = match fetch_bytes(sums_url) {
    Ok(body) => match body.utf8() {
      Ok(text) => text
      Err(failure) => {
        return Err(error.failure(f"cannot verify Bun bootstrap checksums: {failure.message}"))
      }
    }
    Err(failure) => {
      return Err(error.failure(f"cannot verify Bun bootstrap checksums: {failure.message}"))
    }
  }
  let sums = match parse_sums(sums_text) {
    Ok(value) => value
    Err(failure) => {
      return Err(error.failure(f"cannot verify Bun bootstrap checksums: {failure.message}"))
    }
  }
  let assets = release_asset_map(BUN_REPOSITORY, tag)?
  var entries: List[Map[Any]] = []
  var locked_assets: Map[Any] = {}
  for triple in targets.TRIPLES {
    let asset = BOOTSTRAP_ASSETS.get(triple)?
    if asset not in assets or asset not in sums {
      return Err(error.failure(f"Bun bootstrap release lacks {asset}"))
    }
    let metadata = assets.get(asset)?.require(Map[Any])?
    let sha256 = sums.get(asset)?
    let api_sha = metadata.get("sha256")?.require(Str)?
    if api_sha != "" and api_sha != sha256 {
      return Err(error.failure(f"Bun bootstrap checksum and API digest disagree for {asset}"))
    }
    let url = metadata.get("url")?.require(Str)?
    let size = metadata.get("size")?.require(Int)?
    let entry = input_entry(f"bun-bootstrap-{triple}", version, url, sha256, size, "bootstrap", triple)
    var with_extras = entry
    with_extras = with_extras.set("license", "MIT")
    with_extras = with_extras.set("purpose", "Verified executable used only to run Bun's build scripts")
    entries += [with_extras]
    var locked: Map[Any] = {}
    locked = locked.set("name", asset)
    locked = locked.set("sha256", sha256)
    locked = locked.set("size", size)
    locked = locked.set("url", url)
    locked_assets = locked_assets.set(triple, locked)
  }
  var info: Map[Any] = {}
  info = info.set("version", version)
  info = info.set("tag", tag)
  info = info.set("assets", locked_assets)
  info = info.set("shasums_url", sums_url)
  Ok(Resolution(entries:, info:))
}

proc resolve_rust(channel: Str) -> Result[Resolution, Error] {
  let matches = rx"^nightly-([0-9]{4}-[0-9]{2}-[0-9]{2})$".captures(channel)
  if matches.len() < 2 {
    return Err(error.failure(f"unsupported Rust channel for pinning: {channel}"))
  }
  let date = matches[1]
  let manifest_url = f"https://static.rust-lang.org/dist/{date}/channel-rust-nightly.toml"
  let manifest_bytes = match fetch_bytes(manifest_url) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read Rust channel manifest: {failure.message}")) }
  }
  let manifest_text = match manifest_bytes.utf8() {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read Rust channel manifest: {failure.message}")) }
  }
  let decoded = match toml.decode(manifest_text) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read Rust channel manifest: {failure.message}")) }
  }
  let manifest = decoded.require(Map[Any])?
  let pkg = manifest.get("pkg")?.require(Map[Any])?
  let rustc_info = pkg.get("rustc")?.require(Map[Any])?
  let rust_version = rustc_info.get("version")?.require(Str)?
  let git_commit = rustc_info.get("git_commit_hash")?.require(Str)?
  var entries: List[Map[Any]] = []
  for triple in targets.TRIPLES {
    for package in RUST_PACKAGES {
      let package_info = pkg.get(package)?.require(Map[Any])?
      let target_map = package_info.get("target")?.require(Map[Any])?
      if triple not in target_map {
        return Err(error.failure(f"Rust {channel} lacks {package} for {triple}"))
      }
      let triple_info = target_map.get(triple)?.require(Map[Any])?
      let available = match triple_info.get("available") ?? null {
        flag is Bool => flag
        else => false
      }
      if !available {
        return Err(error.failure(f"Rust {channel} lacks {package} for {triple}"))
      }
      let url = match triple_info.get("xz_url") ?? null {
        text is Str => text
        else => { return Err(error.failure(f"Rust {package} for {triple} lacks xz metadata")) }
      }
      let sha256 = match triple_info.get("xz_hash") ?? null {
        text is Str => text
        else => { return Err(error.failure(f"Rust {package} for {triple} lacks xz metadata")) }
      }
      let short = common.drop_prefix(package, "rust-")
      let size = content_length(url)?
      let entry = input_entry(f"rust-{short}-{triple}", rust_version, url, sha256, size, "toolchain", triple)
      var with_extras = entry
      with_extras = with_extras.set("channel", channel)
      with_extras = with_extras.set("package", package)
      with_extras = with_extras.set("license", "MIT OR Apache-2.0")
      with_extras = with_extras.set("purpose", "Pinned Rust compiler component selected by Bun's rust-toolchain.toml")
      entries += [with_extras]
    }
  }
  let source_info = pkg.get("rust-src")?.require(Map[Any])?
  let source_targets = source_info.get("target")?.require(Map[Any])?
  let source = source_targets.get("*")?.require(Map[Any])?
  let source_url = source.get("xz_url")?.require(Str)?
  let source_sha = source.get("xz_hash")?.require(Str)?
  let source_size = content_length(source_url)?
  let source_entry = input_entry("rust-src", rust_version, source_url, source_sha, source_size, "toolchain", null)
  var source_extras = source_entry
  source_extras = source_extras.set("channel", channel)
  source_extras = source_extras.set("package", "rust-src")
  source_extras = source_extras.set("license", "MIT OR Apache-2.0")
  source_extras = source_extras.set("purpose", "Rust standard library sources required by Bun's -Zbuild-std build")
  entries += [source_extras]
  var info: Map[Any] = {}
  info = info.set("channel", channel)
  info = info.set("date", date)
  info = info.set("manifest_url", manifest_url)
  info = info.set("manifest_sha256", hash.sha256(manifest_bytes).hex())
  info = info.set("manifest_size", manifest_bytes.len())
  info = info.set("rustc_version", rust_version)
  info = info.set("rustc_commit", git_commit)
  Ok(Resolution(entries:, info:))
}

proc resolve_kache() -> Result[Resolution, Error] {
  let assets = release_asset_map(KACHE_REPOSITORY, KACHE_TAG)?
  let commit = common.drop_prefix(KACHE_TAG, "release-")
  let cargo_url = f"https://raw.githubusercontent.com/{KACHE_REPOSITORY}/{commit}/Cargo.toml"
  let cargo_text = match fetch_bytes(cargo_url) {
    Ok(body) => match body.utf8() {
      Ok(text) => text
      Err(failure) => { return Err(error.failure(f"cannot read kache Cargo.toml: {failure.message}")) }
    }
    Err(failure) => { return Err(error.failure(f"cannot read kache Cargo.toml: {failure.message}")) }
  }
  let version_re = regex.compile("(?m)^version\\s*=\\s*\"([^\"]+)\"")?
  let version_matches = version_re.captures(cargo_text)
  if version_matches.len() < 2 {
    return Err(error.failure("kache Cargo.toml lacks a workspace version"))
  }
  let version = version_matches[1]
  var entries: List[Map[Any]] = []
  var locked_assets: Map[Any] = {}
  for triple in targets.TRIPLES {
    let suffix = if triple.ends_with("linux-musl") { "-static" } else { "" }
    for product in KACHE_PRODUCTS {
      let asset = f"{product}-{triple}{suffix}.tar.xz"
      if asset not in assets {
        return Err(error.failure(f"kache release lacks {asset}"))
      }
      let metadata = assets.get(asset)?.require(Map[Any])?
      let sha256 = match metadata.get("sha256") ?? null {
        text is Str => text
        else => ""
      }
      if sha256 == "" {
        return Err(error.failure(f"kache release lacks {asset}"))
      }
      let url = metadata.get("url")?.require(Str)?
      let size = metadata.get("size")?.require(Int)?
      let entry = input_entry(f"{product}-{triple}", version, url, sha256, size, "tool", triple)
      var with_extras = entry
      with_extras = with_extras.set("release", KACHE_TAG)
      with_extras = with_extras.set("license", "MIT OR Apache-2.0")
      with_extras = with_extras.set("purpose", "Compiler cache client or engine")
      entries += [with_extras]
      locked_assets = locked_assets.set(f"{product}-{triple}", metadata)
    }
  }
  var info: Map[Any] = {}
  info = info.set("version", version)
  info = info.set("tag", KACHE_TAG)
  info = info.set("assets", locked_assets)
  Ok(Resolution(entries:, info:))
}

proc resolve_ninja(root: Path) -> Result[Resolution, Error] {
  let assets = release_asset_map("ninja-build/ninja", NINJA_TAG)?
  var entries: List[Map[Any]] = []
  var locked_assets: Map[Any] = {}
  let version = common.drop_prefix(NINJA_TAG, "v")
  for triple in targets.TRIPLES {
    let asset = NINJA_ASSETS.get(triple)?
    if asset not in assets {
      return Err(error.failure(f"Ninja release lacks {asset}"))
    }
    let metadata = assets.get(asset)?.require(Map[Any])?
    let sha256 = match metadata.get("sha256") ?? null {
      text is Str => text
      else => ""
    }
    if sha256 == "" {
      return Err(error.failure(f"Ninja release lacks {asset}"))
    }
    let url = metadata.get("url")?.require(Str)?
    let size = metadata.get("size")?.require(Int)?
    let entry = input_entry(f"ninja-oracle-{triple}", version, url, sha256, size, "oracle", triple)
    var with_extras = entry
    with_extras = with_extras.set("license", "Apache-2.0")
    with_extras = with_extras.set("purpose", "Differential reference only; production builds use Gluon")
    entries += [with_extras]
    locked_assets = locked_assets.set(triple, metadata)
  }
  let source_url = f"https://github.com/ninja-build/ninja/archive/refs/tags/{NINJA_TAG}.tar.gz"
  let source_meta = verified_archive_metadata(root, "ninja-src", source_url)?
  let source_entry = input_entry("ninja-src", version, source_url, source_meta.sha256, source_meta.size,
                                "dependency", null)
  var source_extras = source_entry
  source_extras = source_extras.set("license", "Apache-2.0")
  source_extras = source_extras.set("purpose",
    "Upstream Ninja source for musl-capable differential reference executables")
  entries += [source_extras]
  var info: Map[Any] = {}
  info = info.set("version", version)
  info = info.set("tag", NINJA_TAG)
  info = info.set("assets", locked_assets)
  Ok(Resolution(entries:, info:))
}

proc fetch_tool(url: Str) -> Result[Bytes, Error] {
  tool_lock.fetch_https(url)
}

proc locked_entry_map(entry: tool_lock.LockedEntry) -> Result[Map[Any], Error] {
  var assets: Map[Any] = {}
  for triple in entry.assets.keys() |> sort |> collect() {
    let pin = entry.assets.get(triple)?
    var row: Map[Any] = {}
    row = row.set("name", pin.name)
    row = row.set("size", pin.size)
    row = row.set("sha256", pin.sha256)
    assets = assets.set(triple, row)
  }
  var result: Map[Any] = {}
  result = result.set("assets", assets)
  result = result.set("product", entry.product)
  result = result.set("repository", entry.repository)
  result = result.set("tag", entry.tag)
  result = result.set("version", entry.version)
  Ok(result)
}

## The owned tools lock document for the current producer pins.
export proc tool_document() -> Result[Map[Any], Error] {
  let pairs = [
    {tool: "gluon", tag: GLUON_TAG},
    {tool: "llvm", tag: LLVM_TAG},
    {tool: "cmake", tag: CMAKE_TAG},
    {tool: "git", tag: GIT_TAG},
  ]
  var entries: Map[Any] = {}
  for pair in pairs {
    let locked = match tool_lock.lock_entry(pair.tool, pair.tag, fetch_tool) {
      Ok(value) => value
      Err(failure) => { return Err(error.failure(failure.message)) }
    }
    entries = entries.set(pair.tool, locked_entry_map(locked)?)
  }
  var document: Map[Any] = {}
  document = document.set("schema", 1)
  document = document.set("tools", entries)
  Ok(document)
}

## Carry the hand-pinned kernel headers through an update.
export proc locked_linux_headers(root: Path) -> Result[List[Map[Any]], Error] {
  var names: List[Str] = []
  for triple in targets.TRIPLES {
    if triple.ends_with("-linux-musl") {
      names += [f"linux-headers-{triple}"]
    }
  }
  let raw = match json.decode((root / "sources.lock.json").read_text()?) {
    Ok(value) => value
    Err(failure) => { return Err(error.failure(f"cannot read sources.lock.json: {failure.message}")) }
  }
  let document = raw.require(Map[Any])?
  let items = document.get("inputs")?.require(List[Any])?
  var locked: Map[Any] = {}
  for value in items {
    let item = value.require(Map[Any])?
    let name = item.get("name")?.require(Str)?
    locked = locked.set(name, item)
  }
  var missing: List[Str] = []
  for name in names {
    if name not in locked {
      missing += [name]
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    return Err(error.failure(f"sources.lock.json lacks [{listed}]"))
  }
  var result: List[Map[Any]] = []
  for name in names {
    result += [locked.get(name)?.require(Map[Any])?]
  }
  Ok(result)
}

proc resolve_dependency_sources(root: Path, facts: SourceFacts) -> Result[List[Map[Any]], Error] {
  var entries: List[Map[Any]] = []
  for source in DEPENDENCY_SOURCES {
    let url = f"https://github.com/{source.repository}/archive/{source.commit}.tar.gz"
    let metadata = verified_archive_metadata(root, source.name, url)?
    let version = source.commit[0..12]
    let entry = input_entry(source.name, version, url, metadata.sha256, metadata.size, "dependency", null)
    var with_extras = entry
    with_extras = with_extras.set("repository", source.repository)
    with_extras = with_extras.set("commit", source.commit)
    with_extras = with_extras.set("purpose", "Verified upstream dependency source archive for the pinned Bun build")
    entries += [with_extras]
  }
  let musl_url = "https://distfiles.alpinelinux.org/distfiles/v3.24/musl-1.2.6.tar.gz"
  let musl_meta = verified_archive_metadata(root, "musl", musl_url)?
  let musl_entry = input_entry("musl", "1.2.6", musl_url, musl_meta.sha256, musl_meta.size, "toolchain", null)
  var musl_extras = musl_entry
  musl_extras = musl_extras.set("license", "MIT")
  musl_extras = musl_extras.set("purpose", "musl 1.2.6 source for the controlled target C library headers")
  entries += [musl_extras]
  let node_url = f"https://nodejs.org/dist/v{facts.nodejs_version}/node-v{facts.nodejs_version}-headers.tar.gz"
  let node_meta = verified_archive_metadata(root, "nodejs-headers", node_url)?
  let node_entry = input_entry("nodejs-headers", facts.nodejs_version, node_url, node_meta.sha256,
                               node_meta.size, "dependency", null)
  var node_extras = node_entry
  node_extras = node_extras.set("license", "MIT")
  node_extras = node_extras.set("purpose", "Node.js headers for Bun's pinned N-API compatibility surface")
  entries += [node_extras]
  let icu = read_icu_facts(facts.webkit_revision)?
  let icu_url = f"https://github.com/unicode-org/icu/releases/download/release-{icu.version}/icu4c-{icu.version}-sources.tgz"
  let icu_meta = verified_archive_metadata(root, "icu4c", icu_url)?
  if icu_meta.sha256 != icu.sha256 {
    return Err(error.failure(
      f"ICU archive digest {icu_meta.sha256} does not match WebKit-pinned {icu.sha256}"))
  }
  let icu_entry = input_entry("icu4c", icu.version, icu_url, icu.sha256, icu_meta.size, "dependency", null)
  var icu_extras = icu_entry
  icu_extras = icu_extras.set("license", "Unicode-DFS-2016")
  icu_extras = icu_extras.set("purpose", "ICU4C source selected by the pinned WebKit checkout for local JSC builds")
  entries += [icu_extras]
  Ok(entries)
}

proc entry_name(item: Map[Any]) -> Str {
  match item.get("name") ?? null {
    text is Str => text
    else => ""
  }
}

proc build_documents(
  root: Path,
  revision: Str,
  branch: Str,
  facts: SourceFacts,
  source_entry: Map[Any],
) -> Result[Documents, Error] {
  let bootstrap = resolve_bootstrap()?
  let rust = resolve_rust(facts.rust_channel)?
  let kache = resolve_kache()?
  let ninja = resolve_ninja(root)?
  let dependency_entries = resolve_dependency_sources(root, facts)?
  let headers_entries = locked_linux_headers(root)?
  var inputs: List[Map[Any]] = [source_entry]
  for item in bootstrap.entries { inputs += [item] }
  for item in rust.entries { inputs += [item] }
  for item in kache.entries { inputs += [item] }
  for item in ninja.entries { inputs += [item] }
  for item in dependency_entries { inputs += [item] }
  for item in headers_entries { inputs += [item] }
  inputs = inputs |> sort-by { |item| entry_name(item) } |> collect()
  var sources: Map[Any] = {}
  sources = sources.set("schema_version", 1)
  sources = sources.set("inputs", inputs)
  var upstream: Map[Any] = {}
  upstream = upstream.set("repository", BUN_REPOSITORY)
  upstream = upstream.set("default_branch", branch)
  upstream = upstream.set("revision", revision)
  upstream = upstream.set("version", facts.version)
  upstream = upstream.set("distribution_version", f"{facts.version}-dev.{revision[0..8]}")
  upstream = upstream.set("webkit_revision", facts.webkit_revision)
  upstream = upstream.set("nodejs_version", facts.nodejs_version)
  var producers: Map[Any] = {}
  var gluon_info: Map[Any] = {}
  gluon_info = gluon_info.set("tag", GLUON_TAG)
  producers = producers.set("gluon", gluon_info)
  var llvm_info: Map[Any] = {}
  llvm_info = llvm_info.set("tag", LLVM_TAG)
  llvm_info = llvm_info.set("version", "23.1.5")
  producers = producers.set("llvm", llvm_info)
  producers = producers.set("kache", kache.info)
  producers = producers.set("ninja_oracle", ninja.info)
  var bootstrap_document: Map[Any] = {}
  bootstrap_document = bootstrap_document.set("schema_version", 1)
  bootstrap_document = bootstrap_document.set("upstream", upstream)
  bootstrap_document = bootstrap_document.set("bootstrap", bootstrap.info)
  bootstrap_document = bootstrap_document.set("rust", rust.info)
  bootstrap_document = bootstrap_document.set("producers", producers)
  let tools = tool_document()?
  Ok(Documents(sources:, bootstrap: bootstrap_document, tools:))
}

## Resolve upstream Bun's tip and rewrite any lock whose bytes change.
export proc update(root: Path) -> Result[List[Str], Error] {
  let head = resolve_head()?
  let source_url = f"https://github.com/{BUN_REPOSITORY}/archive/{head.revision}.tar.gz"
  let archive = cached_source(root, head.revision, source_url)?
  let facts = read_source_facts(archive.path)?
  let source_entry = input_entry("bun", facts.version, source_url, archive.sha256, archive.size, "source", null)
  var source_extras = source_entry
  source_extras = source_extras.set("revision", head.revision)
  source_extras = source_extras.set("license", "MIT")
  source_extras = source_extras.set("purpose", "Bun upstream source archive at the immutable candidate commit")
  let documents = build_documents(root, head.revision, head.branch, facts, source_extras)?
  let outputs = [
    {name: "sources.lock.json", document: documents.sources},
    {name: "bootstrap.lock.json", document: documents.bootstrap},
    {name: ".github/tools.lock.json", document: documents.tools},
  ]
  var changed: List[Str] = []
  for output in outputs {
    if common.write_json_if_changed(root / output.name, output.document)? {
      changed += [output.name]
    }
  }
  Ok(changed)
}
