from __future__ import annotations

import struct
import tarfile
import zipfile
from pathlib import Path

from buildlib import locks

from buildsys.lockmodel import InputContractError, input_filename

ARCHITECTURES = {
    "aarch64-apple-darwin": ("macho", 0x0100000C),
    "aarch64-unknown-linux-musl": ("elf", 183),
    "x86_64-unknown-linux-musl": ("elf", 62),
}


def binary_architectures(data: bytes) -> set[tuple[str, int]]:
    if len(data) < 32:
        raise InputContractError("executable is too short to identify")
    if data[:4] == b"\x7fELF":
        if data[4] != 2 or data[5] != 1:
            raise InputContractError("executable is not a 64-bit little-endian ELF")
        return {("elf", data[18] | (data[19] << 8))}
    if data[:4] == b"\xcf\xfa\xed\xfe":
        return {("macho", struct.unpack_from("<I", data, 4)[0])}
    if data[:4] in {b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}:
        count = struct.unpack_from(">I", data, 4)[0]
        width = 32 if data[:4] == b"\xca\xfe\xba\xbf" else 20
        needed = 8 + count * width
        if count == 0 or len(data) < needed:
            raise InputContractError("fat Mach-O header is truncated")
        return {
            ("macho", struct.unpack_from(">i", data, 8 + index * width)[0])
            for index in range(count)
        }
    raise InputContractError("executable is neither a Mach-O nor a 64-bit ELF")


def executable_names(item: locks.Input) -> set[str]:
    if item.role == "bootstrap":
        return {"bun"}
    if item.role == "oracle":
        return {"ninja"}
    if item.role == "tool":
        canonical = "kache-engine" if item.name.startswith("kache-engine-") else "kache"
        return {canonical, input_filename(item.url).removesuffix(".tar.xz")}
    if item.role == "toolchain" and item.extra.get("package") in {"rustc", "cargo"}:
        return {str(item.extra["package"])}
    return set()


def archive_program_bytes(path: Path, names: set[str]) -> list[bytes]:
    found: list[bytes] = []
    if path.suffix == ".zip":
        try:
            with zipfile.ZipFile(path) as archive:
                for info in archive.infolist():
                    if not info.is_dir() and info.filename.rsplit("/", 1)[-1] in names:
                        found.append(archive.read(info)[:64])
        except zipfile.BadZipFile as error:
            raise InputContractError(f"{path.name}: not a readable zip archive") from error
    else:
        try:
            with tarfile.open(path, "r:*") as archive:
                for member in archive:
                    if member.isfile() and member.name.rsplit("/", 1)[-1] in names:
                        stream = archive.extractfile(member)
                        if stream is not None:
                            found.append(stream.read(64))
        except tarfile.TarError as error:
            raise InputContractError(f"{path.name}: not a readable tar archive") from error
    if not found:
        raise InputContractError(f"{path.name}: no executable named {sorted(names)}")
    return found


def validate_input_architecture(item: locks.Input, path: Path) -> None:
    names = executable_names(item)
    if item.target is None or not names:
        return
    expected = ARCHITECTURES[item.target]
    errors = []
    actual: set[tuple[str, int]] = set()
    for data in archive_program_bytes(path, names):
        try:
            actual.update(binary_architectures(data))
        except InputContractError as error:
            errors.append(str(error))
    if expected not in actual:
        detail = f"; non-binary candidates: {sorted(set(errors))}" if errors else ""
        raise InputContractError(
            f"{item.name}: executable architectures {sorted(actual)} lack {item.target} {expected[0]}/{expected[1]}{detail}"
        )
