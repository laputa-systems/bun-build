"""Controlled configuration and execution of the pinned Bun build."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
from enum import StrEnum
from pathlib import Path

from buildlib import hashing

from buildsys import cpufloor, releaseflow, toolchain, webkit
from buildsys.lockmodel import write_json_atomic


class BunBuildError(Exception):
    pass


class CacheMode(StrEnum):
    OFF = "off"
    KACHE = "kache"


def cache_mode(value: str) -> CacheMode:
    try:
        return CacheMode(value)
    except ValueError:
        choices = ", ".join(mode.value for mode in CacheMode)
        raise BunBuildError(f"unknown compiler cache mode {value!r}; expected one of: {choices}") from None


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


def _checked_run(argv: list[str], *, cwd: Path, env: dict[str, str], log: Path) -> None:
    result = subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, check=False)
    with log.open("a", encoding="utf-8") as output:
        output.write("$ " + " ".join(argv) + "\n")
        output.write(result.stdout)
        output.write(result.stderr)
    if result.returncode != 0:
        raise BunBuildError(f"command failed ({result.returncode}) while preparing ICU; log: {log}\n{result.stdout}{result.stderr}")


def prepare_icu(
    root: Path,
    triple: str,
    inputs: dict[str, Path],
    webkit_source: Path,
    llvm_bin: Path,
    sysroot: Path | None,
    jobs: int = 2,
) -> Path:
    if triple not in ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"):
        raise BunBuildError(f"controlled ICU compilation is not yet qualified for {triple}")
    archive = inputs.get("icu4c")
    if archive is None:
        raise BunBuildError("missing icu4c input")
    source_json = webkit_source / "icu" / "source.json"
    if not source_json.is_file():
        raise BunBuildError(f"WebKit ICU provenance is missing: {source_json}")
    digest = hashlib.sha256()
    for path in (
        archive,
        source_json,
        webkit_source / "icu" / "udata-decompress-hook.patch",
        webkit_source / "icu" / "decnum-allocation-failure.patch",
    ):
        if not path.is_file():
            raise BunBuildError(f"ICU identity input is missing: {path}")
        digest.update(path.name.encode("utf-8") + b"\0" + path.read_bytes() + b"\0")
    digest.update(llvm_bin.parent.name.encode("utf-8") + b"\0")
    digest.update((sysroot.name if sysroot is not None else "no-sysroot").encode("utf-8") + b"\0")
    floor = " ".join(cpufloor.cflags(triple))
    digest.update(floor.encode("utf-8") + b"\0")
    key = digest.hexdigest()[:16]
    output = root / ".work" / "icu" / triple / key
    install = output / "install"
    marker = install / ".buildsys-complete"
    if marker.is_file():
        return install
    if output.exists():
        shutil.rmtree(output)
    source_tree = output / "source-tree"
    output.mkdir(parents=True)
    toolchain.extract_tar(archive, source_tree)
    icu_source = source_tree / "source"
    if not (icu_source / "configure").is_file():
        raise BunBuildError(f"ICU extraction did not produce a configure script: {icu_source}")
    env = dict(os.environ)
    # GNU make propagates command-line variables to recursive make through
    # MAKEFLAGS. ICU uses TARGET for each library/executable name, so the
    # controller's TARGET=... must not leak into its build.
    env.pop("MAKEFLAGS", None)
    env.pop("MFLAGS", None)
    env.pop("TARGET", None)
    target = f"{toolchain.musl_machine(triple)}-alpine-linux-musl"
    triple_flags = f"--target={target}" + (f" --sysroot={sysroot}" if sysroot else "")
    env["PATH"] = f"{llvm_bin}:" + env.get("PATH", "")
    env.update({
        "CC": f"{llvm_bin / 'clang'} {triple_flags}",
        "CXX": f"{llvm_bin / 'clang++'} {triple_flags}",
        "AR": str(llvm_bin / "llvm-ar"),
        "RANLIB": str(llvm_bin / "llvm-ranlib"),
        "LDFLAGS": f"-fuse-ld=lld -L{llvm_bin.parent / 'lib'}",
        "CFLAGS": f"-O2 -fPIC {floor} -DU_STATIC_IMPLEMENTATION=1",
        "CXXFLAGS": f"-O2 -fPIC {floor} -DU_STATIC_IMPLEMENTATION=1 -DUCONFIG_NO_LEGACY_CONVERSION=1 -std=c++20 -fno-exceptions",
    })
    log = output / "icu-build.log"
    for patch_name in ("udata-decompress-hook.patch", "decnum-allocation-failure.patch"):
        patch = webkit_source / "icu" / patch_name
        if not patch.is_file():
            raise BunBuildError(f"WebKit ICU patch is missing: {patch}")
        patch_input = subprocess.run(
            ["patch", "-s", "-p1", "-d", str(source_tree)],
            input=patch.read_text(encoding="utf-8"),
            text=True,
            capture_output=True,
            check=False,
        )
        if patch_input.returncode != 0:
            raise BunBuildError(f"ICU patch failed: {patch_name}\n{patch_input.stdout}{patch_input.stderr}")
    configure_args = [
        "./configure",
        f"--prefix={install}",
        "--enable-static",
        "--disable-shared",
        "--disable-layoutex",
        "--disable-layout",
        "--with-data-packaging=static",
        "--disable-samples",
        "--disable-debug",
        "--disable-tests",
        "--disable-extras",
        "--disable-icuio",
    ]
    _checked_run(configure_args, cwd=icu_source, env=env, log=log)
    _checked_run(["make", f"-j{jobs}"], cwd=icu_source, env=env, log=log)
    _checked_run(["make", "install"], cwd=icu_source, env=env, log=log)
    for relative in ("include/unicode/uversion.h", "lib/libicudata.a", "lib/libicui18n.a", "lib/libicuuc.a"):
        if not (install / relative).is_file():
            raise BunBuildError(f"ICU installation lacks {relative}: {install}")
    marker.write_text("ok\n", encoding="utf-8")
    return install


def prepare_build(root: Path, triple: str, cache: CacheMode = CacheMode.OFF) -> dict[str, object]:
    inputs = toolchain._input_paths(root, triple)
    language = toolchain.prepare_language_inputs(root, triple)
    webkit_source = webkit.prepare_webkit(root, triple)
    llvm_bin = toolchain.owned_tool_bin(root, "llvm", triple)
    gluon_bin = toolchain.owned_tool_bin(root, "gluon", triple)
    cmake_bin = toolchain.owned_tool_bin(root, "cmake", triple)
    git_bin = toolchain.owned_tool_bin(root, "git", triple)
    sysroot = toolchain.prepare_musl_sysroot(root, triple, inputs, llvm_bin) if triple.endswith("linux-musl") else None
    source = language["source"]
    assert isinstance(source, Path)
    build_root = source / "build"
    cache_dir = root / ".work" / "build-cache" / triple
    nodejs = prepare_nodejs_headers(root, triple, inputs, cache_dir)
    icu = None
    if triple.endswith("linux-musl"):
        icu = prepare_icu(root, triple, inputs, webkit_source, llvm_bin, sysroot)
    kache = toolchain.prepare_kache(root, triple, inputs)["kache"] if cache is CacheMode.KACHE else None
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
        "cache": cache,
        "kache": kache,
        "cache_dir": cache_dir,
        "nodejs_headers": nodejs,
        "icu": icu,
    }


def upstream_revision(root: Path) -> str:
    try:
        revision = json.loads((root / "bootstrap.lock.json").read_text(encoding="utf-8"))["upstream"]["revision"]
    except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise BunBuildError(f"cannot read pinned Bun revision: {error}") from error
    if not isinstance(revision, str) or len(revision) != 40:
        raise BunBuildError(f"invalid pinned Bun revision: {revision!r}")
    return revision


def build_environment(prepared: dict[str, object], triple: str, root: Path) -> dict[str, str]:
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
    source = language["source"]
    webkit_source = prepared["webkit"]
    assert isinstance(rust, Path) and isinstance(bun, Path) and isinstance(cargo_home, Path)
    assert isinstance(source, Path) and isinstance(webkit_source, Path)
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
        "BUN_BUILD_CCACHE": "off",
        "GIT_SHA": upstream_revision(root),
        "BUN_WEBKIT_PATH": str(webkit_source),
        "BUN_BUILD_CACHE_DIR": str(prepared["cache_dir"]),
        "BUN_INSTALL_CACHE_DIR": str(language["bun_install_cache"]),
        "CARGO_HOME": str(cargo_home),
        "CARGO_NET_OFFLINE": "true",
        "RUSTUP_HOME": str(cache_dir / "rustup-home"),
        "RUSTUP_TOOLCHAIN": "none",
        "SOURCE_DATE_EPOCH": "0",
    })
    remaps = {
        root: "/build/bun-build",
        source: ".",
        webkit_source: "WebKit",
        cache_dir: "cache",
        cargo_home: "cargo",
        llvm_bin.parent: "llvm",
        rust: "rust",
    }
    if prepared["sysroot"] is not None:
        sysroot = prepared["sysroot"]
        assert isinstance(sysroot, Path)
        env["LINUX_MUSL_SYSROOT"] = str(sysroot)
        remaps[sysroot] = "sysroot"
    if triple.endswith("apple-darwin"):
        sdk = Path(toolchain.darwin_sdk())
        env["BUN_BUILD_SEPARATE_DSYM"] = "off"
        env["SDKROOT"] = str(sdk)
        env["MACOSX_DEPLOYMENT_TARGET"] = toolchain.MACOS_DEPLOYMENT_TARGET
        remaps[sdk] = "sdk"
        remaps[sdk.resolve()] = "sdk"
    if prepared.get("icu") is not None:
        icu = prepared["icu"]
        assert isinstance(icu, Path)
        env["BUN_ICU_ROOT"] = str(icu)
        remaps[icu] = "icu"
    # rustc applies the last matching prefix, so specific roots follow their parents.
    env["BUN_BUILD_PATH_REMAPS"] = json.dumps([
        f"{path}={mapping}" for path, mapping in sorted(remaps.items(), key=lambda item: len(str(item[0])))
    ])
    kache = prepared["kache"]
    if kache is not None:
        assert isinstance(kache, Path)
        env.update(kache_environment(root, triple, kache))
    return env


def kache_environment(root: Path, triple: str, kache: Path) -> dict[str, str]:
    state = root / ".work" / "kache" / triple
    config = state / "config.toml"
    config.parent.mkdir(parents=True, exist_ok=True)
    config.write_text("", encoding="utf-8")
    # The daemon socket lives under the runtime directory, and Unix socket paths are limited to about 104 bytes.
    runtime = root / ".work" / "kr" / hashlib.sha256(triple.encode()).hexdigest()[:8]
    runtime.mkdir(parents=True, exist_ok=True)
    return {
        "BUN_BUILD_COMPILER_LAUNCHER": str(kache),
        "BUN_BUILD_RUSTC_WRAPPER": str(kache),
        "KACHE_CACHE_DIR": str(state / "store"),
        "KACHE_RUNTIME_DIR": str(runtime),
        "KACHE_CONFIG": str(config),
        "KACHE_HOST_CONFIG": str(config),
        "KACHE_CC_PATH_NORMALIZE": "0",
        "KACHE_RUSTC_PATH_NORMALIZE": "0",
    }


def offline_wrap(argv: list[str], triple: str) -> list[str]:
    if not triple.endswith("linux-musl"):
        return argv
    unshare = shutil.which("unshare")
    if unshare is None:
        raise BunBuildError(f"offline execution for {triple} requires Linux unshare")
    return [unshare, "-Urn", *argv]


def _driver_args(bun: Path, triple: str, build_dir: Path, cache_dir: Path) -> list[str]:
    target = target_config(triple)
    args = [
        str(bun),
        "scripts/build.ts",
        "--profile=release-local",
        "--canary=off",
        f"--os={target['os']}",
        f"--arch={target['arch']}",
        "--webkit=local",
        f"--buildDir={build_dir}",
        f"--cacheDir={cache_dir}",
    ]
    if "abi" in target:
        args.append(f"--abi={target['abi']}")
    if triple.startswith("x86_64-"):
        # Upstream labels every x64 build "baseline" (Nehalem); patches/bun/cpu-floor.patch builds
        # x64 at the fleet floor instead, so the label is turned off.
        args.append("--baseline=off")
    if triple.endswith("apple-darwin"):
        args.append(f"--osxDeploymentTarget={toolchain.MACOS_DEPLOYMENT_TARGET}")
    return args


def configure(root: Path, triple: str, cache: CacheMode = CacheMode.OFF) -> dict[str, object]:
    prepared = prepare_build(root, triple, cache)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    bun = language["bootstrap_bun"]
    assert isinstance(source, Path) and isinstance(bun, Path)
    build_dir = prepared["build_dir"]
    cache_dir = prepared["cache_dir"]
    assert isinstance(build_dir, Path) and isinstance(cache_dir, Path)
    args = [*_driver_args(bun, triple, build_dir, cache_dir), "--configure-only"]
    env = build_environment(prepared, triple, root)
    result = _run_logged(offline_wrap(args, triple), cwd=source, env=env, log=build_dir / "configure.log")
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
        "cache": cache.value,
    }
    write_json_atomic(build_dir / "buildsys-configure.json", manifest)
    return {"prepared": prepared, "env": env, "configure": result, "manifest": manifest}


def offline_graph(root: Path, triple: str, jobs: int = 2) -> dict[str, object]:
    if triple != "x86_64-unknown-linux-musl":
        raise BunBuildError(f"offline graph acceptance is currently qualified only for x86_64-unknown-linux-musl, not {triple}")
    unshare = shutil.which("unshare")
    if unshare is None:
        raise BunBuildError("offline graph acceptance requires Linux unshare")
    configured = configure(root, triple)
    prepared = configured["prepared"]
    assert isinstance(prepared, dict)
    build_dir = prepared["build_dir"]
    assert isinstance(build_dir, Path)
    env = configured["env"]
    assert isinstance(env, dict)
    ninja = env["BUN_BUILD_NINJA"]
    targets = [
        "codegen/removable_features.rs",
        "obj/vendor/highway/hwy/abort.cc.o",
    ]
    for target in targets:
        output = build_dir / target
        if output.exists():
            output.unlink()
    log = build_dir / "offline-graph.log"
    command = [unshare, "-Urn", ninja, "-C", str(build_dir), f"-j{jobs}", *targets]
    result = subprocess.run(command, cwd=root, env=env, text=True, capture_output=True, check=False)
    log.write_text("$ " + " ".join(command) + "\n" + result.stdout + result.stderr, encoding="utf-8")
    if result.returncode != 0:
        raise BunBuildError(f"offline graph build failed ({result.returncode}); log: {log}\n{result.stdout}{result.stderr}")
    missing = [target for target in targets if not (build_dir / target).is_file()]
    if missing:
        raise BunBuildError(f"offline graph build did not produce {missing}; log: {log}")
    return {**configured, "offline_log": log, "offline_targets": targets}


def build(root: Path, triple: str, jobs: int, cache: CacheMode = CacheMode.OFF) -> dict[str, object]:
    record_path = root / ".work" / "build-record" / f"{triple}.json"
    record_path.unlink(missing_ok=True)
    try:
        identity = releaseflow.build_identity(root)
    except releaseflow.ReleaseFlowError as error:
        raise BunBuildError(str(error)) from error
    configured = configure(root, triple, cache)
    prepared = configured["prepared"]
    assert isinstance(prepared, dict)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    bun = language["bootstrap_bun"]
    build_dir = prepared["build_dir"]
    cache_dir = prepared["cache_dir"]
    assert isinstance(source, Path) and isinstance(bun, Path) and isinstance(build_dir, Path) and isinstance(cache_dir, Path)
    args = [*_driver_args(bun, triple, build_dir, cache_dir), f"-j{jobs}"]
    env = configured["env"]
    assert isinstance(env, dict)
    kache = prepared["kache"]
    if kache is None:
        result = _run_logged(offline_wrap(args, triple), cwd=source, env=env, log=build_dir / "build.log")
    else:
        assert isinstance(kache, Path)
        # A wrapper inside the offline namespace would otherwise spawn a daemon there that outlives the build.
        _run_logged([str(kache), "daemon", "start"], cwd=source, env=env, log=build_dir / "kache-daemon.log")
        try:
            result = _run_logged(offline_wrap(args, triple), cwd=source, env=env, log=build_dir / "build.log")
        finally:
            subprocess.run([str(kache), "daemon", "stop"], cwd=source, env=env, capture_output=True, check=False)
    candidates = sorted(build_dir.glob("bun*"))
    executables = [path for path in candidates if path.is_file() and os.access(path, os.X_OK)]
    binary = build_dir / "bun"
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise BunBuildError(f"build completed without a Bun executable in {build_dir}")
    try:
        if identity != releaseflow.build_identity(root):
            raise BunBuildError("candidate or build repository revision changed during build")
    except releaseflow.ReleaseFlowError as error:
        raise BunBuildError(str(error)) from error
    write_json_atomic(record_path, {**identity, "target": triple, "sha256": hashing.sha256_file(binary)})
    return {**configured, "build": result, "executables": executables}
