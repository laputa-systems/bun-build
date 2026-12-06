"""The fleet CPU floor each release target is compiled for.

The floor is the owner platform standard's, kept machine-readable in
laputa-systems/stuff fleet/policy/platforms.toml: x86-64-v3 with ADX, AES-NI
and PCLMULQDQ; Armv8-A with the crypto extension (AES and SHA-2); apple-m1.
patches/bun/cpu-floor.patch sets the same flags in Bun's own driver, which
compiles Bun, WebKit and their dependencies.
"""

from __future__ import annotations

CFLAGS: dict[str, tuple[str, ...]] = {
    "x86_64-unknown-linux-musl": ("-march=x86-64-v3", "-madx", "-maes", "-mpclmul"),
    "aarch64-unknown-linux-musl": ("-march=armv8-a+crypto",),
    "aarch64-apple-darwin": ("-mcpu=apple-m1",),
}

RUSTFLAGS: dict[str, tuple[str, ...]] = {
    "x86_64-unknown-linux-musl": ("-C", "target-cpu=x86-64-v3", "-C", "target-feature=+adx,+aes,+pclmulqdq"),
    "aarch64-unknown-linux-musl": ("-C", "target-feature=+aes,+sha2"),
    "aarch64-apple-darwin": ("-C", "target-cpu=apple-m1"),
}


class CpuFloorError(Exception):
    pass


def cflags(triple: str) -> list[str]:
    try:
        return list(CFLAGS[triple])
    except KeyError:
        raise CpuFloorError(f"no CPU floor for {triple}") from None


def rustflags(triple: str) -> list[str]:
    try:
        return list(RUSTFLAGS[triple])
    except KeyError:
        raise CpuFloorError(f"no CPU floor for {triple}") from None
