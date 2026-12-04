"""Candidate identity, release ref gating, and exact release asset assembly."""

from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
from pathlib import Path

from buildlib import hashing, locks, release, tools

from buildsys import fetch, product

CANDIDATE_FILES = ("sources.lock.json", "bootstrap.lock.json", ".github/tools.lock.json", "uv.lock", "bootstrap/python.lock")
CANDIDATE_TREES = ("patches",)
SHARED_MANIFEST_FIELDS = ("product", "version", "source_revision", "sources_lock_sha256", "candidate_identity", "build_repository_revision", "patches")


class ReleaseFlowError(Exception):
    pass


def candidate_inputs(root: Path) -> list[Path]:
    paths = [root / name for name in CANDIDATE_FILES]
    for tree in CANDIDATE_TREES:
        paths.extend(sorted(path for path in (root / tree).rglob("*") if path.is_file()))
    missing = [str(path) for path in paths if not path.is_file()]
    if missing:
        raise ReleaseFlowError(f"candidate inputs are missing: {missing}")
    return paths


def candidate_identity(root: Path) -> str:
    digest = hashlib.sha256()
    for path in candidate_inputs(root):
        digest.update(f"{path.relative_to(root).as_posix()}\0{hashing.sha256_file(path)}\n".encode())
    return digest.hexdigest()


def provenance(root: Path, triple: str) -> dict[str, release.JSONInput]:
    result = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, text=True, capture_output=True, check=False)
    revision = result.stdout.strip()
    if result.returncode != 0 or len(revision) != 40:
        raise ReleaseFlowError("cannot determine build repository revision")
    try:
        source_lock = locks.load_sources(root / "sources.lock.json")
        tool_lock = tools.load_lock(root / ".github" / "tools.lock.json")
        owned_tools: dict[str, release.JSONInput] = {}
        for name, entry in sorted(tool_lock.entries.items()):
            asset = entry.asset_for(triple)
            owned_tools[name] = {
                "repository": entry.repository, "tag": entry.tag, "product": entry.product,
                "version": entry.version,
                "asset": {"name": asset.name, "sha256": asset.sha256, "size": asset.size},
            }
    except (locks.LockError, tools.ToolError) as error:
        raise ReleaseFlowError(str(error)) from error
    inputs: list[release.JSONInput] = [
        {"name": item.name, "version": item.version, "sha256": item.sha256,
         "size": item.size, "target": item.target, "role": item.role, "url": item.url}
        for item in fetch.applicable_inputs(source_lock.inputs, triple)
    ]
    patches: dict[str, release.JSONInput] = {
        path.relative_to(root).as_posix(): hashing.sha256_file(path)
        for path in candidate_inputs(root) if path.is_relative_to(root / "patches")
    }
    try:
        facts = product.upstream_facts(root)
    except product.ProductError as error:
        raise ReleaseFlowError(str(error)) from error
    return {
        "upstream_revision": facts["revision"],
        "webkit_revision": facts["webkit_revision"],
        "candidate_identity": candidate_identity(root),
        "build_repository_revision": revision,
        "patches": patches,
        "toolchain": {"owned_tools": owned_tools, "inputs": inputs},
    }


def check_provenance(root: Path, triple: str, manifest: dict[str, object]) -> None:
    expected_fields = provenance(root, triple)
    facts = product.upstream_facts(root)
    expected_fields.update({
        "product": product.PRODUCT, "version": facts["version"],
        "source_revision": facts["revision"],
        "sources_lock_sha256": hashing.sha256_file(root / "sources.lock.json"),
    })
    for field, expected in expected_fields.items():
        if manifest.get(field) != expected:
            raise ReleaseFlowError(f"{triple} manifest does not match checkout {field}")


def check_release_ref(event: str, ref: str, default_branch: str) -> None:
    if not default_branch:
        raise ReleaseFlowError("the repository default branch is unknown")
    if event != "workflow_dispatch" or ref != f"refs/heads/{default_branch}":
        raise ReleaseFlowError(f"release rejected: expected workflow_dispatch on refs/heads/{default_branch}, got {event} on {ref}")


def read_manifest(path: Path) -> dict[str, object]:
    try:
        manifest: object = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ReleaseFlowError(f"invalid manifest {path}: {error}") from error
    if not isinstance(manifest, dict):
        raise ReleaseFlowError(f"invalid manifest {path}: expected an object")
    return manifest


def check_archive(directory: Path, triple: str) -> tuple[Path, Path, dict[str, object]]:
    manifests = sorted(directory.glob(f"{product.PRODUCT}-*-{triple}.manifest.json"))
    if len(manifests) != 1:
        raise ReleaseFlowError(f"expected one {triple} manifest in {directory}, found {len(manifests)}")
    manifest_path = manifests[0]
    manifest = read_manifest(manifest_path)
    if manifest.get("target") != triple:
        raise ReleaseFlowError(f"{manifest_path.name} is not for target {triple}")
    archive_name = manifest.get("archive")
    if not isinstance(archive_name, str) or "/" in archive_name:
        raise ReleaseFlowError(f"{manifest_path.name} names no archive")
    archive = directory / archive_name
    if not archive.is_file() or archive.is_symlink():
        raise ReleaseFlowError(f"missing archive {archive}")
    if manifest.get("sha256") != hashing.sha256_file(archive):
        raise ReleaseFlowError(f"{archive.name} does not match its manifest SHA-256")
    if manifest.get("size") != archive.stat().st_size:
        raise ReleaseFlowError(f"{archive.name} does not match its manifest size")
    return archive, manifest_path, manifest


def check_shared_identity(manifests: dict[str, dict[str, object]]) -> None:
    for field in SHARED_MANIFEST_FIELDS:
        values = {triple: manifest.get(field) for triple, manifest in manifests.items()}
        if len(set(map(repr, values.values()))) != 1:
            raise ReleaseFlowError(f"targets disagree on {field}: {values}")


def assemble(root: Path, triples: list[str]) -> Path:
    if not triples:
        raise ReleaseFlowError("no targets to assemble")
    destination = root / "dist" / product.RELEASE_DIRNAME
    if destination.is_symlink() or (destination.exists() and not destination.is_dir()):
        raise ReleaseFlowError(f"refusing to replace {destination}")
    if destination.exists():
        shutil.rmtree(destination)
    destination.mkdir(parents=True)
    manifests: dict[str, dict[str, object]] = {}
    for triple in triples:
        archive, manifest_path, manifest = check_archive(root / "dist" / triple, triple)
        shutil.copyfile(archive, destination / archive.name)
        shutil.copyfile(manifest_path, destination / manifest_path.name)
        manifests[triple] = manifest
    check_shared_identity(manifests)
    for triple, manifest in manifests.items():
        check_provenance(root, triple, manifest)
    release.write_sha256sums(destination)
    check_release(root, destination, triples)
    return destination


def check_release(root: Path, directory: Path, triples: list[str]) -> dict[str, dict[str, object]]:
    try:
        release.verify_sha256sums(directory)
    except release.ReleaseError as error:
        raise ReleaseFlowError(str(error)) from error
    manifests = {triple: check_archive(directory, triple)[2] for triple in triples}
    check_shared_identity(manifests)
    for triple, manifest in manifests.items():
        check_provenance(root, triple, manifest)
    return manifests
