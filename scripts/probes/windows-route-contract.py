#!/usr/bin/env python3
"""Check every Qt-provider route has a Rust helper dispatcher arm.

The Qt provider calls request() directly with literals, or passes a literal
route into toggleSub().  Keep those two forms explicit; scanning every string
would mistake cache-invalidation prefixes such as "/album" for route calls.
QR image creation is a local/Apple-only exception and is listed explicitly.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
QT_PROVIDERS = (
    ROOT / "windows/src/ClearTone/Providers/Netease/NeteaseProvider.cpp",
    ROOT / "windows/src/ClearTone/Providers/Netease/NeteaseSocialProvider.cpp",
)
RUST_ROUTES = ROOT / "windows/helper/src/routes.rs"
LOCAL_EXCEPTIONS = {"/login/qr/create"}

DIRECT = re.compile(r'request\(\s*QStringLiteral\("(/[^"]+)"\)')
TOGGLE = re.compile(r'toggleSub\(\s*QStringLiteral\("(/[^"]+)"\)')
RUST_ARM = re.compile(r'^\s*"(/[^"]+)"(?:\s*\|\s*"(/[^"]+)")?\s*=>')


def qt_routes():
    result = set()
    for path in QT_PROVIDERS:
        source = path.read_text()
        for pattern in (DIRECT, TOGGLE):
            result.update(pattern.findall(source))
    return result


def rust_routes():
    result = set()
    in_match = False
    for line in RUST_ROUTES.read_text().splitlines():
        if "match route" in line:
            in_match = True
            continue
        if not in_match:
            continue
        match = RUST_ARM.match(line)
        if match:
            result.update(value for value in match.groups() if value)
        elif line == "}":
            break
    return result


def main():
    qt = qt_routes()
    rust = rust_routes()
    missing = sorted(qt - rust - LOCAL_EXCEPTIONS)
    print(f"Qt provider routes: {len(qt)}")
    print(f"Rust dispatched routes: {len(rust)}")
    if missing:
        print("Rust helper 缺少 Qt Provider 路由:", file=sys.stderr)
        for route in missing:
            print(f"  {route}", file=sys.stderr)
        return 1
    print("契约通过：Qt 直接调用、toggleSub 动态调用均已登记；QR 本地特例除外。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
