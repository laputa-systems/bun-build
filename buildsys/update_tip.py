from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tarfile
import tempfile
import tomllib
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, cast

from buildlib import locks, tools

from buildsys.lockmodel import write_json_if_changed
from buildsys.targets import SUPPORTED_TRIPLES

BUN_REPOSITORY = "oven-sh/bun"
LLVM_TAG = "release-79a87118ebaa6b68726504cd2e65522c18da149d"
GLUON_TAG = "release-eb585f078e592bcfb36e6d8190b9ba8365ff88a2"
CMAKE_TAG = "release-973009dec3f690c9d41122d27c6e8f93ef7f7e70"
GIT_TAG = "release-de7a318531a35ad7bca91afcb54b7963780eb931"
CPYTHON_TAG = "release-fdb098969e501918275485685ef4298b4c9fb8e3"
KACHE_REPOSITORY = "joshuarli/kache"
KACHE_TAG = "release-1757c99e3ca8a3b1c0adda7d9cf1d9df11f9fb67"
NINJA_TAG = "v1.13.2"
BUILDLIB_VERSION = "0.10.0"
BUILDLIB_URL = "https://pypi.17166969.xyz/current/wheels/laputa_buildlib-0.10.0-py3-none-any.whl"
BUILDLIB_SHA256 = "9265054b6ae6fa9fb5255c3a0404ee00df070dc65c94516879594bfc4dd6cced"
BUILDLIB_SIZE = 47414

BOOTSTRAP_ASSETS = {
    "aarch64-apple-darwin": "bun-darwin-aarch64.zip",
    "aarch64-unknown-linux-musl": "bun-linux-aarch64-musl.zip",
    "x86_64-unknown-linux-musl": "bun-linux-x64-musl.zip",
}
NINJA_ASSETS = {
    "aarch64-apple-darwin": "ninja-mac.zip",
    "aarch64-unknown-linux-musl": "ninja-linux-aarch64.zip",
    "x86_64-unknown-linux-musl": "ninja-linux.zip",
}
KACHE_PRODUCTS = ("kache", "kache-engine")
RUST_PACKAGES = ("rustc", "cargo", "rust-std")
DEPENDENCY_SOURCES = (
    ("dep-boringssl", "oven-sh/boringssl", "fe703e9faa3bfd22b04eb192066856557b7e015c"),
    ("dep-highway", "google/highway", "2607d3b5b0113992fe84d3848859eae13b3b52c1"),
    ("dep-lolhtml", "oven-sh/lol-html", "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e"),
    ("dep-lsqpack", "litespeedtech/ls-qpack", "91567706c41c0d97ab8dc576873ecd472d7869fa"),
    ("dep-lsquic", "litespeedtech/lsquic", "f52c00172e04f9b889ab9e28d21e5d1805133cfb"),
    ("dep-mimalloc", "oven-sh/mimalloc", "5945551d9ea1e3c83dbf5b198b00a3ec51aee395"),
    ("dep-rust-argon2", "sru-systems/rust-argon2", "ed81866f163f0c7026aa6fd8388adf37242eb32a"),
    ("dep-tinycc", "oven-sh/tinycc", "05f0fafaa3be31e31d7b4b5c17dc60f62c991171"),
)
USER_AGENT = {"User-Agent": "laputa-bun-build/0.1"}


class UpdateError(Exception):
    pass


@dataclass(frozen=True)
class SourceFacts:
    version: str
    rust_channel: str
    webkit_revision: str
    nodejs_version: str


@dataclass(frozen=True)
class IcuFacts:
    version: str
    sha256: str


