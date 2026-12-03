from __future__ import annotations

import argparse
import json
import os
import signal
import sys
import unittest
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from buildlib import locks, tools
from buildlib import targets as shared_targets

from buildsys import (
    bunbuild,
    cachecheck,
    fetch,
    inventory,
    product,
    qualify,
    releaseflow,
    toolchain,
    update_tip,
    webkit,
)
from buildsys import package as bunpackage
from buildsys import verify as bunverify
from buildsys.lockmodel import InputContractError

REPO_ROOT = Path(__file__).resolve().parent


@dataclass(frozen=True)
class OptionSpec:
    name: str
    metavar: str
    help: str
    default: str


@dataclass(frozen=True)
class CommandSpec:
    name: str
    description: str
    example: str
    options: tuple[OptionSpec, ...] = ()


COMMAND_SPECS = (
    CommandSpec(
        "fetch",
        "verify pinned inputs and owned tools, then publish the target's ready state",
        "fetch --target aarch64-apple-darwin",
        (
            OptionSpec(
                "--target",
                "TRIPLE",
                "target triple; defaults to the native target",
                "native target",
            ),
        ),
    ),
    CommandSpec(
        "doctor",
        "prepare the verified toolchain and run native compile/link/runtime probes",
        "doctor --target x86_64-unknown-linux-musl",
        (
            OptionSpec(
                "--target",
                "TRIPLE",
                "target triple; defaults to the native target",
                "native target",
            ),
        ),
    ),
    CommandSpec(
        "configure",
        "configure the pinned Bun release-local graph from verified inputs",
        "configure --target x86_64-unknown-linux-musl",
        (
            OptionSpec(
                "--target",
                "TRIPLE",
                "target triple; defaults to the native target",
                "native target",
            ),
        ),
    ),
    CommandSpec(
        "build",
        "configure and compile the pinned Bun release-local graph",
        "build --target x86_64-unknown-linux-musl --jobs 2",
        (
            OptionSpec(
                "--target",
                "TRIPLE",
                "target triple; defaults to the native target",
                "native target",
            ),
            OptionSpec("--jobs", "N", "parallel executor jobs", "2"),
            OptionSpec("--cache", "MODE", "compiler cache mode: off or kache", "off"),
        ),
    ),
    CommandSpec(
        "package",
        "package a built Bun executable as a deterministic release archive and manifest",
        "package --target x86_64-unknown-linux-musl",
        (
            OptionSpec(
                "--target",
                "TRIPLE",
                "target triple; defaults to the native target",
                "native target",
            ),
        ),
    ),
    CommandSpec(
        "verify",
        "extract and verify a packaged Bun archive",
        "verify --target x86_64-unknown-linux-musl",
        (
            OptionSpec(
                "--target",
                "TRIPLE",
                "target triple; defaults to the native target",
                "native target",
            ),
            OptionSpec("--dist", "DIR", "directory holding the archive, manifest and optional SHA256SUMS", "dist/<target>"),
        ),
    ),
    CommandSpec(
        "candidate-id",
        "print the immutable identity of the locked input candidate",
        "candidate-id",
    ),
    CommandSpec(
        "release-preflight",
        "reject a release that is not a manual dispatch of the default branch",
        "release-preflight --event workflow_dispatch --ref refs/heads/main --default-branch main",
        (
            OptionSpec("--event", "NAME", "triggering GitHub event", "none"),
            OptionSpec("--ref", "REF", "triggering Git ref", "none"),
            OptionSpec("--default-branch", "BRANCH", "repository default branch", "none"),
        ),
    ),
    CommandSpec(
        "assemble",
        "collect verified per-target archives into dist/release with SHA256SUMS",
        "assemble --targets x86_64-unknown-linux-musl,aarch64-apple-darwin",
        (OptionSpec("--targets", "TRIPLES", "comma-separated target triples", "every release target"),),
    ),
    CommandSpec(
        "update-tip",
        "resolve the upstream Bun candidate once and rewrite changed input locks",
        "update-tip",
    ),
    CommandSpec(
        "controller-test",
        "run sealed controller tests without compiling Bun",
        "controller-test --case locks",
        (
            OptionSpec(
                "--case",
                "CASE",
                "test module suffix, or all",
                "all",
            ),
        ),
    ),
)


def fail(message: str, status: int = 1) -> int:
    print(f"error: {message}", file=sys.stderr)
    return status


def resolve_target(raw: str | None) -> str:
    if raw is not None:
        return shared_targets.target_for_triple(raw).triple
    try:
        return shared_targets.native_target().triple
    except shared_targets.UnsupportedTargetError:
        print(
            "error: no --target given and this machine has no target description "
            f"(supported: {list(shared_targets.TRIPLES)})",
            file=sys.stderr,
        )
        raise SystemExit(2) from None


