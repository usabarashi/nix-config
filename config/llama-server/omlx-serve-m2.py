#!/usr/bin/env python3
"""Apple M2 Pro tuned launcher for oMLX.

1. Keeps stock MLX quantized_matmul for B=8 verify (avoids +37% slower
   M3-Ultra verify_qmm on 16-core G14 GPUs).
2. Sets DFlash _KEPT_REQUESTS = 0 so finished requests do not retain
   idle drafter contexts in unified memory.
"""
import sys

try:
    import omlx.patches.qwen35_verify_qmm as qv

    qv.apply_verify_qmm_patch = lambda: False
    qv.set_verify_qmm_armed = lambda flag, **kw: None
except Exception as exc:
    print(f"omlx-serve-m2: verify_qmm hook skipped: {exc}", file=sys.stderr, flush=True)

try:
    import omlx.speculative.dflash.drafter as dfd

    if hasattr(dfd, "_KEPT_REQUESTS"):
        dfd._KEPT_REQUESTS = 0
except Exception as exc:
    print(f"omlx-serve-m2: dflash hook skipped: {exc}", file=sys.stderr, flush=True)

from omlx.cli import main

if __name__ == "__main__":
    sys.exit(main())
