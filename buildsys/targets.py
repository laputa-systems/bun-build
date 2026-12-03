from __future__ import annotations

from buildlib.targets import (
    TARGETS,
    TRIPLES,
    UnsupportedTargetError,
    native_target,
    target_for_triple,
)

SUPPORTED_TRIPLES = TRIPLES

__all__ = [
    "SUPPORTED_TRIPLES",
    "TARGETS",
    "UnsupportedTargetError",
    "native_target",
    "target_for_triple",
]
