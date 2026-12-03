from __future__ import annotations

import json
import os
import tempfile
import urllib.parse
from pathlib import Path
from typing import Any

from buildlib import hashing, locks, targets

SCHEMA_VERSION = 1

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
TARGETED_ROLES = {"bootstrap", "oracle", "tool", "toolchain"}


class InputContractError(Exception):
    pass


def input_filename(url: str) -> str:
    name = urllib.parse.unquote(urllib.parse.urlsplit(url).path.rsplit("/", 1)[-1])
    if not name or name in {".", ".."} or "/" in name or "\\" in name:
        raise InputContractError(f"URL has no safe file name: {url}")
    return name


def expected_asset_name(name: str, triple: str) -> str | None:
    if name == f"bun-bootstrap-{triple}":
        return BOOTSTRAP_ASSETS[triple]
    if name == f"ninja-oracle-{triple}":
        return NINJA_ASSETS[triple]
    if name == f"linux-headers-{triple}":
        return "linux-headers-7.2.1-r0.apk"
    if name in {f"kache-{triple}", f"kache-engine-{triple}"}:
        product = "kache-engine" if name.startswith("kache-engine-") else "kache"
        suffix = "-static" if triple.endswith("linux-musl") else ""
        return f"{product}-{triple}{suffix}.tar.xz"
    for package in ("cargo", "rustc", "rust-std"):
        if name == f"rust-{package.removeprefix('rust-')}-{triple}":
            return f"{package}-nightly-{triple}.tar.xz"
    return None


def validate_input_contract(item: locks.Input) -> None:
    if item.target is not None and item.target not in targets.TARGETS:
        raise InputContractError(f"{item.name}: unsupported target {item.target!r}")
    if item.role in TARGETED_ROLES and item.target is None and item.name not in {"rust-src", "musl"}:
        raise InputContractError(f"{item.name}: {item.role} input needs a target")
    if item.target is None:
        return
    actual = input_filename(item.url)
    expected = expected_asset_name(item.name, item.target)
    if expected is None:
        raise InputContractError(f"{item.name}: no architecture contract for target-specific input")
    if actual != expected:
        raise InputContractError(
            f"{item.name}: architecture mismatch for {item.target}: asset {actual!r}, expected {expected!r}"
        )
    if item.name == f"linux-headers-{item.target}":
        machine = "aarch64" if item.target.startswith("aarch64-") else "x86_64"
        if f"/{machine}/" not in urllib.parse.urlsplit(item.url).path:
            raise InputContractError(f"{item.name}: URL is not the Alpine {machine} package")


def validate_sources(path: Path) -> locks.SourcesLock:
    lock = locks.load_sources(path)
    for item in lock.inputs:
        validate_input_contract(item)
    return lock


def canonical_json(data: dict[str, Any]) -> bytes:
    return (json.dumps(data, indent=2, sort_keys=True) + "\n").encode("utf-8")


def write_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = canonical_json(data)
    descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".part", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def write_json_if_changed(path: Path, data: dict[str, Any]) -> bool:
    payload = canonical_json(data)
    try:
        if path.read_bytes() == payload:
            return False
    except FileNotFoundError:
        pass
    write_json_atomic(path, data)
    return True


def lock_digest(path: Path) -> str:
    return hashing.sha256_file(path)
