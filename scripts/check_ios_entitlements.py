#!/usr/bin/env python3
"""Validate entitlements embedded in an iOS app and every bundled appex.

`codesign -d --entitlements :-` writes the entitlement plist to stdout.  Parse
that byte stream with plistlib (XML and binary plists both work); never infer
entitlements by searching XML text.  Empty output from a successfully inspected
signature means a signed component with no entitlement blob, not unsigned code.
"""

import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import sys


ALLOWED_ENTITLEMENTS = {
    "application-identifier",
    "com.apple.application-identifier",
    "team-identifier",
    "com.apple.developer.team-identifier",
    "com.apple.security.get-task-allow",
    "get-task-allow",
}
UNSIGNED_MARKERS = (
    "code object is not signed at all",
    "code object is not signed",
)


class EntitlementCheckError(Exception):
    pass


def read_embedded_entitlements(bundle, codesign):
    """Return (status, dictionary), where status is signed/empty/unsigned."""
    result = subprocess.run(
        [codesign, "-d", "--entitlements", ":-", str(bundle)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        diagnostic = (result.stderr + result.stdout).decode("utf-8", "replace").strip()
        if any(marker in diagnostic.lower() for marker in UNSIGNED_MARKERS):
            return "unsigned", {}
        raise EntitlementCheckError(
            f"codesign 无法检查 {bundle}（退出码 {result.returncode}）："
            f"{diagnostic or '没有诊断输出'}"
        )

    blob = result.stdout.strip()
    if not blob:
        return "empty", {}
    try:
        entitlements = plistlib.loads(blob)
    except Exception as error:
        preview = blob[:160].decode("utf-8", "replace")
        raise EntitlementCheckError(
            f"{bundle} 的 entitlement 输出不可解析为 plist：{error}；输出开头={preview!r}"
        ) from error
    if not isinstance(entitlements, dict):
        raise EntitlementCheckError(
            f"{bundle} 的 entitlement plist 顶层必须是字典，实际为 "
            f"{type(entitlements).__name__}"
        )
    return ("empty" if not entitlements else "signed"), entitlements


def components_for(app):
    if not app.is_dir():
        raise EntitlementCheckError(f"iOS App 不存在：{app}")
    appexes = sorted(
        (path for path in app.rglob("*.appex") if path.is_dir()),
        key=lambda path: path.relative_to(app).as_posix(),
    )
    return [(app, "主 App")] + [
        (path, f"App Extension {path.relative_to(app).as_posix()}") for path in appexes
    ]


def check_application(app, require_signed=False, codesign="codesign"):
    results = []
    errors = []
    for bundle, label in components_for(app):
        try:
            status, entitlements = read_embedded_entitlements(bundle, codesign)
            relative = "." if bundle == app else bundle.relative_to(app).as_posix()
            if status == "unsigned":
                message = f"[未签名] {label}（{relative}）"
                if require_signed:
                    raise EntitlementCheckError(message + "：此构建要求每个组件都有签名")
                print(message + "：允许未签名设备/IPA 构建，跳过 entitlement 白名单检查。")
            else:
                bad = sorted(set(entitlements) - ALLOWED_ENTITLEMENTS)
                if bad:
                    raise EntitlementCheckError(
                        f"{label}（{relative}）包含 Personal Team 不应申请的 entitlement："
                        f"{bad}；实际={sorted(entitlements)}"
                    )
                if status == "empty":
                    print(f"[空 entitlement] {label}（{relative}）：{{}}，检查通过。")
                else:
                    print(
                        f"[已签名] {label}（{relative}）："
                        f"{sorted(entitlements)}，检查通过。"
                    )
            results.append((relative, status, entitlements))
        except EntitlementCheckError as error:
            errors.append(str(error))
            print(f"错误：{error}", file=sys.stderr)
    if errors:
        raise EntitlementCheckError(f"{len(errors)} 个签名组件未通过 entitlement 检查")
    return results


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="构建产物的 .app 路径")
    parser.add_argument(
        "--require-signed",
        action="store_true",
        help="主 App 或任一 appex 未签名时失败（模拟器构建使用）",
    )
    args = parser.parse_args(argv)
    codesign = os.environ.get("CT_CODESIGN", "codesign")
    try:
        results = check_application(
            args.app.resolve(), require_signed=args.require_signed, codesign=codesign
        )
    except EntitlementCheckError as error:
        print(f"iOS entitlement 检查失败：{error}", file=sys.stderr)
        return 1
    signed = sum(status != "unsigned" for _, status, _ in results)
    print(
        f"iOS entitlement 汇总：{len(results)} 个组件（主 App + appex），"
        f"{signed} 个有签名，{len(results) - signed} 个未签名。"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