def cmd_fetch(args: argparse.Namespace) -> int:
    try:
        ready = fetch.fetch_target(REPO_ROOT, args.target)
    except (fetch.FetchInputsError, InputContractError, locks.LockError, tools.ToolError, OSError) as error:
        return fail(str(error))
    input_records = ready["inputs"]
    tool_records = ready["tools"]
    assert isinstance(input_records, list)
    assert isinstance(tool_records, list)
    try:
        toolchain.prepare_language_inputs(REPO_ROOT, args.target)
        webkit.prepare_webkit(REPO_ROOT, args.target)
    except (toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    print(f"ready: {len(input_records)} inputs, {len(tool_records)} owned tools for {args.target}; cargo/npm caches verified")
    return 0


def cmd_doctor(args: argparse.Namespace) -> int:
    try:
        report = toolchain.doctor(REPO_ROOT, args.target)
    except (toolchain.ToolchainError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    print(f"doctor ok: {args.target} ({len(report['input_sha256'])} verified inputs)")
    return 0


def cmd_configure(args: argparse.Namespace) -> int:
    try:
        result = bunbuild.configure(REPO_ROOT, args.target)
    except (bunbuild.BunBuildError, toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    manifest = result["manifest"]
    assert isinstance(manifest, dict)
    print(f"configured: {manifest['build_dir']}")
    return 0


def cmd_build(args: argparse.Namespace) -> int:
    try:
        jobs = int(args.jobs or "2")
        if jobs < 1:
            raise ValueError
    except ValueError:
        return fail("--jobs must be a positive integer", 2)
    try:
        cache = bunbuild.cache_mode(args.cache or "off")
    except bunbuild.BunBuildError as error:
        return fail(str(error), 2)
    try:
        result = bunbuild.build(REPO_ROOT, args.target, jobs, cache)
    except (bunbuild.BunBuildError, toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    executables = result["executables"]
    assert isinstance(executables, list)
    print(f"built: {executables[0]}")
    return 0


def cmd_package(args: argparse.Namespace) -> int:
    try:
        record = bunpackage.package(REPO_ROOT, args.target)
    except (bunpackage.PackageError, bunbuild.BunBuildError, toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    print(f"packaged: {record['archive']}")
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    try:
        record = bunverify.verify(REPO_ROOT, args.target, Path(args.dist).resolve() if args.dist else None)
    except (bunverify.VerifyError, OSError) as error:
        return fail(str(error))
    print(f"verified: {record['archive']}")
    return 0


def cmd_candidate_id(_args: argparse.Namespace) -> int:
    try:
        print(releaseflow.candidate_identity(REPO_ROOT))
    except (releaseflow.ReleaseFlowError, OSError) as error:
        return fail(str(error))
    return 0


def cmd_release_preflight(args: argparse.Namespace) -> int:
    try:
        releaseflow.check_release_ref(args.event or "", args.ref or "", args.default_branch or "")
    except releaseflow.ReleaseFlowError as error:
        return fail(str(error))
    print(f"release ref ok: {args.ref}")
    return 0


def cmd_assemble(args: argparse.Namespace) -> int:
    try:
        triples = [shared_targets.target_for_triple(raw).triple for raw in args.targets.split(",")] if args.targets else list(shared_targets.TRIPLES)
        destination = releaseflow.assemble(REPO_ROOT, triples)
    except (releaseflow.ReleaseFlowError, shared_targets.UnsupportedTargetError, product.ProductError, OSError) as error:
        return fail(str(error))
    print(f"assembled: {destination} ({len(triples)} targets)")
    return 0


def cmd_update_tip(_args: argparse.Namespace) -> int:
    try:
        changed = update_tip.update(REPO_ROOT)
    except update_tip.UpdateError as error:
        return fail(str(error))
    if changed:
        print("updated: " + ", ".join(changed))
    else:
        print("unchanged: locks already match the resolved candidate")
    return 0


def cmd_offline_graph_case(target: str | None) -> int:
    try:
        resolved = resolve_target(target)
    except shared_targets.UnsupportedTargetError as error:
        return fail(str(error), 2)
    try:
        result = bunbuild.offline_graph(REPO_ROOT, resolved)
    except (bunbuild.BunBuildError, toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    targets = result["offline_targets"]
    assert isinstance(targets, list)
    print(f"offline-graph ok: {resolved} built " + ", ".join(str(target) for target in targets))
    return 0


def cmd_cache_case(target: str | None, jobs_value: str | None) -> int:
    try:
        resolved = resolve_target(target)
    except shared_targets.UnsupportedTargetError as error:
        return fail(str(error), 2)
    try:
        jobs = int(jobs_value or "2")
        if jobs < 1:
            raise ValueError
    except ValueError:
        return fail("JOBS must be a positive integer", 2)
    try:
        report = cachecheck.cache_equivalence(REPO_ROOT, resolved, jobs)
    except (cachecheck.CacheCheckError, bunbuild.BunBuildError, toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    runs = report["runs"]
    assert isinstance(runs, dict)
    print(f"cache ok: {resolved} matched {report['reference_artifacts']} cache-off artifacts")
    for name, run in runs.items():
        print(f"  {name}: {json.dumps(run['events']['results'], sort_keys=True)}")
    return 0


def cmd_product_case(target: str | None) -> int:
    try:
        resolved = resolve_target(target)
    except shared_targets.UnsupportedTargetError as error:
        return fail(str(error), 2)
    try:
        facts = product.upstream_facts(REPO_ROOT)
        prepared = bunbuild.prepare_build(REPO_ROOT, resolved)
        build_dir = prepared["build_dir"]
        assert isinstance(build_dir, Path)
        executable = build_dir / "bun"
        if not executable.is_file():
            return fail(f"no built Bun executable at {executable}; run make build first")
        record = qualify.qualify(
            REPO_ROOT,
            resolved,
            executable,
            REPO_ROOT / ".work" / "qualify" / resolved,
            upstream_version=facts["version"].split("-dev.", 1)[0],
            revision=facts["revision"],
        )
    except (qualify.QualificationError, product.ProductError, bunbuild.BunBuildError, toolchain.ToolchainError, webkit.WebKitError, inventory.InventoryError, fetch.FetchInputsError, InputContractError, OSError) as error:
        return fail(str(error))
    checks = record["checks"]
    assert isinstance(checks, list)
    print(f"product ok: {resolved} passed {len(checks)} functional checks and binary inspection")
    return 0


def cmd_controller_test(args: argparse.Namespace) -> int:
    loader = unittest.TestLoader()
    case = args.case or "all"
    if case == "offline-graph":
        return cmd_offline_graph_case(os.environ.get("TARGET"))
    if case == "cache":
        return cmd_cache_case(os.environ.get("TARGET"), os.environ.get("JOBS"))
    if case == "product":
        return cmd_product_case(os.environ.get("TARGET"))
    if case == "all":
        suite = loader.discover(str(REPO_ROOT / "tests"), pattern="test_*.py")
    else:
        module_name = f"tests.test_{case.replace('-', '_')}"
        try:
            suite = loader.loadTestsFromName(module_name)
        except (ImportError, AttributeError) as error:
            return fail(f"unknown test case {case!r}: {error}", 2)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


def command_reference() -> str:
    lines = ["command reference:"]
    for command in COMMAND_SPECS:
        usage = command.name + "".join(f" [{option.name} {option.metavar}]" for option in command.options)
        lines.extend((f"  {usage}", f"      {command.description}", f"      example: build.py {command.example}"))
        for option in command.options:
            lines.append(f"      {option.name} {option.metavar}: {option.help} (default: {option.default})")
    return "\n".join(lines)


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(
        prog="build.py",
        description="Bun build-system controller",
        epilog=command_reference(),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    sub = result.add_subparsers(dest="command", required=True, title="commands")
    for spec in COMMAND_SPECS:
        child = sub.add_parser(spec.name, description=spec.description, epilog=f"example: build.py {spec.example}")
        for option in spec.options:
            child.add_argument(option.name, metavar=option.metavar, default=None, help=f"{option.help} (default: {option.default})")
    return result


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if arguments == []:
        parser().print_help()
        return 0
    args = parser().parse_args(arguments)
    if args.command == "fetch":
        try:
            args.target = resolve_target(args.target)
        except shared_targets.UnsupportedTargetError as error:
            return fail(str(error), 2)
        return cmd_fetch(args)
    if args.command == "doctor":
        try:
            args.target = resolve_target(args.target)
        except shared_targets.UnsupportedTargetError as error:
            return fail(str(error), 2)
        return cmd_doctor(args)
    if args.command in {"configure", "build", "package", "verify"}:
        try:
            args.target = resolve_target(args.target)
        except shared_targets.UnsupportedTargetError as error:
            return fail(str(error), 2)
        if args.command == "configure":
            return cmd_configure(args)
        if args.command == "package":
            return cmd_package(args)
        if args.command == "verify":
            return cmd_verify(args)
        return cmd_build(args)
    if args.command == "candidate-id":
        return cmd_candidate_id(args)
    if args.command == "release-preflight":
        return cmd_release_preflight(args)
    if args.command == "assemble":
        return cmd_assemble(args)
    if args.command == "update-tip":
        return cmd_update_tip(args)
    if args.command == "controller-test":
        return cmd_controller_test(args)
    return fail(f"unknown command {args.command}", 2)


def interrupted() -> int:
    print("interrupted: verified state is retained; re-running resumes", file=sys.stderr, flush=True)
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    os.kill(os.getpid(), signal.SIGINT)
    return 130


if __name__ == "__main__":
    try:
        STATUS = main()
    except KeyboardInterrupt:
        STATUS = interrupted()
    raise SystemExit(STATUS)
