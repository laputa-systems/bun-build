"""Executable inventory of the pinned Bun build's inputs and host-tool assumptions."""

from __future__ import annotations

import hashlib
import json
import re
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any


class InventoryError(Exception):
    pass


@dataclass(frozen=True)
class NativeDependency:
    name: str
    repository: str
    commit: str
    build: str
    patches: tuple[str, ...] = ()


NATIVE_DEPENDENCIES = (
    NativeDependency("boringssl", "oven-sh/boringssl", "fe703e9faa3bfd22b04eb192066856557b7e015c", "direct"),
    NativeDependency(
        "highway",
        "google/highway",
        "2607d3b5b0113992fe84d3848859eae13b3b52c1",
        "direct",
        ("patches/highway/silence-warnings.patch", "patches/highway/sve2-requires-sve.patch"),
    ),
    NativeDependency("lolhtml", "oven-sh/lol-html", "725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e", "rust-path"),
    NativeDependency(
        "lsqpack",
        "litespeedtech/ls-qpack",
        "91567706c41c0d97ab8dc576873ecd472d7869fa",
        "header-and-lsquic",
        ("patches/lsqpack/bss-huff-tables.patch", "patches/lsqpack/decode-room-for-bytes-in-hand.patch"),
    ),
    NativeDependency(
        "lsquic",
        "litespeedtech/lsquic",
        "f52c00172e04f9b889ab9e28d21e5d1805133cfb",
        "direct",
        (
            "patches/lsquic/versions-to-string.patch",
            "patches/lsquic/allow-no-sni.patch",
            "patches/lsquic/skip-priority-walk.patch",
            "patches/lsquic/hash-nested-iter.patch",
            "patches/lsquic/abort-error-tickable.patch",
            "patches/lsquic/disable-gquic.patch",
            "patches/lsquic/requeue-unsent-coalesced.patch",
            "patches/lsquic/node-quic-accessors.patch",
            "patches/lsquic/coalesce-batch-drop.patch",
            "patches/lsquic/connection-close-pns.patch",
            "patches/lsquic/goaway-accept-uni-streams.patch",
            "patches/lsquic/prq-free-returned-conns.patch",
            "patches/lsquic/goaway-stream-id.patch",
            "patches/lsquic/goaway-first-rejected-id.patch",
            "patches/lsquic/initial-token-length.patch",
            "patches/lsquic/large-header-block.patch",
            "patches/lsquic/http1x-lsxpack-include.patch",
        ),
    ),
    NativeDependency("mimalloc", "oven-sh/mimalloc", "5945551d9ea1e3c83dbf5b198b00a3ec51aee395", "direct"),
    NativeDependency(
        "rust-argon2",
        "sru-systems/rust-argon2",
        "ed81866f163f0c7026aa6fd8388adf37242eb32a",
        "rust-path",
        ("patches/rust-argon2/legacy-low-memory.patch", "patches/rust-argon2/fallible-memory.patch"),
    ),
    NativeDependency("tinycc", "oven-sh/tinycc", "05f0fafaa3be31e31d7b4b5c17dc60f62c991171", "direct", ("patches/tinycc/tcc.h.patch",)),
)

PACKAGE_LOCK_EXPECTATIONS: dict[str, dict[str, object]] = {
    "bun.lock": {"entries": 43, "integrity": 42, "unpinned_workspace_entries": ["bun-types"]},
    "packages/bun-error/bun.lock": {"entries": 1, "integrity": 1, "unpinned_workspace_entries": []},
    "src/node-fallbacks/bun.lock": {"entries": 111, "integrity": 111, "unpinned_workspace_entries": []},
}

CARGO_EXPECTATIONS = {"packages": 326, "registry": 179, "git": 0, "path": 147, "checksummed_registry": 179}
ICU_EXPECTATION = {"version": "79.1", "sha256": "06fa63ecb521048f8082f12ad988f6b678d90cbd88aafce24cbc94902b191d99"}

CONTROLLED_TOOLS = (
    "bun-bootstrap",
    "cargo",
    "clang",
    "clang++",
    "cmake",
    "git",
    "gluon",
    "kache",
    "ld.lld",
    "llvm-ar",
    "llvm-nm",
    "llvm-objdump",
    "llvm-readobj",
    "llvm-strip",
    "rustc",
)
HOST_CONTRACT_TOOLS = (
    {"name": "git-remote-https", "use": "HTTPS transport for the pinned WebKit source", "pin_state": "host-contract"},
    {"name": "python3", "use": "WebKit unified-source and JavaScriptCore generator scripts", "pin_state": "host-contract"},
    {"name": "ruby", "use": "WebKit offlineasm, bytecode, Air opcode and preference generators", "pin_state": "host-contract"},
    {"name": "perl", "use": "JavaScriptCore create_hash_table LUT generation", "pin_state": "host-contract"},
    {"name": "bash", "use": "ICU source-build helper when Linux ICU is built locally", "pin_state": "host-contract"},
    {"name": "make", "use": "ICU's own configure-generated makefiles", "pin_state": "host-contract"},
    {"name": "patch", "use": "ICU's WebKit patch application", "pin_state": "host-contract"},
    {"name": "tar", "use": "source archive extraction and ICU extraction", "pin_state": "host-contract"},
    {"name": "sha256sum", "use": "ICU archive verification in the upstream helper", "pin_state": "host-contract"},
)
OPTIONAL_OR_UNSUPPORTED_TOOLS = (
    {"name": "nasm", "use": "BoringSSL win-x64 assembly only", "supported_target_need": False},
    {"name": "npm", "use": "alternative package-manager mode; production uses bun", "supported_target_need": False},
    {"name": "pkg-config", "use": "CI image provisioning, not a generated Bun build edge", "supported_target_need": False},
)


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_bun_lock(path: Path) -> dict[str, Any]:
    text = path.read_text(encoding="utf-8")
    # The pinned lockfiles are JSON with trailing commas. Remove a comma only
    # when the closing bracket/brace follows whitespace; string contents are
    # unaffected because a quote cannot be the closing bracket token.
    try:
        return json.loads(re.sub(r",\s*([}\]])", r"\1", text))
    except json.JSONDecodeError as error:
        raise InventoryError(f"cannot parse {path}: {error}") from error


