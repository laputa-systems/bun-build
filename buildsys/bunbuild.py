"""Controlled configuration and execution of the pinned Bun build."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

from buildsys import toolchain, webkit
from buildsys.lockmodel import write_json_atomic


class BunBuildError(Exception):
    pass


def _run_logged(argv: list[str], *, cwd: Path, env: dict[str, str], log: Path) -> subprocess.CompletedProcess[str]:
    try:
        result = subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, check=False)
    except OSError as error:
        raise BunBuildError(f"cannot execute {argv[0]}: {error}") from error
    log.parent.mkdir(parents=True, exist_ok=True)
    log.write_text(result.stdout + result.stderr, encoding="utf-8")
    if result.returncode != 0:
        command = " ".join(argv)
        raise BunBuildError(f"command failed ({result.returncode}): {command}\nlog: {log}\n{result.stdout}{result.stderr}")
    return result


def target_config(triple: str) -> dict[str, str]:
    if triple == "x86_64-unknown-linux-musl":
        return {"os": "linux", "arch": "x64", "abi": "musl"}
    if triple == "aarch64-unknown-linux-musl":
        return {"os": "linux", "arch": "aarch64", "abi": "musl"}
    if triple == "aarch64-apple-darwin":
        return {"os": "darwin", "arch": "aarch64"}
    raise BunBuildError(f"unsupported target {triple}")


def prepare_nodejs_headers(root: Path, triple: str, inputs: dict[str, Path], cache_dir: Path) -> Path:
    archive = inputs.get("nodejs-headers")
    if archive is None:
        raise BunBuildError("missing nodejs-headers input")
    version = "26.12.1"
    destination = cache_dir / f"nodejs-headers-{version}"
    stamp = destination / ".identity"
    if stamp.is_file() and stamp.read_text(encoding="utf-8") == version + "\n":
        return destination
    if destination.exists() or destination.is_symlink():
        if not destination.is_dir() or destination.is_symlink():
            raise BunBuildError(f"refusing to replace non-directory Node.js headers output: {destination}")
        shutil.rmtree(destination)
    toolchain.extract_tar(archive, destination)
    for relative in ("include/node/openssl", "include/node/uv", "include/node/uv.h"):
        path = destination / relative
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        elif path.exists() or path.is_symlink():
            path.unlink()
    if not (destination / "include" / "node" / "node_api.h").is_file():
        raise BunBuildError(f"Node.js headers lack node_api.h: {destination}")
    stamp.write_text(version + "\n", encoding="utf-8")
    return destination


def prepare_build(root: Path, triple: str) -> dict[str, object]:
    inputs = toolchain._input_paths(root, triple)
    language = toolchain.prepare_language_inputs(root, triple)
    webkit_source = webkit.prepare_webkit(root, triple)
    llvm_bin = toolchain.owned_tool_bin(root, "llvm", triple)
    gluon_bin = toolchain.owned_tool_bin(root, "gluon", triple)
    cmake_bin = toolchain.owned_tool_bin(root, "cmake", triple)
    git_bin = toolchain.owned_tool_bin(root, "git", triple)
    sysroot = toolchain.prepare_musl_sysroot(root, triple, inputs, llvm_bin) if triple.endswith("linux-musl") else None
    build_root = root / ".work" / "build" / triple
    cache_dir = root / ".work" / "build-cache" / triple
    nodejs = prepare_nodejs_headers(root, triple, inputs, cache_dir)
    return {
        "inputs": inputs,
        "language": language,
        "webkit": webkit_source,
        "llvm_bin": llvm_bin,
        "gluon_bin": gluon_bin,
        "cmake_bin": cmake_bin,
        "git_bin": git_bin,
        "sysroot": sysroot,
        "build_dir": build_root / "release-local",
        "cache_dir": cache_dir,
        "nodejs_headers": nodejs,
    }


def build_environment(prepared: dict[str, object], triple: str) -> dict[str, str]:
    cache_dir = prepared["cache_dir"]
    assert isinstance(cache_dir, Path)
    language = prepared["language"]
    assert isinstance(language, dict)
    llvm_bin = prepared["llvm_bin"]
    gluon_bin = prepared["gluon_bin"]
    cmake_bin = prepared["cmake_bin"]
    git_bin = prepared["git_bin"]
    assert isinstance(llvm_bin, Path) and isinstance(gluon_bin, Path) and isinstance(cmake_bin, Path) and isinstance(git_bin, Path)
    rust = language["rust"]
    bun = language["bootstrap_bun"]
    cargo_home = language["cargo_home"]
    assert isinstance(rust, Path) and isinstance(bun, Path) and isinstance(cargo_home, Path)
    env = dict(os.environ)
    controlled_path = [
        str(bun.parent),
        str(gluon_bin),
        str(llvm_bin),
        str(cmake_bin),
        str(git_bin),
        str(rust / "bin"),
    ]
    env["PATH"] = ":".join([*controlled_path, env.get("PATH", "")])
    env.update({
        "BUN_TOOLCHAIN_LLVM": str(llvm_bin.parent),
        "BUN_TOOLCHAIN_RUST": str(rust),
        "BUN_TOOLCHAIN_CARGO": str(rust / "bin" / "cargo"),
        "BUN_BUILD_NINJA": str(gluon_bin / "ninja"),
        "BUN_WEBKIT_PATH": str(prepared["webkit"]),
        "BUN_BUILD_CACHE_DIR": str(prepared["cache_dir"]),
        "BUN_INSTALL_CACHE_DIR": str(language["bun_install_cache"]),
        "CARGO_HOME": str(cargo_home),
        "CARGO_NET_OFFLINE": "true",
        "RUSTUP_HOME": str(cache_dir / "rustup-home"),
        "RUSTUP_TOOLCHAIN": "none",
    })
    if prepared["sysroot"] is not None:
        env["LINUX_MUSL_SYSROOT"] = str(prepared["sysroot"])
    return env


def configure(root: Path, triple: str) -> dict[str, object]:
    prepared = prepare_build(root, triple)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    bun = language["bootstrap_bun"]
    assert isinstance(source, Path) and isinstance(bun, Path)
    target = target_config(triple)
    build_dir = prepared["build_dir"]
    cache_dir = prepared["cache_dir"]
    assert isinstance(build_dir, Path) and isinstance(cache_dir, Path)
    args = [
        str(bun),
        "scripts/build.ts",
        "--profile=release-local",
        "--configure-only",
        f"--os={target['os']}",
        f"--arch={target['arch']}",
        "--webkit=local",
        f"--buildDir={build_dir}",
        f"--cacheDir={cache_dir}",
    ]
    if "abi" in target:
        args.append(f"--abi={target['abi']}")
    env = build_environment(prepared, triple)
    result = _run_logged(args, cwd=source, env=env, log=build_dir / "configure.log")
    ninja_file = build_dir / "build.ninja"
    if not ninja_file.is_file():
        raise BunBuildError(f"configure did not produce {ninja_file}")
    manifest = {
        "schema_version": 1,
        "target": triple,
        "source": str(source),
        "build_dir": str(build_dir),
        "cache_dir": str(cache_dir),
        "webkit": str(prepared["webkit"]),
        "ninja": env["BUN_BUILD_NINJA"],
    }
    write_json_atomic(build_dir / "buildsys-configure.json", manifest)
    return {"prepared": prepared, "env": env, "configure": result, "manifest": manifest}


def build(root: Path, triple: str, jobs: int) -> dict[str, object]:
    configured = configure(root, triple)
    prepared = configured["prepared"]
    assert isinstance(prepared, dict)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    bun = language["bootstrap_bun"]
    build_dir = prepared["build_dir"]
    cache_dir = prepared["cache_dir"]
    assert isinstance(source, Path) and isinstance(bun, Path) and isinstance(build_dir, Path) and isinstance(cache_dir, Path)
    target = target_config(triple)
    args = [
        str(bun),
        "scripts/build.ts",
        "--profile=release-local",
        f"--os={target['os']}",
        f"--arch={target['arch']}",
        "--webkit=local",
        f"--buildDir={build_dir}",
        f"--cacheDir={cache_dir}",
        f"-j{jobs}",
    ]
    if "abi" in target:
        args.append(f"--abi={target['abi']}")
    env = configured["env"]
    assert isinstance(env, dict)
    result = _run_logged(args, cwd=source, env=env, log=build_dir / "build.log")
    candidates = sorted(build_dir.glob("bun*"))
    executables = [path for path in candidates if path.is_file() and os.access(path, os.X_OK)]
    if not executables:
        raise BunBuildError(f"build completed without a Bun executable in {build_dir}")
    return {**configured, "build": result, "executables": executables}
