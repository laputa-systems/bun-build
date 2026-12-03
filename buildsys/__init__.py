from __future__ import annotations

import importlib.util

if importlib.util.find_spec("buildlib") is None:
    raise ModuleNotFoundError(
        "buildlib is unavailable: run controllers through 'sh bootstrap/buildlib-run --' "
        "or 'uv run --frozen', which provide the pinned laputa-buildlib wheel"
    )
