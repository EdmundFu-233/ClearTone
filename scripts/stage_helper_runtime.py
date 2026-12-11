#!/usr/bin/env python3
"""Stage only the supported macOS helper runtime into an app bundle.

The source runtime is a working directory: setup-helper.sh installs Node and
npm dependencies there, and desktop sync can leave conflict copies behind.
Never edit that source tree.  Build a clean copy from an allowlist instead.
"""

import argparse
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile


API_FILES = (
    "app.js",
    "main.js",
    "server.js",
    "generateConfig.js",
    "ct_health.js",
    "package.json",
    "package-lock.json",
    "pnpm-lock.yaml",
    "LICENSE",
)
API_DIRECTORIES = (
    "module",
    "util",
    "plugins",
    "public",
    "data",
    "node_modules",
)
CONFLICT_COPY = re.compile(r" \d+(?=\.|$)")


class RuntimeErrorForBuild(Exception):
    pass


def is_sync_conflict_copy(name):
    """Match names such as `node 2`, `index 2.js`, and `index.d 2.ts`."""
    return CONFLICT_COPY.search(name) is not None


def should_skip(name):
    return is_sync_conflict_copy(name) or name == ".DS_Store" or name.startswith("._")


def copy_file(source, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    if source.is_symlink() or not source.is_file():
        raise RuntimeErrorForBuild(f"需要普通文件：{source}")
    # copyfile + copymode deliberately does not copy desktop/File Provider xattrs.
    shutil.copyfile(str(source), str(destination))
    shutil.copymode(str(source), str(destination))


def copy_tree(source, destination, skipped):
    destination.mkdir(parents=True, exist_ok=True)
    for entry in sorted(os.scandir(str(source)), key=lambda item: item.name):
        source_path = Path(entry.path)
        target_path = destination / entry.name
        if should_skip(entry.name):
            skipped.append(source_path)
            continue
        if entry.is_symlink():
            target_path.symlink_to(os.readlink(entry.path))
        elif entry.is_dir(follow_symlinks=False):
            copy_tree(source_path, target_path, skipped)
        elif entry.is_file(follow_symlinks=False):
            copy_file(source_path, target_path)
        else:
            raise RuntimeErrorForBuild(f"不支持的运行时文件类型：{source_path}")


def remove_path(path):
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(str(path))


def validate_source(source):
    node = source / "bin/node"
    if node.is_symlink() or not node.is_file() or not os.access(str(node), os.X_OK):
        raise RuntimeErrorForBuild(
            f"缺少可执行的正式 Node 运行时：{node}；请先运行 scripts/setup-helper.sh"
        )
    for name in API_FILES:
        path = source / "api" / name
        if path.is_symlink() or not path.is_file():
            raise RuntimeErrorForBuild(f"辅助进程业务文件不完整，缺少 {path}")
    for name in API_DIRECTORIES:
        path = source / "api" / name
        if not path.is_dir() or path.is_symlink():
            raise RuntimeErrorForBuild(f"辅助进程目录不完整，缺少 {path}")


def runtime_manifest(runtime):
    files = 0
    symlinks = 0
    byte_count = 0
    for root, directory_names, file_names in os.walk(str(runtime), followlinks=False):
        for name in directory_names + file_names:
            path = Path(root) / name
            if path.is_symlink():
                symlinks += 1
            elif path.is_file():
                files += 1
                byte_count += path.stat().st_size
    return files, symlinks, byte_count


def format_size(byte_count):
    units = ("B", "KiB", "MiB", "GiB")
    value = float(byte_count)
    for unit in units:
        if value < 1024 or unit == units[-1]:
            return f"{value:.1f} {unit}"
        value /= 1024
    return f"{byte_count} B"


def validate_runtime(runtime):
    if not runtime.is_dir() or runtime.is_symlink():
        raise RuntimeErrorForBuild(f"不是有效的 HelperRuntime 目录：{runtime}")
    if {path.name for path in runtime.iterdir()} != {"bin", "api"}:
        raise RuntimeErrorForBuild(f"HelperRuntime 顶层只能包含 bin/api：{runtime}")
    bin_entries = list((runtime / "bin").iterdir())
    if [path.name for path in bin_entries] != ["node"]:
        raise RuntimeErrorForBuild(
            f"bin 只能包含正式 node，实际为：{sorted(path.name for path in bin_entries)}"
        )
    node = runtime / "bin/node"
    if node.is_symlink() or not node.is_file() or not os.access(str(node), os.X_OK):
        raise RuntimeErrorForBuild(f"包内 node 缺失、不是普通文件或不可执行：{node}")

    expected_api = set(API_FILES + API_DIRECTORIES)
    actual_api = {path.name for path in (runtime / "api").iterdir()}
    if actual_api != expected_api:
        raise RuntimeErrorForBuild(
            "api 内容不符合允许清单；"
            f"缺少={sorted(expected_api - actual_api)}，多出={sorted(actual_api - expected_api)}"
        )
    for path in runtime.rglob("*"):
        if any(should_skip(part) for part in path.relative_to(runtime).parts):
            raise RuntimeErrorForBuild(f"包内仍有同步副本或元数据：{path}")
    return runtime_manifest(runtime)


def stage_runtime(source, destination):
    source = source.resolve()
    # Do not resolve the final destination: if a stale build product contains a
    # symlink, staging must replace that link rather than write through it.
    destination = Path(os.path.abspath(str(destination)))
    validate_source(source)
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(
        tempfile.mkdtemp(prefix=".HelperRuntime-stage-", dir=str(destination.parent))
    )
    backup = destination.with_name(f".{destination.name}.old-{os.getpid()}")
    skipped = []
    try:
        (staging / "bin").mkdir()
        (staging / "api").mkdir()
        copy_file(source / "bin/node", staging / "bin/node")
        for name in API_FILES:
            copy_file(source / "api" / name, staging / "api" / name)
        for name in API_DIRECTORIES:
            copy_tree(source / "api" / name, staging / "api" / name, skipped)
        manifest = validate_runtime(staging)

        remove_path(backup)
        had_destination = destination.exists() or destination.is_symlink()
        if had_destination:
            os.replace(str(destination), str(backup))
        try:
            os.replace(str(staging), str(destination))
        except Exception:
            if had_destination and backup.exists():
                os.replace(str(backup), str(destination))
            raise
        remove_path(backup)
        return manifest, skipped
    finally:
        remove_path(staging)
        remove_path(backup)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--source", type=Path, help="源 HelperRuntime（只读）")
    group.add_argument("--check", type=Path, help="只校验已 staging 的 HelperRuntime")
    parser.add_argument("--destination", type=Path, help="App Resources 内的目标目录")
    args = parser.parse_args(argv)
    try:
        if args.source:
            if not args.destination:
                parser.error("--source 需要同时提供 --destination")
            manifest, skipped = stage_runtime(args.source, args.destination)
            destination = args.destination
            if skipped:
                print(f"已跳过 {len(skipped)} 个同步副本/元数据项（源目录未修改）。")
        else:
            if args.destination:
                parser.error("--check 不能与 --destination 合用")
            manifest = validate_runtime(args.check)
            destination = args.check
        files, symlinks, byte_count = manifest
        print(
            f"HelperRuntime 就绪：{files} 个文件，{symlinks} 个符号链接，"
            f"{format_size(byte_count)}；路径 {destination}"
        )
        return 0
    except RuntimeErrorForBuild as error:
        print(f"HelperRuntime 错误：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
