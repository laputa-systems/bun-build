"""Verified toolchain preparation and native doctor probes."""

from __future__ import annotations

import hashlib
import os
import platform
import shutil
import stat
import subprocess
import tarfile
import zipfile
from pathlib import Path
from typing import Any

from buildlib import tools

from buildsys import fetch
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


def prepare_bun_source(root: Path, inputs: dict[str, Path]) -> Path:
    archive = inputs.get("bun")
    if archive is None:
        raise ToolchainError("missing pinned Bun source archive")
    identity = _sha256_file(archive)
    destination = root / ".work" / "src" / f"bun-{identity[:16]}"

    def populate() -> None:
        extract_tar(archive, destination)
        if not (destination / "scripts" / "build.ts").is_file():
            raise ToolchainError(f"extracted Bun source lacks scripts/build.ts: {destination}")

    return _prepare_tree(destination, identity, populate)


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


def prepare_musl_sysroot(root: Path, triple: str, inputs: dict[str, Path], llvm_bin: Path) -> Path:
    archive = inputs.get("musl")
    if archive is None:
        raise ToolchainError("missing musl source input")
    llvm_root = llvm_bin.parent
    identity = "\n".join((triple, _sha256_file(archive), str(llvm_root)))
    digest = hashlib.sha256(identity.encode()).hexdigest()[:16]
    destination = root / ".work" / "sysroot" / triple / digest
    source = root / ".work" / "sysroot" / triple / f"musl-source-{digest}"

    def populate_source() -> None:
        extract_tar(archive, source)
        if not (source / "configure").is_file():
            raise ToolchainError("musl source archive lacks configure")

    _prepare_tree(source, _sha256_file(archive), populate_source)

    def populate() -> None:
        build = source.parent / f"configure-{digest}"
        shutil.rmtree(build, ignore_errors=True)
        build.mkdir(parents=True)
        machine = musl_machine(triple)
        compiler = llvm_bin / "clang"
        _run([str(source / "configure"), f"--target={machine}", "--prefix=/usr", f"CC={compiler}", "CFLAGS=-O2"], cwd=build)
        _run(["make", "-C", str(build), f"DESTDIR={destination}", "install-headers"], cwd=build)
        libdir = destination / "usr" / "lib"
        libdir.mkdir(parents=True, exist_ok=True)
        bundled = llvm_root / "lib" / "musl"
        if not bundled.is_dir():
            raise ToolchainError(f"owned LLVM lacks bundled musl runtime: {bundled}")
        for child in bundled.iterdir():
            if child.is_file():
                shutil.copy2(child, libdir / child.name)
        loaderdir = destination / "lib"
        loaderdir.mkdir(parents=True, exist_ok=True)
        machine = musl_machine(triple)
        loader = loaderdir / f"ld-musl-{machine}.so.1"
        if not loader.exists():
            os.symlink("../usr/lib/libc.so", loader)
        shutil.rmtree(build, ignore_errors=True)
        if not (destination / "usr" / "include" / "stdio.h").is_file():
            raise ToolchainError("musl sysroot lacks stdio.h")
        if not (libdir / "libc.a").is_file():
            raise ToolchainError("musl sysroot lacks libc.a")

    return _prepare_tree(destination, identity + "\nheaders", populate)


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
    try:
        text = _output([readobj, "--program-headers", str(binary)])
    except ToolchainError:
        return None
    for line in text.splitlines():
        if "interpreter" in line.lower():
            return line.split()[-1]
    return None


def run_native_probes(root: Path, triple: str, llvm_bin: Path, rust: Path, sysroot: Path | None) -> dict[str, Any]:
    work = root / ".work" / "doctor" / triple
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    cc = str(llvm_bin / "clang")
    cxx = str(llvm_bin / "clang++")
    ar = str(llvm_bin / "llvm-ar")
    nm = str(llvm_bin / "llvm-nm")
    readobj = str(llvm_bin / "llvm-readobj")
    target_flags = [f"--target={triple}"]
    if sysroot is not None:
        target_flags.append(f"--sysroot={sysroot}")
    compile_env = dict(os.environ)
    compile_env["PATH"] = f"{llvm_bin}:{rust / 'bin'}:{os.environ.get('PATH', '')}"

    c_source = work / "probe.c"
    c_source.write_text('#include <stdio.h>\nconst char *probe_value(void) { return "c-ok"; }\nint main(void) { puts(probe_value()); return 0; }\n')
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
    _compile_probe(cc, main_source, c_binary, [*target_flags, "-O2", str(c_archive)], compile_env)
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
        "CARGO_HOME": str(work / "cargo-home"),
        "CARGO_TARGET_DIR": str(work / "cargo-target"),
        "CARGO_NET_OFFLINE": "true",
        "RUSTC": str(rustc),
        "RUSTFLAGS": f"-C linker-plugin-lto -C linker={cxx} -C target-cpu=nehalem" if triple.startswith("x86_64-") else f"-C linker-plugin-lto -C linker={cxx}",
    })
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

    return {
        "c": {"output": c_run, "interpreter": _elf_interpreter(readobj, c_binary)},
        "cxx": {"output": cpp_run, "interpreter": _elf_interpreter(readobj, cpp_binary)},
        "archive": {"symbols": "probe_value" in archive_symbols},
        "dlopen": {"output": dlopen_run, "interpreter": _elf_interpreter(readobj, loader_binary)},
        "rust": {"output": rust_run, "build_stderr_tail": rust_log.stderr[-2000:], "binary": str(rust_binary)},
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
    source = prepare_bun_source(root, inputs)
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
    probes: dict[str, Any]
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
        "probes": probes,
    }
    write_json_atomic(root / ".work" / "doctor" / f"{triple}.json", report)
    return report