def request_headers(url: str) -> dict[str, str]:
    token = os.environ.get("GITHUB_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        return {**USER_AGENT, "Authorization": f"Bearer {token}"}
    return USER_AGENT


def fetch_bytes(url: str, *, head: bool = False) -> bytes:
    request = urllib.request.Request(url, headers=request_headers(url), method="HEAD" if head else "GET")
    with urllib.request.urlopen(request, timeout=120) as response:
        return response.read() if not head else b""


def fetch_json(url: str) -> dict[str, Any]:
    try:
        value = json.loads(fetch_bytes(url))
    except (OSError, json.JSONDecodeError) as error:
        raise UpdateError(f"cannot fetch JSON {url}: {error}") from error
    if not isinstance(value, dict):
        raise UpdateError(f"{url}: expected a JSON object")
    return value


def content_length(url: str) -> int:
    request = urllib.request.Request(url, headers=USER_AGENT, method="HEAD")
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            value = response.headers.get("content-length")
    except OSError as error:
        raise UpdateError(f"cannot size {url}: {error}") from error
    if value is None or not value.isdigit():
        raise UpdateError(f"{url}: missing numeric content-length")
    return int(value)


def resolve_head() -> tuple[str, str]:
    completed = subprocess.run(
        ["git", "ls-remote", "--symref", f"https://github.com/{BUN_REPOSITORY}.git", "HEAD"],
        check=False,
        capture_output=True,
        text=True,
        timeout=120,
    )
    if completed.returncode != 0:
        raise UpdateError(f"git ls-remote failed: {completed.stderr.strip()}")
    branch = re.search(r"^ref: refs/heads/(\S+)\s+HEAD$", completed.stdout, re.MULTILINE)
    revision = re.search(r"^([0-9a-f]{40})\s+HEAD$", completed.stdout, re.MULTILINE)
    if branch is None or revision is None:
        raise UpdateError("git ls-remote did not resolve a default branch HEAD")
    return branch.group(1), revision.group(1)


def input_entry(
    name: str,
    version: str,
    url: str,
    sha256: str,
    size: int,
    role: str,
    target: str | None = None,
    **extra: object,
) -> dict[str, object]:
    entry: dict[str, object] = {
        "name": name,
        "version": version,
        "url": url,
        "sha256": sha256,
        "size": size,
        "role": role,
    }
    if target is not None:
        entry["target"] = target
    entry.update(extra)
    return entry


def download_initial(url: str, root: Path, revision: str) -> tuple[Path, str, int]:
    scratch = root / ".work" / "update"
    scratch.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(prefix=f"bun-{revision}.", suffix=".tar.gz", dir=scratch)
    temporary = Path(temporary_name)
    try:
        digest = hashlib.sha256()
        size = 0
        request = urllib.request.Request(url, headers=USER_AGENT)
        with urllib.request.urlopen(request, timeout=180) as response, os.fdopen(descriptor, "wb") as output:
            while chunk := response.read(1 << 20):
                digest.update(chunk)
                size += len(chunk)
                output.write(chunk)
        sha256 = digest.hexdigest()
        filename = urllib.parse.urlsplit(url).path.rsplit("/", 1)[-1]
        final = root / ".work" / "downloads" / sha256 / filename
        final.parent.mkdir(parents=True, exist_ok=True)
        if final.exists():
            final.unlink()
        os.replace(temporary, final)
        return final, sha256, size
    except OSError as error:
        temporary.unlink(missing_ok=True)
        raise UpdateError(f"cannot download Bun source archive: {error}") from error


def download_measured(name: str, url: str, root: Path) -> tuple[Path, str, int]:
    scratch = root / ".work" / "update"
    scratch.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(prefix=f"{name}.", suffix=".download", dir=scratch)
    temporary = Path(temporary_name)
    try:
        digest = hashlib.sha256()
        size = 0
        request = urllib.request.Request(url, headers=USER_AGENT)
        with urllib.request.urlopen(request, timeout=300) as response, os.fdopen(descriptor, "wb") as output:
            while chunk := response.read(1 << 20):
                digest.update(chunk)
                size += len(chunk)
                output.write(chunk)
        sha256 = digest.hexdigest()
        filename = urllib.parse.urlsplit(url).path.rsplit("/", 1)[-1]
        final = root / ".work" / "downloads" / sha256 / filename
        final.parent.mkdir(parents=True, exist_ok=True)
        if final.exists():
            final.unlink()
        os.replace(temporary, final)
        return final, sha256, size
    except OSError as error:
        temporary.unlink(missing_ok=True)
        raise UpdateError(f"cannot download {name}: {error}") from error


def verified_archive_metadata(root: Path, name: str, url: str) -> tuple[str, int]:
    lock_path = root / "sources.lock.json"
    if lock_path.exists():
        try:
            existing = locks.load_sources(lock_path).get(name)
        except locks.LockError:
            existing = None
        if existing is not None and existing.url == url:
            filename = urllib.parse.urlsplit(url).path.rsplit("/", 1)[-1]
            destination = root / ".work" / "downloads" / existing.sha256 / filename
            try:
                locks.fetch_input(existing, destination)
            except locks.FetchError as error:
                raise UpdateError(str(error)) from error
            if existing.size is None:
                raise UpdateError(f"locked input {name} lacks a byte size")
            return existing.sha256, existing.size
    _path, sha256, size = download_measured(name, url, root)
    return sha256, size


def cached_source(root: Path, revision: str, url: str) -> tuple[Path, str, int]:
    lock_path = root / "sources.lock.json"
    if lock_path.exists():
        try:
            existing = locks.load_sources(lock_path).get("bun")
        except (locks.LockError, locks.FetchError):
            existing = None
        if existing is not None and existing.extra.get("revision") == revision:
            filename = urllib.parse.urlsplit(url).path.rsplit("/", 1)[-1]
            destination = root / ".work" / "downloads" / existing.sha256 / filename
            try:
                locks.fetch_input(existing, destination)
            except locks.FetchError as error:
                raise UpdateError(str(error)) from error
            if existing.size is None:
                raise UpdateError("locked Bun source lacks a byte size")
            return destination, existing.sha256, existing.size
    return download_initial(url, root, revision)


def read_source_facts(archive: Path) -> SourceFacts:
    found: dict[str, bytes] = {}
    wanted = {
        "package.json": "package",
        "rust-toolchain.toml": "rust",
        "scripts/build/deps/webkit.ts": "webkit",
        "scripts/build/ci-images/spec.ts": "spec",
    }
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar:
            if not member.isfile():
                continue
            parts = member.name.split("/")
            if len(parts) < 2:
                continue
            relative = "/".join(parts[1:])
            kind = wanted.get(relative)
            if kind is None or kind in found:
                continue
            stream = tar.extractfile(member)
            if stream is not None:
                found[kind] = stream.read()
            if len(found) == len(wanted):
                break
    missing = sorted(set(wanted.values()) - set(found))
    if missing:
        raise UpdateError(f"Bun source archive lacks {missing}")
    try:
        package = json.loads(found["package"])
        version = package["version"]
        rust_text = found["rust"].decode()
        webkit_text = found["webkit"].decode()
        spec_text = found["spec"].decode()
    except (json.JSONDecodeError, KeyError, TypeError, UnicodeDecodeError) as error:
        raise UpdateError(f"cannot parse Bun source facts: {error}") from error
    channel = re.search(r'^\s*channel\s*=\s*"([^"]+)"', rust_text, re.MULTILINE)
    webkit = re.search(r'WEBKIT_VERSION\s*=\s*"(?:autobuild-)?([0-9a-f]{40})"', webkit_text)
    nodejs = re.search(r'nodejs:\s*\{\s*version:\s*"([^"]+)"', spec_text)
    if not isinstance(version, str) or channel is None or webkit is None or nodejs is None:
        raise UpdateError("Bun source facts are incomplete")
    return SourceFacts(
        version=version,
        rust_channel=channel.group(1),
        webkit_revision=webkit.group(1),
        nodejs_version=nodejs.group(1),
    )


def read_icu_facts(webkit_revision: str) -> IcuFacts:
    url = f"https://raw.githubusercontent.com/oven-sh/WebKit/{webkit_revision}/icu/source.json"
    document = fetch_json(url)
    version = document.get("version")
    sha256 = document.get("sha256")
    if not isinstance(version, str) or re.fullmatch(r"\d+\.\d+", version) is None:
        raise UpdateError(f"WebKit ICU source facts have invalid version: {version!r}")
    if not isinstance(sha256, str) or re.fullmatch(r"[0-9a-f]{64}", sha256) is None:
        raise UpdateError(f"WebKit ICU source facts have invalid sha256: {sha256!r}")
    return IcuFacts(version, sha256)


def parse_sums(text: str) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 2 and re.fullmatch(r"[0-9a-f]{64}", parts[0]):
            result[parts[1]] = parts[0]
    if not result:
        raise UpdateError("checksum file has no SHA-256 entries")
    return result


def release_asset_map(repository: str, tag: str) -> dict[str, dict[str, object]]:
    api = fetch_json(f"https://api.github.com/repos/{repository}/releases/tags/{urllib.parse.quote(tag)}")
    assets: dict[str, dict[str, object]] = {}
    for asset in api.get("assets", []):
        if not isinstance(asset, dict):
            continue
        name = asset.get("name")
        size = asset.get("size")
        url = asset.get("browser_download_url")
        digest = asset.get("digest", "")
        if isinstance(name, str) and type(size) is int and isinstance(url, str):
            sha256 = digest.removeprefix("sha256:") if isinstance(digest, str) else ""
            assets[name] = {"size": size, "url": url, "sha256": sha256}
    return assets


def resolve_bootstrap() -> tuple[list[dict[str, object]], dict[str, object]]:
    api = fetch_json(f"https://api.github.com/repos/{BUN_REPOSITORY}/releases/latest")
    tag = api.get("tag_name")
    if not isinstance(tag, str) or not tag.startswith("bun-v"):
        raise UpdateError("latest Bun release has no bun-v tag")
    version = tag.removeprefix("bun-v")
    sums_url = f"https://github.com/{BUN_REPOSITORY}/releases/download/{tag}/SHASUMS256.txt"
    try:
        sums = parse_sums(fetch_bytes(sums_url).decode())
    except (OSError, UnicodeDecodeError, UpdateError) as error:
        raise UpdateError(f"cannot verify Bun bootstrap checksums: {error}") from error
    assets = release_asset_map(BUN_REPOSITORY, tag)
    entries: list[dict[str, object]] = []
    locked_assets: dict[str, object] = {}
    for triple in SUPPORTED_TRIPLES:
        asset = BOOTSTRAP_ASSETS[triple]
        metadata = assets.get(asset)
        sha256 = sums.get(asset)
        if metadata is None or sha256 is None:
            raise UpdateError(f"Bun bootstrap release lacks {asset}")
        if metadata["sha256"] and metadata["sha256"] != sha256:
            raise UpdateError(f"Bun bootstrap checksum and API digest disagree for {asset}")
        url = str(metadata["url"])
        size = cast(int, metadata["size"])
        entries.append(input_entry(
            f"bun-bootstrap-{triple}", version, url, sha256, size, "bootstrap", triple,
            license="MIT", purpose="Verified executable used only to run Bun's build scripts",
        ))
        locked_assets[triple] = {"name": asset, "sha256": sha256, "size": size, "url": url}
    return entries, {
        "version": version,
        "tag": tag,
        "assets": locked_assets,
        "shasums_url": sums_url,
    }


def resolve_rust(channel: str) -> tuple[list[dict[str, object]], dict[str, object]]:
    match = re.fullmatch(r"nightly-(\d{4}-\d{2}-\d{2})", channel)
    if match is None:
        raise UpdateError(f"unsupported Rust channel for pinning: {channel}")
    date = match.group(1)
    manifest_url = f"https://static.rust-lang.org/dist/{date}/channel-rust-nightly.toml"
    try:
        manifest_bytes = fetch_bytes(manifest_url)
        manifest = tomllib.loads(manifest_bytes.decode())
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as error:
        raise UpdateError(f"cannot read Rust channel manifest: {error}") from error
    entries: list[dict[str, object]] = []
    rust_version = manifest["pkg"]["rustc"]["version"]
    git_commit = manifest["pkg"]["rustc"]["git_commit_hash"]
    for triple in SUPPORTED_TRIPLES:
        for package in RUST_PACKAGES:
            target = manifest["pkg"][package]["target"].get(triple)
            if not isinstance(target, dict) or target.get("available") is not True:
                raise UpdateError(f"Rust {channel} lacks {package} for {triple}")
            url = target.get("xz_url")
            sha256 = target.get("xz_hash")
            if not isinstance(url, str) or not isinstance(sha256, str):
                raise UpdateError(f"Rust {package} for {triple} lacks xz metadata")
            entries.append(input_entry(
                f"rust-{package.removeprefix('rust-')}-{triple}", rust_version, url, sha256, content_length(url), "toolchain", triple,
                channel=channel, package=package, license="MIT OR Apache-2.0",
                purpose="Pinned Rust compiler component selected by Bun's rust-toolchain.toml",
            ))
    source = manifest["pkg"]["rust-src"]["target"]["*"]
    entries.append(input_entry(
        "rust-src", rust_version, source["xz_url"], source["xz_hash"], content_length(source["xz_url"]),
        "toolchain", None, channel=channel, package="rust-src", license="MIT OR Apache-2.0",
        purpose="Rust standard library sources required by Bun's -Zbuild-std build",
    ))
    return entries, {
        "channel": channel,
        "date": date,
        "manifest_url": manifest_url,
        "manifest_sha256": hashlib.sha256(manifest_bytes).hexdigest(),
        "manifest_size": len(manifest_bytes),
        "rustc_version": rust_version,
        "rustc_commit": git_commit,
    }


def resolve_kache() -> tuple[list[dict[str, object]], dict[str, object]]:
    assets = release_asset_map(KACHE_REPOSITORY, KACHE_TAG)
    commit = KACHE_TAG.removeprefix("release-")
    try:
        cargo = fetch_bytes(f"https://raw.githubusercontent.com/{KACHE_REPOSITORY}/{commit}/Cargo.toml").decode()
    except (OSError, UnicodeDecodeError) as error:
        raise UpdateError(f"cannot read kache Cargo.toml: {error}") from error
    version_match = re.search(r'^version\s*=\s*"([^"]+)"', cargo, re.MULTILINE)
    if version_match is None:
        raise UpdateError("kache Cargo.toml lacks a workspace version")
    version = version_match.group(1)
    entries: list[dict[str, object]] = []
    locked_assets: dict[str, object] = {}
    for triple in SUPPORTED_TRIPLES:
        suffix = "-static" if triple.endswith("linux-musl") else ""
        for product in KACHE_PRODUCTS:
            asset = f"{product}-{triple}{suffix}.tar.xz"
            metadata = assets.get(asset)
            if metadata is None or not metadata["sha256"]:
                raise UpdateError(f"kache release lacks {asset}")
            entries.append(input_entry(
                f"{product}-{triple}", version, str(metadata["url"]), str(metadata["sha256"]), cast(int, metadata["size"]),
                "tool", triple, release=KACHE_TAG, license="MIT OR Apache-2.0",
                purpose="Compiler cache client or engine",
            ))
            locked_assets[f"{product}-{triple}"] = metadata
    return entries, {"version": version, "tag": KACHE_TAG, "assets": locked_assets}


def resolve_ninja(root: Path) -> tuple[list[dict[str, object]], dict[str, object]]:
    assets = release_asset_map("ninja-build/ninja", NINJA_TAG)
    entries: list[dict[str, object]] = []
    locked_assets: dict[str, object] = {}
    for triple in SUPPORTED_TRIPLES:
        asset = NINJA_ASSETS[triple]
        metadata = assets.get(asset)
        if metadata is None or not metadata["sha256"]:
            raise UpdateError(f"Ninja release lacks {asset}")
        entries.append(input_entry(
            f"ninja-oracle-{triple}", NINJA_TAG.removeprefix("v"), str(metadata["url"]), str(metadata["sha256"]),
            cast(int, metadata["size"]), "oracle", triple, license="Apache-2.0",
            purpose="Differential reference only; production builds use Gluon",
        ))
        locked_assets[triple] = metadata
    source_url = f"https://github.com/ninja-build/ninja/archive/refs/tags/{NINJA_TAG}.tar.gz"
    source_sha256, source_size = verified_archive_metadata(root, "ninja-src", source_url)
    entries.append(input_entry(
        "ninja-src", NINJA_TAG.removeprefix("v"), source_url, source_sha256, source_size, "dependency", None,
        license="Apache-2.0", purpose="Upstream Ninja source for musl-capable differential reference executables",
    ))
    return entries, {"version": NINJA_TAG.removeprefix("v"), "tag": NINJA_TAG, "assets": locked_assets}


def tool_document() -> dict[str, object]:
    entries: dict[str, object] = {}
    for tool, tag in (("gluon", GLUON_TAG), ("llvm", LLVM_TAG), ("cmake", CMAKE_TAG), ("git", GIT_TAG),
                      ("cpython", CPYTHON_TAG)):
        entries[tool] = tools.lock_entry(tool, tag).as_dict()
    return {"schema": 1, "tools": entries}


def locked_linux_headers(root: Path) -> list[dict[str, object]]:
    """The kernel headers are pinned by hand, so an update carries the locked entries over."""
    names = [f"linux-headers-{triple}" for triple in SUPPORTED_TRIPLES if triple.endswith("-linux-musl")]
    document = json.loads((root / "sources.lock.json").read_text(encoding="utf-8"))
    locked = {item["name"]: item for item in document["inputs"]}
    missing = [name for name in names if name not in locked]
    if missing:
        raise UpdateError(f"sources.lock.json lacks {missing}")
    return [locked[name] for name in names]


def resolve_dependency_sources(root: Path, facts: SourceFacts) -> list[dict[str, object]]:
    entries: list[dict[str, object]] = []
    repositories = [(name, repo, commit) for name, repo, commit in DEPENDENCY_SOURCES]
    for name, repository, commit in repositories:
        url = f"https://github.com/{repository}/archive/{commit}.tar.gz"
        sha256, size = verified_archive_metadata(root, name, url)
        entries.append(input_entry(
            name, commit[:12], url, sha256, size, "dependency", None,
            repository=repository, commit=commit,
            purpose="Verified upstream dependency source archive for the pinned Bun build",
        ))
    musl_url = "https://distfiles.alpinelinux.org/distfiles/v3.24/musl-1.2.6.tar.gz"
    musl_sha256, musl_size = verified_archive_metadata(root, "musl", musl_url)
    entries.append(input_entry(
        "musl", "1.2.6", musl_url, musl_sha256, musl_size, "toolchain", None,
        license="MIT", purpose="musl 1.2.6 source for the controlled target C library headers",
    ))
    node_url = f"https://nodejs.org/dist/v{facts.nodejs_version}/node-v{facts.nodejs_version}-headers.tar.gz"
    sha256, size = verified_archive_metadata(root, "nodejs-headers", node_url)
    entries.append(input_entry(
        "nodejs-headers", facts.nodejs_version, node_url, sha256, size, "dependency", None,
        license="MIT", purpose="Node.js headers for Bun's pinned N-API compatibility surface",
    ))
    icu = read_icu_facts(facts.webkit_revision)
    icu_url = f"https://github.com/unicode-org/icu/releases/download/release-{icu.version}/icu4c-{icu.version}-sources.tgz"
    measured_sha256, icu_size = verified_archive_metadata(root, "icu4c", icu_url)
    if measured_sha256 != icu.sha256:
        raise UpdateError(f"ICU archive digest {measured_sha256} does not match WebKit-pinned {icu.sha256}")
    entries.append(input_entry(
        "icu4c", icu.version, icu_url, icu.sha256, icu_size, "dependency", None,
        license="Unicode-DFS-2016", purpose="ICU4C source selected by the pinned WebKit checkout for local JSC builds",
    ))
    return entries


def build_documents(
    root: Path,
    revision: str,
    branch: str,
    facts: SourceFacts,
    source_entry: dict[str, object],
) -> tuple[dict[str, object], dict[str, object], dict[str, object]]:
    bootstrap_entries, bootstrap_info = resolve_bootstrap()
    rust_entries, rust_info = resolve_rust(facts.rust_channel)
    kache_entries, kache_info = resolve_kache()
    ninja_entries, ninja_info = resolve_ninja(root)
    buildlib_entry = input_entry(
        "laputa-buildlib", BUILDLIB_VERSION, BUILDLIB_URL, BUILDLIB_SHA256, BUILDLIB_SIZE, "build-tool",
        license="Apache-2.0", purpose="Shared lock, download, target and release helpers",
    )
    dependency_entries = [*resolve_dependency_sources(root, facts), *locked_linux_headers(root)]
    inputs = [source_entry, buildlib_entry, *bootstrap_entries, *rust_entries, *kache_entries, *ninja_entries, *dependency_entries]
    inputs.sort(key=lambda item: str(item["name"]))
    sources = {"schema_version": 1, "inputs": inputs}
    bootstrap = {
        "schema_version": 1,
        "upstream": {
            "repository": BUN_REPOSITORY,
            "default_branch": branch,
            "revision": revision,
            "version": facts.version,
            "distribution_version": f"{facts.version}-dev.{revision[:8]}",
            "webkit_revision": facts.webkit_revision,
            "nodejs_version": facts.nodejs_version,
        },
        "bootstrap": bootstrap_info,
        "rust": rust_info,
        "producers": {
            "gluon": {"tag": GLUON_TAG},
            "llvm": {"tag": LLVM_TAG, "version": "23.1.5"},
            "kache": kache_info,
            "ninja_oracle": ninja_info,
        },
    }
    return sources, bootstrap, tool_document()


def update(root: Path) -> list[str]:
    branch, revision = resolve_head()
    source_url = f"https://github.com/{BUN_REPOSITORY}/archive/{revision}.tar.gz"
    archive, sha256, size = cached_source(root, revision, source_url)
    facts = read_source_facts(archive)
    source_entry = input_entry(
        "bun", facts.version, source_url, sha256, size, "source", None,
        revision=revision, license="MIT", purpose="Bun upstream source archive at the immutable candidate commit",
    )
    sources, bootstrap, tools_document = build_documents(root, revision, branch, facts, source_entry)
    changed: list[str] = []
    for name, document in (
        ("sources.lock.json", sources),
        ("bootstrap.lock.json", bootstrap),
        (".github/tools.lock.json", tools_document),
    ):
        path = root / name
        if write_json_if_changed(path, document):
            changed.append(name)
    return changed
