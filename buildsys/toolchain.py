"""Verified toolchain preparation and native doctor probes."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import shutil
import stat
import subprocess
import tarfile
import zipfile
from pathlib import Path
from typing import Any

from buildlib import elf, tools

from buildsys import cpufloor, fetch
from buildsys.inventory import ICU_EXPECTATION, inspect_source
from buildsys.lockmodel import write_json_atomic


class ToolchainError(Exception):
    pass


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _run(argv: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    try:
        result = subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, check=False)
    except OSError as error:
        raise ToolchainError(f"cannot execute {argv[0]}: {error}") from error
    if result.returncode != 0:
        command = " ".join(argv)
        raise ToolchainError(f"command failed ({result.returncode}): {command}\n{result.stdout}{result.stderr}")
    return result


def _output(argv: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None) -> str:
    return _run(argv, cwd=cwd, env=env).stdout.strip()


def _replace_tree(source: Path, destination: Path) -> None:
    temporary = destination.parent / f".{destination.name}.{os.getpid()}.tmp"
    shutil.rmtree(temporary, ignore_errors=True)
    if temporary.exists() or temporary.is_symlink():
        raise ToolchainError(f"unsafe temporary tree remains: {temporary}")
    temporary.mkdir(parents=True)
    for child in source.iterdir():
        shutil.move(str(child), temporary / child.name)
    shutil.rmtree(destination, ignore_errors=True)
    os.replace(temporary, destination)


def _merge_tree(source: Path, destination: Path) -> None:
    for directory, dirnames, filenames in os.walk(source):
        current = Path(directory)
        relative = current.relative_to(source)
        target_directory = destination / relative
        target_directory.mkdir(parents=True, exist_ok=True)
        for dirname in dirnames:
            (target_directory / dirname).mkdir(exist_ok=True)
        for filename in filenames:
            shutil.move(str(current / filename), target_directory / filename)


def extract_tar(archive: Path, destination: Path, *, strip_one: bool = True, merge: bool = False) -> None:
    staging = destination.parent / f".extract-{archive.name}.{os.getpid()}"
    shutil.rmtree(staging, ignore_errors=True)
    staging.mkdir(parents=True)
    try:
        with tarfile.open(archive, "r:*") as tar:
            tar.extractall(staging, filter="data")
        entries = list(staging.iterdir())
        payload = entries[0] if strip_one and len(entries) == 1 and entries[0].is_dir() else staging
        if merge:
            destination.mkdir(parents=True, exist_ok=True)
            _merge_tree(payload, destination)
        else:
            _replace_tree(payload, destination)
    except (tarfile.TarError, OSError, shutil.Error) as error:
        shutil.rmtree(staging, ignore_errors=True)
        raise ToolchainError(f"cannot extract {archive}: {error}") from error
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def extract_zip(archive: Path, destination: Path) -> None:
    staging = destination.parent / f".extract-{archive.name}.{os.getpid()}"
    shutil.rmtree(staging, ignore_errors=True)
    staging.mkdir(parents=True)
    try:
        with zipfile.ZipFile(archive) as zip_file:
            for member in zip_file.infolist():
                name = Path(member.filename)
                if name.is_absolute() or ".." in name.parts:
                    raise ToolchainError(f"unsafe zip member {member.filename!r} in {archive}")
            zip_file.extractall(staging)
        entries = list(staging.iterdir())
        payload = entries[0] if len(entries) == 1 and entries[0].is_dir() else staging
        _replace_tree(payload, destination)
    except (zipfile.BadZipFile, OSError, shutil.Error) as error:
        raise ToolchainError(f"cannot extract {archive}: {error}") from error
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def _input_paths(root: Path, triple: str) -> dict[str, Path]:
    ready = fetch.fetch_target(root, triple)
    records = ready["inputs"]
    assert isinstance(records, list)
    paths: dict[str, Path] = {}
    for record in records:
        assert isinstance(record, dict)
        paths[str(record["name"])] = root / str(record["path"])
    return paths


def _stamp(path: Path, identity: str) -> bool:
    stamp = path / ".buildsys-identity"
    return path.is_dir() and stamp.is_file() and stamp.read_text(encoding="utf-8") == identity + "\n"


def _write_stamp(path: Path, identity: str, extra: dict[str, Any] | None = None) -> None:
    (path / ".buildsys-identity").write_text(identity + "\n", encoding="utf-8")
    if extra is not None:
        write_json_atomic(path / ".buildsys-manifest.json", {"schema_version": 1, **extra})


def _prepare_tree(destination: Path, identity: str, populate) -> Path:
    if _stamp(destination, identity):
        return destination
    if destination.exists() or destination.is_symlink():
        if not destination.is_dir() or destination.is_symlink():
            raise ToolchainError(f"refusing to replace non-directory toolchain output: {destination}")
        shutil.rmtree(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    populate()
    if not destination.is_dir():
        raise ToolchainError(f"toolchain preparation did not create {destination}")
    _write_stamp(destination, identity)
    return destination


def prepare_rust(root: Path, triple: str, inputs: dict[str, Path]) -> Path:
    names = [f"rust-rustc-{triple}", f"rust-cargo-{triple}", f"rust-std-{triple}", "rust-src"]
    missing = [name for name in names if name not in inputs]
    if missing:
        raise ToolchainError(f"missing Rust inputs: {', '.join(missing)}")
    identity = "\n".join(f"{name}:{_sha256_file(inputs[name])}" for name in names)
    digest = hashlib.sha256(identity.encode()).hexdigest()[:16]
    destination = root / ".work" / "toolchain" / "rust" / triple / digest

    def populate() -> None:
        destination.mkdir(parents=True)
        for name in names:
            unpacked = destination.parent / f".component-{name}.{os.getpid()}"
            shutil.rmtree(unpacked, ignore_errors=True)
            extract_tar(inputs[name], unpacked)
            components = [child for child in unpacked.iterdir() if child.is_dir()]
            if len(components) != 1:
                raise ToolchainError(f"Rust component archive {name} does not have one payload directory")
            _merge_tree(components[0], destination)
            shutil.rmtree(unpacked, ignore_errors=True)
        for relative in ("bin/rustc", "bin/cargo", "lib/rustlib/src/rust/library/Cargo.lock"):
            if not (destination / relative).is_file():
                raise ToolchainError(f"merged Rust toolchain lacks {relative}")

    return _prepare_tree(destination, identity, populate)


def prepare_bootstrap_bun(root: Path, triple: str, inputs: dict[str, Path]) -> Path:
    name = f"bun-bootstrap-{triple}"
    archive = inputs.get(name)
    if archive is None:
        raise ToolchainError(f"missing bootstrap input {name}")
    identity = _sha256_file(archive)
    destination = root / ".work" / "toolchain" / "bun-bootstrap" / triple / identity[:16]

    def populate() -> None:
        extract_zip(archive, destination)
        if not (destination / "bun").is_file():
            raise ToolchainError(f"bootstrap archive has no bun executable at its root: {archive}")

    _prepare_tree(destination, identity, populate)
    executable = destination / "bun"
    executable.chmod(executable.stat().st_mode | stat.S_IXUSR)
    return executable


def prepare_ninja(root: Path, triple: str, inputs: dict[str, Path]) -> Path:
    name = f"ninja-oracle-{triple}"
    archive = inputs.get(name)
    if archive is None:
        raise ToolchainError(f"missing Ninja oracle input {name}")
    if triple.endswith("linux-musl"):
        return prepare_musl_ninja_oracle(root, triple, inputs)
    identity = _sha256_file(archive)
    destination = root / ".work" / "toolchain" / "ninja-oracle" / triple / identity[:16]

    def populate() -> None:
        extract_zip(archive, destination)
        if not (destination / "ninja").is_file():
            raise ToolchainError(f"Ninja archive has no ninja executable at its root: {archive}")

    _prepare_tree(destination, identity, populate)
    executable = destination / "ninja"
    executable.chmod(executable.stat().st_mode | stat.S_IXUSR)
    return executable


def prepare_musl_ninja_oracle(root: Path, triple: str, inputs: dict[str, Path]) -> Path:
    source_archive = inputs.get("ninja-src")
    if source_archive is None:
        raise ToolchainError("missing upstream Ninja source input ninja-src")
    llvm_bin = owned_tool_bin(root, "llvm", triple)
    cmake_bin = owned_tool_bin(root, "cmake", triple)
    sysroot = prepare_musl_sysroot(root, triple, inputs, llvm_bin)
    make = shutil.which("make")
    if make is None:
        raise ToolchainError("missing host build tool make for the musl Ninja oracle")
    compiler = llvm_bin / "clang"
    cxx = llvm_bin / "clang++"
    identity_parts = [
        f"source:{_sha256_file(source_archive)}",
        f"clang:{_output([str(compiler), '--version']).splitlines()[0]}",
        f"cmake:{_output([str(cmake_bin / 'cmake'), '--version']).splitlines()[0]}",
        f"sysroot:{sysroot.name}",
        f"triple:{triple}",
        f"cpu-floor:{' '.join(cpufloor.cflags(triple))}",
    ]
    identity = "\n".join(identity_parts)
    digest = hashlib.sha256(identity.encode()).hexdigest()[:16]
    destination = root / ".work" / "toolchain" / "ninja-oracle" / triple / f"musl-{digest}"

    def populate() -> None:
        source = destination / "source"
        build = destination / "build"
        destination.mkdir(parents=True)
        extract_tar(source_archive, source)
        target_flags = " ".join([f"--target={triple}", f"--sysroot={sysroot}", *cpufloor.cflags(triple)])
        configure = [
            str(cmake_bin / "cmake"),
            "-S", str(source),
            "-B", str(build),
            "-DCMAKE_BUILD_TYPE=Release",
            "-DBUILD_TESTING=OFF",
            f"-DCMAKE_C_COMPILER={compiler}",
            f"-DCMAKE_CXX_COMPILER={cxx}",
            f"-DCMAKE_C_FLAGS={target_flags}",
            f"-DCMAKE_CXX_FLAGS={target_flags}",
            f"-DCMAKE_EXE_LINKER_FLAGS={target_flags}",
            f"-DCMAKE_MAKE_PROGRAM={make}",
        ]
        env = dict(os.environ)
        env["PATH"] = f"{llvm_bin}:{cmake_bin}:{os.environ.get('PATH', '')}"
        _run(configure, env=env)
        _run([make, "-C", str(build), "-j2", "ninja"], env=env)
        built = build / "ninja"
        if not built.is_file():
            raise ToolchainError("CMake did not produce the musl Ninja oracle")
        shutil.copy2(built, destination / "ninja")
        version = _output([str(destination / "ninja"), "--version"])
        if version != "1.13.2":
            raise ToolchainError(f"musl Ninja oracle reported version {version!r}, expected '1.13.2'")
        interpreter = _elf_interpreter(str(llvm_bin / "llvm-readobj"), destination / "ninja")
        if interpreter != f"/lib/ld-musl-{'x86_64' if triple.startswith('x86_64-') else 'aarch64'}.so.1":
            raise ToolchainError(f"musl Ninja oracle has unexpected ELF interpreter {interpreter!r}")

    _prepare_tree(destination, identity, populate)
    executable = destination / "ninja"
    executable.chmod(executable.stat().st_mode | stat.S_IXUSR)
    return executable


def prepare_kache(root: Path, triple: str, inputs: dict[str, Path]) -> dict[str, Path]:
    result: dict[str, Path] = {}
    for product in ("kache", "kache-engine"):
        name = f"{product}-{triple}"
        archive = inputs.get(name)
        if archive is None:
            raise ToolchainError(f"missing cache input {name}")
        identity = _sha256_file(archive)
        destination = root / ".work" / "toolchain" / product / triple / identity[:16]

        def populate(archive: Path = archive, destination: Path = destination, product: str = product) -> None:
            extract_tar(archive, destination)
            executable = destination / product
            if not executable.is_file():
                files = [child for child in destination.iterdir() if child.is_file()]
                if len(files) == 1:
                    os.replace(files[0], executable)
            if not executable.is_file():
                raise ToolchainError(f"{product} archive has no executable payload: {archive}")

        _prepare_tree(destination, identity, populate)
        executable = destination / product
        executable.chmod(executable.stat().st_mode | stat.S_IXUSR)
        result[product] = executable
    combined_identity = "\n".join(f"{product}:{result[product]}" for product in sorted(result))
    combined_digest = hashlib.sha256(combined_identity.encode()).hexdigest()[:16]
    suite = root / ".work" / "toolchain" / "kache-suite" / triple / combined_digest

    def populate_suite() -> None:
        suite.mkdir(parents=True)
        for product, executable in result.items():
            target = suite / product
            shutil.copy2(executable, target)
            target.chmod(target.stat().st_mode | stat.S_IXUSR)

    _prepare_tree(suite, combined_identity, populate_suite)
    return {product: suite / product for product in result}


# Applied in order to the extracted Bun source; each is part of the prepared-source identity.
BUN_PATCHES = ("controlled-ninja.patch", "cpu-floor.patch")


def prepare_bun_source(root: Path, triple: str, inputs: dict[str, Path]) -> Path:
    archive = inputs.get("bun")
    if archive is None:
        raise ToolchainError("missing pinned Bun source archive")
    patches: list[tuple[Path, str]] = []
    for name in BUN_PATCHES:
        patch = root / "patches" / "bun" / name
        if not patch.is_file():
            raise ToolchainError(f"Bun patch is missing: {patch}")
        patches.append((patch, patch.read_text(encoding="utf-8").replace("\r\n", "\n")))
    identity = _sha256_file(archive) + "".join("\n" + hashlib.sha256(content.encode()).hexdigest() for _, content in patches)
    destination = root / ".work" / "src" / f"bun-{hashlib.sha256(identity.encode()).hexdigest()[:16]}"

    def populate() -> None:
        extract_tar(archive, destination)
        if not (destination / "scripts" / "build.ts").is_file():
            raise ToolchainError(f"extracted Bun source lacks scripts/build.ts: {destination}")
        git = owned_tool_bin(root, "git", triple) / "git"
        for patch, content in patches:
            result = subprocess.run(
                [str(git), "apply", "--no-index", "-p1", "-"],
                cwd=destination,
                input=content,
                text=True,
                capture_output=True,
                check=False,
            )
            if result.returncode != 0:
                raise ToolchainError(f"Bun patch failed: {patch}\n{result.stderr}")
        patched = destination / "scripts" / "build" / "ninja-release.ts"
        if "BUN_BUILD_NINJA" not in patched.read_text(encoding="utf-8"):
            raise ToolchainError("Bun executor-selection patch did not install BUN_BUILD_NINJA")
        cpu_flags = (destination / "scripts" / "build" / "flags.ts").read_text(encoding="utf-8")
        if '"-march=nehalem"' in cpu_flags or '"-march=x86-64-v3", "-madx", "-maes", "-mpclmul"' not in cpu_flags:
            raise ToolchainError("Bun CPU-floor patch did not replace the Nehalem x64 target")

    return _prepare_tree(destination, identity, populate)


DEP_PATCHES = {
    "highway": ["patches/highway/silence-warnings.patch", "patches/highway/sve2-requires-sve.patch"],
    "lsqpack": ["patches/lsqpack/bss-huff-tables.patch", "patches/lsqpack/decode-room-for-bytes-in-hand.patch"],
    "lsquic": [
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
    ],
    "rust-argon2": ["patches/rust-argon2/legacy-low-memory.patch", "patches/rust-argon2/fallible-memory.patch"],
    "tinycc": ["patches/tinycc/tcc.h.patch"],
}


def vendored_source_identity(commit: str, patch_contents: list[str]) -> str:
    digest = hashlib.sha256()
    digest.update(commit.encode())
    for content in patch_contents:
        digest.update(b"\0")
        digest.update(content.replace("\r\n", "\n").encode())
    return digest.hexdigest()[:16]


def prepare_vendored_sources(root: Path, triple: str, source: Path) -> dict[str, Path]:
    try:
        document = json.loads((root / "sources.lock.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ToolchainError(f"cannot read sources.lock.json: {error}") from error
    git = owned_tool_bin(root, "git", triple) / "git"
    prepared: dict[str, Path] = {}
    for item in document.get("inputs", []):
        name = item.get("name", "")
        if not name.startswith("dep-"):
            continue
        dep = name.removeprefix("dep-")
        archive = root / ".work" / "downloads" / item["sha256"] / Path(item["url"]).name
        if not archive.is_file():
            raise ToolchainError(f"verified dependency archive is missing: {archive}")
        patch_paths = [source / patch for patch in DEP_PATCHES.get(dep, [])]
        patch_contents: list[str] = []
        for patch in patch_paths:
            if not patch.is_file():
                raise ToolchainError(f"dependency patch is missing: {patch}")
            patch_contents.append(patch.read_text(encoding="utf-8"))
        commit = item.get("revision") or Path(item["url"]).name.removesuffix(".tar.gz")
        identity = vendored_source_identity(commit, patch_contents)
        destination = source / "vendor" / dep
        reference = destination / ".ref"
        if reference.is_file() and reference.read_text(encoding="utf-8").strip() == identity:
            prepared[dep] = destination
            continue
        if destination.exists() or destination.is_symlink():
            if not destination.is_dir() or destination.is_symlink():
                raise ToolchainError(f"refusing to replace non-directory vendored source: {destination}")
            shutil.rmtree(destination)
        extract_tar(archive, destination)
        for patch, content in zip(patch_paths, patch_contents, strict=True):
            result = subprocess.run(
                [str(git), "apply", "--ignore-whitespace", "--ignore-space-change", "--no-index", "-"],
                cwd=destination,
                input=content.replace("\r\n", "\n"),
                text=True,
                capture_output=True,
                check=False,
            )
            if result.returncode != 0:
                raise ToolchainError(f"patch failed for {dep}: {patch}\n{result.stderr}")
        reference.write_text(identity + "\n", encoding="utf-8")
        prepared[dep] = destination
    return prepared


def prepare_cargo_registry(root: Path, triple: str, rust: Path, source: Path) -> Path:
    cargo_home = root / ".work" / "cargo-home" / triple
    cargo_home.mkdir(parents=True, exist_ok=True)
    lockfiles = [source / "Cargo.lock", rust / "lib" / "rustlib" / "src" / "rust" / "library" / "Cargo.lock"]
    for lockfile in lockfiles:
        if not lockfile.is_file():
            raise ToolchainError(f"missing Cargo lockfile: {lockfile}")
    identity = "\n".join(f"{path}:{_sha256_file(path)}" for path in lockfiles)
    stamp = cargo_home / ".buildsys-fetch-complete"
    if stamp.is_file() and stamp.read_text(encoding="utf-8") == identity + "\n":
        return cargo_home
    cargo = rust / "bin" / "cargo"
    env = dict(os.environ)
    env.update({
        "CARGO_HOME": str(cargo_home),
        "RUSTC": str(rust / "bin" / "rustc"),
        "PATH": f"{rust / 'bin'}:{os.environ.get('PATH', '')}",
    })
    for manifest in (source / "Cargo.toml", rust / "lib" / "rustlib" / "src" / "rust" / "library" / "Cargo.toml"):
        _run([str(cargo), "fetch", "--locked", "--manifest-path", str(manifest)], env=env)
    stamp.write_text(identity + "\n", encoding="utf-8")
    return cargo_home


def prepare_bun_packages(root: Path, triple: str, bun: Path, source: Path) -> Path:
    cache = root / ".work" / "bun-install-cache" / triple
    cache.mkdir(parents=True, exist_ok=True)
    package_dirs = [source, source / "packages" / "bun-error", source / "src" / "node-fallbacks"]
    lockfiles = [directory / "bun.lock" for directory in package_dirs]
    for directory, lockfile in zip(package_dirs, lockfiles, strict=True):
        if not (directory / "package.json").is_file() or not lockfile.is_file():
            raise ToolchainError(f"missing package.json or bun.lock in {directory}")
    identity = "\n".join(f"{path}:{_sha256_file(path)}" for path in lockfiles) + f"\nbootstrap:{_sha256_file(bun)}"
    stamp = cache / ".buildsys-install-complete"
    sentinels = (
        source / "node_modules" / ".bin" / "esbuild",
        source / "packages" / "bun-error" / "node_modules" / "preact",
        source / "src" / "node-fallbacks" / "node_modules" / "assert",
    )
    if stamp.is_file() and stamp.read_text(encoding="utf-8") == identity + "\n" and all(path.exists() for path in sentinels):
        return cache
    env = dict(os.environ)
    env["BUN_INSTALL_CACHE_DIR"] = str(cache)
    for directory in package_dirs:
        _run([str(bun), "install", "--frozen-lockfile", "--cache-dir", str(cache)], cwd=directory, env=env)
    missing = [str(path) for path in sentinels if not path.exists()]
    if missing:
        raise ToolchainError(f"bun install did not materialize expected package outputs: {', '.join(missing)}")
    stamp.write_text(identity + "\n", encoding="utf-8")
    return cache


def prepare_language_inputs(root: Path, triple: str) -> dict[str, Path]:
    inputs = _input_paths(root, triple)
    rust = prepare_rust(root, triple, inputs)
    bun = prepare_bootstrap_bun(root, triple, inputs)
    source = prepare_bun_source(root, triple, inputs)
    vendored = prepare_vendored_sources(root, triple, source)
    inventory_document = inspect_source(source)
    write_json_atomic(root / ".work" / "inputs" / triple / "inventory.json", inventory_document)
    cargo_home = prepare_cargo_registry(root, triple, rust, source)
    bun_cache = prepare_bun_packages(root, triple, bun, source)
    return {
        "rust": rust,
        "bootstrap_bun": bun,
        "source": source,
        "cargo_home": cargo_home,
        "inventory": root / ".work" / "inputs" / triple / "inventory.json",
        "bun_install_cache": bun_cache,
        **{f"vendor/{name}": path for name, path in vendored.items()},
    }


def owned_tool_bin(root: Path, tool: str, triple: str) -> Path:
    lock = tools.load_lock(root / ".github" / "tools.lock.json")
    try:
        return tools.install(lock, tool, root / ".work" / "tools", target=triple)
    except (tools.ToolError, OSError) as error:
        raise ToolchainError(f"{tool}: {error}") from error


def musl_machine(triple: str) -> str:
    if triple.startswith("x86_64-"):
        return "x86_64"
    if triple.startswith("aarch64-"):
        return "aarch64"
    raise ToolchainError(f"no musl machine for {triple}")



def install_linux_headers(archive: Path, sysroot: Path) -> None:
    staging = sysroot.parent / f".linux-headers-{os.getpid()}"
    shutil.rmtree(staging, ignore_errors=True)
    try:
        extract_tar(archive, staging, strip_one=False)
        include = staging / "usr" / "include"
        if not (include / "linux" / "fs.h").is_file():
            raise ToolchainError(f"Linux headers archive lacks usr/include/linux/fs.h: {archive}")
        shutil.copytree(include, sysroot / "usr" / "include", dirs_exist_ok=True, symlinks=True)
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def prepare_musl_sysroot(root: Path, triple: str, inputs: dict[str, Path], llvm_bin: Path) -> Path:
    archive = inputs.get("musl")
    if archive is None:
        raise ToolchainError("missing musl source input")
    linux_headers = inputs.get(f"linux-headers-{triple}")
    if linux_headers is None:
        raise ToolchainError(f"missing Linux kernel headers input linux-headers-{triple}")
    llvm_root = llvm_bin.parent
    floor = cpufloor.cflags(triple)
    identity = "\n".join((triple, _sha256_file(archive), _sha256_file(linux_headers), str(llvm_root), " ".join(floor), "shared-musl-v4"))
    digest = hashlib.sha256(identity.encode()).hexdigest()[:16]
    destination = root / ".work" / "sysroot" / triple / digest
    source = root / ".work" / "sysroot" / triple / f"musl-source-{digest}"

    def populate_source() -> None:
        extract_tar(archive, source)
        if not (source / "configure").is_file():
            raise ToolchainError("musl source archive lacks configure")

    _prepare_tree(source, _sha256_file(archive), populate_source)

    def populate() -> None:
        build = source.parent / f"build-{digest}"
        shutil.rmtree(build, ignore_errors=True)
        build.mkdir(parents=True)
        machine = musl_machine(triple)
        compiler = llvm_bin / "clang"
        builtins = list((llvm_root / "lib" / "clang").glob(f"*/lib/linux/libclang_rt.builtins-{machine}.a"))
        if len(builtins) != 1:
            raise ToolchainError(f"owned LLVM does not have exactly one compiler-rt builtins archive for {machine}")
        env = dict(os.environ)
        env.update({
            "CC": f"{compiler} --target={triple}",
            "AR": str(llvm_bin / "llvm-ar"),
            "RANLIB": str(llvm_bin / "llvm-ranlib"),
            "LIBCC": str(builtins[0]),
            "CFLAGS": " ".join(floor),
        })
        _run([str(source / "configure"), f"--target={machine}", "--prefix=/usr", "--disable-wrapper"], cwd=build, env=env)
        jobs = os.environ.get("CPU_SLOT_COUNT") or "2"
        _run(["make", "-C", str(build), f"-j{jobs}"], cwd=build, env=env)
        _run(["make", "-C", str(build), f"DESTDIR={destination}", "install"], cwd=build, env=env)
        loader = destination / "lib" / f"ld-musl-{machine}.so.1"
        libc = destination / "usr" / "lib" / "libc.so"
        if libc.is_file():
            loader.parent.mkdir(parents=True, exist_ok=True)
            if loader.is_symlink() or loader.exists():
                loader.unlink()
            shutil.copy2(libc, loader)
        shutil.rmtree(build, ignore_errors=True)
        install_linux_headers(linux_headers, destination)
        if not (destination / "usr" / "include" / "stdio.h").is_file():
            raise ToolchainError("musl sysroot lacks stdio.h")
        if not (destination / "usr" / "lib" / "libc.a").is_file():
            raise ToolchainError("musl sysroot lacks libc.a")
        if not loader.is_file():
            raise ToolchainError(f"musl sysroot lacks {loader.name}")
        if not (destination / "usr" / "include" / "linux" / "fs.h").is_file():
            raise ToolchainError("musl sysroot lacks linux/fs.h")

    prepared = _prepare_tree(destination, identity, populate)
    install_cxx_runtime(llvm_root, prepared)
    return prepared


def _write_if_changed(path: Path, data: bytes) -> None:
    if path.is_symlink():
        raise ToolchainError(f"refusing to replace symbolic link {path}")
    if path.is_file() and path.read_bytes() == data:
        return
    temporary = path.with_name(f".{path.name}.tmp")
    temporary.write_bytes(data)
    temporary.replace(path)


def install_cxx_runtime(llvm_root: Path, sysroot: Path) -> None:
    lib = sysroot / "usr" / "lib"
    for name in ("libc++.a", "libunwind.a"):
        source = llvm_root / "lib" / name
        if not source.is_file():
            raise ToolchainError(f"owned LLVM lacks {name}")
        _write_if_changed(lib / name, source.read_bytes())


def native_machine() -> str:
    machine = platform.machine().lower()
    return {"arm64": "aarch64", "amd64": "x86_64"}.get(machine, machine)


def target_is_native(triple: str) -> bool:
    if triple.endswith("linux-musl"):
        return platform.system() == "Linux" and native_machine() in triple
    if triple.endswith("apple-darwin"):
        return platform.system() == "Darwin" and native_machine() in triple
    return False


def _compile_probe(cc: str, source: Path, output: Path, flags: list[str], env: dict[str, str]) -> None:
    _run([cc, *flags, str(source), "-o", str(output)], env=env)


def _elf_interpreter(readobj: str, binary: Path) -> str | None:
    del readobj
    try:
        data = binary.read_bytes()
    except OSError:
        return None
    if len(data) < 64 or data[:6] != b"\x7fELF\x02\x01":
        return None
    phoff = int.from_bytes(data[32:40], "little")
    phentsize = int.from_bytes(data[54:56], "little")
    phnum = int.from_bytes(data[56:58], "little")
    for index in range(phnum):
        at = phoff + index * phentsize
        if at + 16 > len(data) or int.from_bytes(data[at:at + 4], "little") != 3:
            continue
        offset = int.from_bytes(data[at + 8:at + 16], "little")
        end = data.find(b"\0", offset)
        if end < 0:
            return None
        return data[offset:end].decode("utf-8", "replace")
    return None


MACOS_DEPLOYMENT_TARGET = "13.0"


def darwin_sdk() -> str:
    result = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, capture_output=True, check=False)
    if result.returncode != 0 or not result.stdout.strip():
        raise ToolchainError(f"cannot locate the macOS SDK: {result.stderr.strip()}")
    return result.stdout.strip()


def probe_host_tools(triple: str) -> dict[str, dict[str, str]]:
    required = {
        "python3": ["--version"],
        "ruby": ["--version"],
        "perl": ["-e", "print $^V"],
    }
    if triple.endswith("apple-darwin"):
        # cctools strip has no version option; Xcode's build version identifies it and the SDK.
        required["xcodebuild"] = ["-version"]
        required["xcrun"] = ["--sdk", "macosx", "--show-sdk-version"]
    else:
        required["strip"] = ["--version"]
    if triple.endswith("linux-musl"):
        required.update({
            "bash": ["--version"],
            "make": ["--version"],
            "patch": ["--version"],
            "tar": ["--version"],
            "sha256sum": ["/dev/null"],
            "nproc": [],
        })
    result: dict[str, dict[str, str]] = {}
    missing: list[str] = []
    for name, version_args in sorted(required.items()):
        executable = shutil.which(name)
        if executable is None:
            missing.append(name)
            continue
        try:
            version = _output([executable, *version_args]).splitlines()[0]
        except (ToolchainError, IndexError) as error:
            raise ToolchainError(f"host tool {name} at {executable} did not report a version: {error}") from error
        result[name] = {"path": executable, "version": version}
    if missing:
        raise ToolchainError(f"missing host build tools for {triple}: {', '.join(missing)}")
    return result


def run_native_probes(root: Path, triple: str, llvm_bin: Path, rust: Path, sysroot: Path | None) -> dict[str, Any]:
    work = root / ".work" / "doctor" / triple
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    cc = str(llvm_bin / "clang")
    cxx = str(llvm_bin / "clang++")
    ar = str(llvm_bin / "llvm-ar")
    nm = str(llvm_bin / "llvm-nm")
    readobj = str(llvm_bin / "llvm-readobj")
    target_flags = [f"--target={triple}", *cpufloor.cflags(triple)]
    if sysroot is not None:
        target_flags.append(f"--sysroot={sysroot}")
    if triple.endswith("apple-darwin"):
        target_flags += ["-isysroot", darwin_sdk(), f"-mmacosx-version-min={MACOS_DEPLOYMENT_TARGET}"]
    compile_env = dict(os.environ)
    compile_env["PATH"] = f"{llvm_bin}:{rust / 'bin'}:{os.environ.get('PATH', '')}"

    c_source = work / "probe.c"
    c_source.write_text('const char *probe_value(void) { return "c-ok"; }\n')
    c_object = work / "probe.o"
    c_archive = work / "libprobe.a"
    c_binary = work / "probe-c"
    _run([cc, *target_flags, "-O2", "-c", str(c_source), "-o", str(c_object)], env=compile_env)
    _run([ar, "rcs", str(c_archive), str(c_object)], env=compile_env)
    archive_symbols = _output([nm, str(c_archive)], env=compile_env)
    if "probe_value" not in archive_symbols:
        raise ToolchainError("archive probe did not record probe_value")
    main_source = work / "main.c"
    main_source.write_text('extern const char *probe_value(void);\n#include <stdio.h>\nint main(void) { puts(probe_value()); return 0; }\n')
    _run([cc, *target_flags, "-O2", str(main_source), str(c_archive), "-o", str(c_binary)], env=compile_env)
    c_run = _output([str(c_binary)])
    if c_run != "c-ok":
        raise ToolchainError(f"C probe printed {c_run!r}")

    cpp_source = work / "probe.cpp"
    cpp_source.write_text('#include <exception>\n#include <cstdio>\nstruct E {};\nint main() { try { throw E{}; } catch (const E&) { std::puts("cpp-ok"); } return 0; }\n')
    cpp_binary = work / "probe-cxx"
    _compile_probe(cxx, cpp_source, cpp_binary, [*target_flags, "-O2"], compile_env)
    cpp_run = _output([str(cpp_binary)])
    if cpp_run != "cpp-ok":
        raise ToolchainError(f"C++ probe printed {cpp_run!r}")
    if sysroot is not None:
        bun_spelling = work / "probe-cxx-bun-link"
        machine = triple.split("-", 1)[0]
        _compile_probe(cxx, cpp_source, bun_spelling, [f"--target={machine}-alpine-linux-musl", f"--sysroot={sysroot}", *cpufloor.cflags(triple), "-O2", "-static"], compile_env)
        if _output([str(bun_spelling)]) != "cpp-ok":
            raise ToolchainError("static C++ probe linked with Bun's musl flags did not run")
        if elf.interpreter(bun_spelling) is not None or elf.dependencies(bun_spelling):
            raise ToolchainError("static C++ probe linked with Bun's musl flags is not fully static")

    shared_source = work / "shared.c"
    shared_source.write_text('const char *shared_probe(void) { return "dlopen-ok"; }\n')
    shared_library = work / "libsharedprobe.so"
    loader_binary = work / "probe-dlopen"
    loader_source = work / "dlopen.c"
    loader_source.write_text('#include <dlfcn.h>\n#include <stdio.h>\nint main(void) { void *h = dlopen("./libsharedprobe.so", RTLD_NOW); if (!h) return 2; const char *(*f)(void) = (const char *(*)(void))dlsym(h, "shared_probe"); if (!f) return 3; puts(f()); dlclose(h); return 0; }\n')
    _compile_probe(cc, shared_source, shared_library, [*target_flags, "-O2", "-shared", "-fPIC"], compile_env)
    _compile_probe(cc, loader_source, loader_binary, [*target_flags, "-O2", "-ldl"], compile_env)
    dlopen_run = _output([str(loader_binary)], cwd=work)
    if dlopen_run != "dlopen-ok":
        raise ToolchainError(f"dlopen probe printed {dlopen_run!r}")

    cargo_project = work / "rust-probe"
    (cargo_project / "src").mkdir(parents=True)
    (cargo_project / "Cargo.toml").write_text('[package]\nname = "rust-probe"\nversion = "0.1.0"\nedition = "2024"\n\n[profile.release]\nlto = false\nstrip = false\n')
    (cargo_project / "src" / "main.rs").write_text('fn main() { println!("rust-ok"); }\n')
    cargo = rust / "bin" / "cargo"
    rustc = rust / "bin" / "rustc"
    rust_env = dict(compile_env)
    rust_env.update({
        "CARGO_HOME": str(root / ".work" / "cargo-home" / triple),
        "CARGO_TARGET_DIR": str(work / "cargo-target"),
        "CARGO_NET_OFFLINE": "true",
        "RUSTC": str(rustc),
        "RUSTFLAGS": " ".join(["-C", "linker-plugin-lto", "-C", f"linker={cxx}", *cpufloor.rustflags(triple)]),
    })
    if triple.endswith("apple-darwin"):
        rust_env["SDKROOT"] = darwin_sdk()
        rust_env["MACOSX_DEPLOYMENT_TARGET"] = MACOS_DEPLOYMENT_TARGET
        rust_env["RUSTFLAGS"] = " ".join(["-C", f"linker={cxx}", "-C", "link-arg=-fuse-ld=lld", *cpufloor.rustflags(triple)])
    rust_log = _run([
        str(cargo), "build", "--release", "--target", triple,
        "-Zbuild-std=std,panic_abort", "--manifest-path", str(cargo_project / "Cargo.toml"), "--offline",
    ], env=rust_env)
    rust_binary = work / "cargo-target" / triple / "release" / "rust-probe"
    if not rust_binary.is_file():
        raise ToolchainError("Rust build-std probe did not produce rust-probe")
    rust_run = _output([str(rust_binary)])
    if rust_run != "rust-ok":
        raise ToolchainError(f"Rust probe printed {rust_run!r}")


    linux_headers: dict[str, object] = {}
    if sysroot is not None:
        linux_source = work / "linux-probe.c"
        linux_source.write_text("#include <stddef.h>\n#include <linux/fs.h>\nint probe_linux_headers(void) { return BLKGETSIZE64 == 0; }\n")
        linux_object = work / "linux-probe.o"
        _run([cc, *target_flags, "-O2", "-c", str(linux_source), "-o", str(linux_object)], env=compile_env)
        linux_headers = {"object": str(linux_object)}

    return {
        "c": {"output": c_run, "interpreter": _elf_interpreter(readobj, c_binary)},
        "cxx": {"output": cpp_run, "interpreter": _elf_interpreter(readobj, cpp_binary)},
        "archive": {"symbols": "probe_value" in archive_symbols},
        "dlopen": {"output": dlopen_run, "interpreter": _elf_interpreter(readobj, loader_binary)},
        "rust": {"output": rust_run, "build_stderr_tail": rust_log.stderr[-2000:], "binary": str(rust_binary)},
        **({"linux_headers": linux_headers} if linux_headers else {}),
    }


def doctor(root: Path, triple: str) -> dict[str, Any]:
    inputs = _input_paths(root, triple)
    llvm_bin = owned_tool_bin(root, "llvm", triple)
    gluon_bin = owned_tool_bin(root, "gluon", triple)
    cmake_bin = owned_tool_bin(root, "cmake", triple)
    git_bin = owned_tool_bin(root, "git", triple)
    rust = prepare_rust(root, triple, inputs)
    bun = prepare_bootstrap_bun(root, triple, inputs)
    ninja = prepare_ninja(root, triple, inputs)
    kache = prepare_kache(root, triple, inputs)
    source = prepare_bun_source(root, triple, inputs)
    sysroot = prepare_musl_sysroot(root, triple, inputs, llvm_bin) if triple.endswith("linux-musl") else None
    versions = {
        "clang": _output([str(llvm_bin / "clang"), "--version"]).splitlines()[0],
        "lld": _output([str(llvm_bin / "ld.lld"), "--version"]).splitlines()[0],
        "llvm_ar": _output([str(llvm_bin / "llvm-ar"), "--version"]).splitlines()[0],
        "rustc": _output([str(rust / "bin" / "rustc"), "--version"]),
        "cargo": _output([str(rust / "bin" / "cargo"), "--version"]),
        "bootstrap_bun": _output([str(bun), "--version"]),
        "cmake": _output([str(cmake_bin / "cmake"), "--version"]).splitlines()[0],
        "git": _output([str(git_bin / "git"), "--version"]),
        "gluon": _output([str(gluon_bin / "ninja"), "--version"]),
        "kache": _output([str(kache["kache"]), "--version"]),
    }
    try:
        versions["ninja_oracle"] = _output([str(ninja), "--version"])
    except ToolchainError as error:
        versions["ninja_oracle"] = f"unavailable on this host: {error.args[0].splitlines()[0]}"
    host_tools = probe_host_tools(triple)
    probes: dict[str, Any]
    if target_is_native(triple):
        probes = run_native_probes(root, triple, llvm_bin, rust, sysroot)
    else:
        probes = {"skipped": f"target {triple} is not native to this host"}
    report = {
        "schema_version": 1,
        "target": triple,
        "native": target_is_native(triple),
        "paths": {
            "llvm": str(llvm_bin),
            "gluon": str(gluon_bin),
            "cmake": str(cmake_bin),
            "git": str(git_bin),
            "rust": str(rust),
            "bootstrap_bun": str(bun),
            "ninja_oracle": str(ninja),
            "kache": str(kache["kache"]),
            "kache_engine": str(kache["kache-engine"]),
            "bun_source": str(source),
            **({"musl_sysroot": str(sysroot)} if sysroot is not None else {}),
        },
        "input_sha256": {name: _sha256_file(path) for name, path in sorted(inputs.items()) if path.is_file()},
        "versions": versions,
        "host_tools": host_tools,
        "icu": {
            **ICU_EXPECTATION,
            "input": str(inputs.get("icu4c", "")),
            "input_matches_pin": "icu4c" in inputs and _sha256_file(inputs["icu4c"]) == ICU_EXPECTATION["sha256"],
        },
        "probes": probes,
    }
    if not report["icu"]["input_matches_pin"]:
        raise ToolchainError("ICU input is missing or does not match the WebKit-selected digest")
    write_json_atomic(root / ".work" / "doctor" / f"{triple}.json", report)
    return report
