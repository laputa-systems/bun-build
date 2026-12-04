"""Register Alpine's musl C++ runtime with the musl loader on a glibc runner.

Upstream's bun-linux-*-musl bootstrap links libstdc++.so.6 and libgcc_s.so.1
built for musl, which glibc runners do not ship. The libraries go in musl's
search path only, so glibc programs never load them. Remove this when the
bootstrap Bun input is retired (roadmap B10) or the fleet provisions musl
shared libraries on glibc hosts (stuff STUF-117).
"""

from __future__ import annotations

import argparse
import platform
import subprocess
import tarfile
import tempfile
from pathlib import Path

from buildlib import locks

ALPINE = "https://dl-cdn.alpinelinux.org/alpine/v3.24/main"
PINS: dict[str, tuple[tuple[str, int, str], ...]] = {
    "aarch64": (
        ("libgcc-15.2.0-r5.apk", 66323, "369aaa6e9d099a737bad6dd3e6c2fe7bb1547ca26d22b94ee0411228f709b403"),
        ("libstdc++-15.2.0-r5.apk", 908984, "2302e766d4e4926038ec166ecb85837ee884576115236ddb565e3a5fca4a11d7"),
    ),
    "x86_64": (
        ("libgcc-15.2.0-r5.apk", 80348, "393dcd32629f06d7d85409c272d142d0c082772d10b87ef55ee82f47de3be637"),
        ("libstdc++-15.2.0-r5.apk", 961295, "14c987b556f5385a5db18376e788c75f37d85321b8dc1920d926ea7daac1d6f6"),
    ),
}
LIBRARIES = ("libstdc++.so.6", "libgcc_s.so.1")
MUSL_DEFAULT_PATH = ("/lib", "/usr/local/lib", "/usr/lib")


def install(arch: str, runtime: Path) -> None:
    if arch not in PINS:
        raise SystemExit(f"musl-runtime: no musl C++ runtime pinned for {arch}")
    runtime.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as scratch:
        for name, size, sha256 in PINS[arch]:
            item = locks.Input(name=name, version=name, sha256=sha256, size=size, urls=(f"{ALPINE}/{arch}/{name}",))
            archive = locks.fetch_input(item, Path(scratch) / name)
            with tarfile.open(archive, "r:gz") as apk:
                for member in apk.getmembers():
                    parts = Path(member.name).parts
                    if parts[:2] == ("usr", "lib") and len(parts) == 3 and (member.isfile() or member.issym()):
                        member.name = parts[2]
                        apk.extract(member, runtime, filter="data")
    missing = [name for name in LIBRARIES if not (runtime / name).exists()]
    if missing:
        raise SystemExit(f"musl-runtime: the pinned packages provide no {', '.join(missing)}")


def register(arch: str, runtime: Path) -> None:
    path_file = Path(f"/etc/ld-musl-{arch}.path")
    entries = path_file.read_text().split() if path_file.exists() else list(MUSL_DEFAULT_PATH)
    if str(runtime) in entries:
        return
    subprocess.run(["sudo", "tee", str(path_file)], input="\n".join([*entries, str(runtime)]) + "\n",
                   text=True, stdout=subprocess.DEVNULL, check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path, help="directory to hold the musl C++ runtime")
    args = parser.parse_args()
    arch = platform.machine()
    runtime = args.runtime.resolve()
    install(arch, runtime)
    register(arch, runtime)


if __name__ == "__main__":
    main()
