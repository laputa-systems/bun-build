"""Functional and binary qualification of one Bun executable."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path

from buildsys import bunbuild, toolchain
from buildsys.lockmodel import write_json_atomic

FIXTURES = Path(__file__).resolve().parents[1] / "tests" / "qualification"
TIMEOUT_SECONDS = 120


class QualificationError(Exception):
    pass


@dataclass(frozen=True)
class Check:
    name: str
    argv: tuple[str, ...]
    stdout: str | None
    cwd: str = "."
    succeeds: bool = True


def functional_checks(upstream_version: str, revision: str) -> tuple[Check, ...]:
    bun = "{bun}"
    return (
        Check("version", (bun, "--version"), upstream_version),
        Check("revision", (bun, "--revision"), f"{upstream_version}+{revision[:9]}"),
        Check("javascript", (bun, "-e", "console.log(6 * 7)"), "42"),
        Check("typescript", (bun, "-e", "const x: number = 21; console.log(x * 2)"), "42"),
        Check("imports", (bun, "imports.ts"), "imports esm cjs json"),
        Check("bundle-build", (bun, "build", "bundle.ts", "--target=bun", "--outfile", "out/bundle.js"), None),
        Check("bundle-run", (bun, "out/bundle.js"), "bundle esm"),
        Check("test-runner", (bun, "test", "sample.test.ts"), None),
        Check("compile-build", (bun, "build", "--compile", "compile.ts", "--outfile", "out/compiled"), None),
        Check("compile-run", ("out/compiled",), "compiled ok"),
        Check("install", (bun, "install"), None, cwd="app"),
        Check("install-run", (bun, "index.js"), "install local-dep", cwd="app"),
        Check("package-script", (bun, "run", "hello"), "script ok", cwd="app"),
        Check("frozen-lockfile", (bun, "install", "--frozen-lockfile"), None, cwd="frozen", succeeds=False),
        Check("http", (bun, "http.ts"), "http ok"),
        Check("tls", (bun, "tls.ts"), "tls ok"),
        Check("crypto", (bun, "crypto.ts"), "crypto ok"),
        Check("dns", (bun, "dns.ts"), "dns 127.0.0.1"),
        Check("worker", (bun, "worker.ts"), "worker 42"),
        Check("subprocess", (bun, "subprocess.ts"), "subprocess child 0"),
        Check("filesystem", (bun, "fs.ts"), "fs ok"),
        Check("sqlite", (bun, "sqlite.ts"), "sqlite ok"),
        Check("intl", (bun, "intl.ts"), "intl ok"),
        Check("napi", (bun, "napi.ts"), "napi ok"),
        Check("ffi", (bun, "ffi.ts"), "ffi 42"),
    )


def _run(argv: list[str], *, cwd: Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, timeout=TIMEOUT_SECONDS, check=False)
    except subprocess.TimeoutExpired as error:
        return subprocess.CompletedProcess(argv, 124, str(error.stdout or ""), f"timed out after {TIMEOUT_SECONDS}s")
    except OSError as error:
        return subprocess.CompletedProcess(argv, 127, "", str(error))


def check_failure(check: Check, result: subprocess.CompletedProcess[str]) -> str | None:
    if check.succeeds != (result.returncode == 0):
        expectation = "succeed" if check.succeeds else "fail"
        return f"{check.name}: expected to {expectation}, exit {result.returncode}, stderr {result.stderr[-2000:]!r}"
    if check.stdout is not None and check.stdout not in result.stdout.splitlines():
        return f"{check.name}: stdout {result.stdout[-2000:]!r} lacks {check.stdout!r}"
    return None


def prepare_workspace(work: Path) -> Path:
    if work.is_symlink():
        raise QualificationError(f"refusing to replace symbolic link {work}")
    if work.exists():
        shutil.rmtree(work)
    fixtures = work / "fixtures"
    shutil.copytree(FIXTURES, fixtures)
    for directory in (work / "home", work / "tmp", work / "install-cache", fixtures / "frozen"):
        directory.mkdir(parents=True, exist_ok=True)
    return fixtures


def native_flags(triple: str, sysroot: Path | None) -> list[str]:
    flags = [f"--target={triple}", "-O2", "-shared", "-fPIC"]
    if sysroot is not None:
        flags.append(f"--sysroot={sysroot}")
    if triple.endswith("apple-darwin"):
        flags += ["-isysroot", darwin_sdk(), "-undefined", "dynamic_lookup"]
    return flags


def darwin_sdk() -> str:
    result = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, capture_output=True, check=False)
    if result.returncode != 0 or not result.stdout.strip():
        raise QualificationError(f"cannot locate the macOS SDK: {result.stderr.strip()}")
    return result.stdout.strip()


def build_native_fixtures(root: Path, triple: str, fixtures: Path) -> dict[str, str]:
    inputs = toolchain._input_paths(root, triple)
    llvm_bin = toolchain.owned_tool_bin(root, "llvm", triple)
    headers = bunbuild.prepare_nodejs_headers(root, triple, inputs, root / ".work" / "build-cache" / triple)
    sysroot = toolchain.prepare_musl_sysroot(root, triple, inputs, llvm_bin) if triple.endswith("linux-musl") else None
    suffix = "dylib" if triple.endswith("apple-darwin") else "so"
    addon = fixtures / "out" / "addon.node"
    library = fixtures / "out" / f"libffi-fixture.{suffix}"
    addon.parent.mkdir(parents=True, exist_ok=True)
    flags = native_flags(triple, sysroot)
    include = headers / "include" / "node"
    for argv in (
        [str(llvm_bin / "clang"), *flags, f"-I{include}", str(fixtures / "native" / "addon.c"), "-o", str(addon)],
        [str(llvm_bin / "clang"), *flags, str(fixtures / "native" / "ffi.c"), "-o", str(library)],
    ):
        result = subprocess.run(argv, text=True, capture_output=True, check=False)
        if result.returncode != 0:
            raise QualificationError(f"native fixture build failed: {' '.join(argv)}\n{result.stderr}")
    return {"QUALIFY_ADDON": str(addon), "QUALIFY_FFI_LIBRARY": str(library)}


def _write_frozen_fixture(fixtures: Path) -> None:
    app = fixtures / "app"
    frozen = fixtures / "frozen"
    for name in ("package.json", "index.js", "bun.lock"):
        shutil.copy2(app / name, frozen / name)
    manifest = json.loads((frozen / "package.json").read_text(encoding="utf-8"))
    manifest["dependencies"]["added-after-lock"] = "file:../pkg"
    (frozen / "package.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")


def run_functional(executable: Path, checks: tuple[Check, ...], fixtures: Path, env: dict[str, str]) -> tuple[list[dict[str, object]], list[str]]:
    records: list[dict[str, object]] = []
    failures: list[str] = []
    for check in checks:
        if check.name == "frozen-lockfile":
            _write_frozen_fixture(fixtures)
        argv = [str(executable) if part == "{bun}" else part for part in check.argv]
        cwd = fixtures / check.cwd
        if argv[0].startswith("out/"):
            argv[0] = str(cwd / argv[0])
        result = _run(argv, cwd=cwd, env=env)
        failure = check_failure(check, result)
        records.append({
            "name": check.name,
            "argv": argv,
            "exit": result.returncode,
            "stdout": result.stdout[-4000:],
            "stderr": result.stderr[-4000:],
            "ok": failure is None,
        })
        if failure is not None:
            failures.append(failure)
    return records, failures


def needed_libraries(readobj_output: str) -> list[str]:
    names: list[str] = []
    inside = False
    for line in readobj_output.splitlines():
        stripped = line.strip()
        if stripped == "NeededLibraries [":
            inside = True
        elif inside and stripped == "]":
            break
        elif inside and stripped:
            names.append(stripped)
    return sorted(names)


def binary_facts(root: Path, triple: str, executable: Path) -> dict[str, object]:
    llvm_bin = toolchain.owned_tool_bin(root, "llvm", triple)
    readobj = str(llvm_bin / "llvm-readobj")
    needed = subprocess.run([readobj, "--needed-libs", str(executable)], text=True, capture_output=True, check=False)
    facts: dict[str, object] = {"needed": needed_libraries(needed.stdout)}
    if triple.endswith("linux-musl"):
        headers = subprocess.run([str(llvm_bin / "llvm-readelf"), "--program-headers", str(executable)], text=True, capture_output=True, check=False)
        marker = "[Requesting program interpreter: "
        interpreters = [line.split(marker, 1)[1].rstrip("]").strip() for line in headers.stdout.splitlines() if marker in line]
        facts["interpreter"] = interpreters[0] if interpreters else None
    contents = executable.read_bytes()
    facts["leaked_paths"] = sorted(
        str(path) for path in {root.resolve(), Path.home().resolve()} if str(path).encode() in contents
    )
    return facts


def binary_failures(triple: str, facts: Mapping[str, object]) -> list[str]:
    failures = []
    if triple.endswith("linux-musl"):
        arch = triple.split("-", 1)[0]
        expected = f"/lib/ld-musl-{arch}.so.1"
        if facts.get("interpreter") != expected:
            failures.append(f"ELF interpreter is {facts.get('interpreter')!r}, expected {expected!r}")
        needed = facts.get("needed")
        assert isinstance(needed, list)
        unexpected = [name for name in needed if not name.startswith(("libc.", "ld-musl-"))]
        if unexpected:
            failures.append(f"unexpected runtime dependencies: {unexpected}")
    leaked = facts.get("leaked_paths")
    if leaked:
        failures.append(f"build paths leak into the executable: {leaked}")
    return failures


def qualify(root: Path, triple: str, executable: Path, work: Path, *, upstream_version: str, revision: str) -> dict[str, object]:
    fixtures = prepare_workspace(work)
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(work / "home"),
        "TMPDIR": str(work / "tmp"),
        "QUALIFY_TMPDIR": str(work / "tmp"),
        "BUN_INSTALL_CACHE_DIR": str(work / "install-cache"),
        "NO_COLOR": "1",
    }
    env.update(build_native_fixtures(root, triple, fixtures))
    records, failures = run_functional(executable, functional_checks(upstream_version, revision), fixtures, env)
    facts = binary_facts(root, triple, executable)
    failures.extend(binary_failures(triple, facts))
    record = {
        "schema_version": 1,
        "target": triple,
        "executable": str(executable),
        "checks": records,
        "binary": facts,
        "failures": failures,
    }
    write_json_atomic(work / "qualification.json", record)
    if failures:
        raise QualificationError("qualification failed:\n" + "\n".join(failures))
    return record