def _expect(condition: bool, message: str) -> None:
    if not condition:
        raise InventoryError(message)


def _validate_native_dependencies(source: Path) -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    for dep in NATIVE_DEPENDENCIES:
        script = source / "scripts" / "build" / "deps" / f"{dep.name}.ts"
        if dep.name == "rust-argon2":
            script = source / "scripts" / "build" / "deps" / "rust-argon2.ts"
        _expect(script.is_file(), f"missing dependency definition {script}")
        text = script.read_text(encoding="utf-8")
        _expect(dep.commit in text, f"{dep.name} commit is not in {script}")
        _expect(dep.repository in text, f"{dep.name} repository is not in {script}")
        for patch in dep.patches:
            _expect(patch in text, f"{dep.name} patch {patch} is not in {script}")
            _expect((source / patch).is_file(), f"missing patch file {source / patch}")
        result.append({
            "name": dep.name,
            "repository": dep.repository,
            "commit": dep.commit,
            "build": dep.build,
            "patches": list(dep.patches),
        })
    return result


def _cargo_facts(source: Path) -> dict[str, Any]:
    path = source / "Cargo.lock"
    document = tomllib.loads(path.read_text(encoding="utf-8"))
    packages = document["package"]
    registry = [item for item in packages if str(item.get("source", "")).startswith("registry+")]
    git = [item for item in packages if str(item.get("source", "")).startswith("git+")]
    local = [item for item in packages if "source" not in item]
    facts = {
        "lockfile": "Cargo.lock",
        "sha256": _sha256(path),
        "packages": len(packages),
        "registry": len(registry),
        "git": len(git),
        "path": len(local),
        "checksummed_registry": sum("checksum" in item for item in registry),
    }
    _expect(facts == {**facts, **CARGO_EXPECTATIONS} and all(facts[key] == value for key, value in CARGO_EXPECTATIONS.items()), f"Cargo inventory changed: {facts}")
    return facts


def _package_facts(source: Path) -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    for relative, expected in PACKAGE_LOCK_EXPECTATIONS.items():
        path = source / relative
        document = parse_bun_lock(path)
        packages = document["packages"]
        without_integrity = sorted(name for name, entry in packages.items() if not (len(entry) > 3 and entry[3]))
        facts = {
            "lockfile": relative,
            "sha256": _sha256(path),
            "entries": len(packages),
            "integrity": len(packages) - len(without_integrity),
            "unpinned_workspace_entries": without_integrity,
        }
        _expect(facts == {**facts, **expected} and all(facts[key] == value for key, value in expected.items()), f"bun package inventory changed for {relative}: {facts}")
        result.append(facts)
    return result


def _generator_facts(source: Path) -> dict[str, Any]:
    webkit_script = source / "scripts" / "build" / "deps" / "webkit.ts"
    text = webkit_script.read_text(encoding="utf-8")
    counts = {
        "perl_mentions": len(re.findall(r"(?:\[\s*|\b)perl\b", text)),
        "ruby_mentions": len(re.findall(r"(?:\[\s*|\b)ruby\b", text)),
        "python_mentions": len(re.findall(r"(?:\[\s*|\b)python\b", text)),
    }
    _expect(counts["perl_mentions"] >= 2, "WebKit inventory lost perl generator use")
    _expect(counts["ruby_mentions"] >= 5, "WebKit inventory lost ruby generator use")
    _expect(counts["python_mentions"] >= 10, "WebKit inventory lost python generator use")
    configure = (source / "scripts" / "build" / "configure.ts").read_text(encoding="utf-8")
    _expect('findSystemTool("perl")' in configure, "configure no longer validates perl")
    return {
        **counts,
        "python_executable": "python3 on Unix hosts",
        "scripts_are_pinned_by_source_commit": True,
        "interpreters_are_host_contracts_not_owned_inputs": True,
    }


def inspect_source(source: Path) -> dict[str, Any]:
    if not source.is_dir():
        raise InventoryError(f"Bun source tree is missing: {source}")
    cargo_toml = source / "Cargo.toml"
    workspace = cargo_toml.read_text(encoding="utf-8")
    _expect('rust-argon2 = { path = "vendor/rust-argon2" }' in workspace, "rust-argon2 is not a Cargo path dependency")
    _expect('lol_html = { path = "vendor/lolhtml" }' in workspace, "lol_html is not a Cargo path dependency")
    sqlite = source / "src" / "jsc" / "bindings" / "sqlite" / "sqlite3.c"
    _expect(sqlite.is_file(), f"missing in-tree sqlite amalgamation: {sqlite}")
    return {
        "schema_version": 1,
        "native_dependencies": _validate_native_dependencies(source),
        "in_tree_dependencies": [{"name": "sqlite", "path": "src/jsc/bindings/sqlite/sqlite3.c", "sha256": _sha256(sqlite)}],
        "cargo": _cargo_facts(source),
        "bun_packages": _package_facts(source),
        "webkit_icu": dict(ICU_EXPECTATION),
        "generator_evidence": _generator_facts(source),
        "controlled_tools": list(CONTROLLED_TOOLS),
        "host_contract_tools": list(HOST_CONTRACT_TOOLS),
        "optional_or_unsupported_tools": list(OPTIONAL_OR_UNSUPPORTED_TOOLS),
    }
