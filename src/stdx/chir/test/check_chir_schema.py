#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Check that the installed compiler schema supports the CHIR nodes used here."""

import os
import re
import sys
from pathlib import Path


def main():
    sdk = os.environ.get("CANGJIE_HOME")
    if not sdk:
        print("check_chir_schema: CANGJIE_HOME is not set", file=sys.stderr)
        return 1
    schema = Path(sdk) / "schema" / "StdxChirFormat.fbs"
    if not schema.is_file():
        print(f"check_chir_schema: compiler SDK schema not found: {schema}", file=sys.stderr)
        return 1
    text = re.sub(r"//[^\n]*|/\*.*?\*/", "", schema.read_text(encoding="utf-8"), flags=re.S)
    enum = re.search(r"enum\s+CHIRExprKind\s*:\s*\w+\s*\{([^}]*)\}", text, re.S)
    if not enum or not re.search(r"\bTryVArrayBuilder\b", enum.group(1)):
        print(
            "check_chir_schema: this stdx.chir requires a compiler SDK with TryVArrayBuilder. "
            "Build/install cangjie_compiler MR !2542 (compiler#1487) before building this package: "
            "https://gitcode.com/Cangjie/cangjie_compiler/merge_requests/2542",
            file=sys.stderr,
        )
        return 1
    print("check_chir_schema: compiler SDK supports TryVArrayBuilder")
    return 0


if __name__ == "__main__":
    sys.exit(main())
