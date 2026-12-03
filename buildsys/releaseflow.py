"""Candidate identity, release ref gating, and exact release asset assembly."""

from __future__ import annotations

import hashlib
import json
import shutil
from pathlib import Path

from buildlib import hashing, release

from buildsys import product

CANDIDATE_FILES = ("sources.lock.json", "bootstrap.lock.json", ".github/tools.lock.json", "uv.lock", "bootstrap/python.lock")
CANDIDATE_TREES = ("patches",)
SHARED_MANIFEST_FIELDS = ("product", "version", "source_revision", "sources_lock_sha256")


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
    release.write_sha256sums(destination)
    check_release(destination, triples)
    return destination


def check_release(directory: Path, triples: list[str]) -> dict[str, dict[str, object]]:
    try:
        release.verify_sha256sums(directory)
    except release.ReleaseError as error:
        raise ReleaseFlowError(str(error)) from error
    manifests = {triple: check_archive(directory, triple)[2] for triple in triples}
    check_shared_identity(manifests)
    return manifests
