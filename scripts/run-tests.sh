#!/bin/bash
# 离线单元测试。先构建 App 的 Swift 模块，再构建测试 target。
# 用法：./scripts/run-tests.sh [--no-build] [XCTest 类名 ...]（不传类名则跑全部）
set -euo pipefail
cd "$(dirname "$0")/.."

# 默认每次都重新构建。之前只在 bundle 缺失时构建，于是改了源码再跑测试
# 拿到的是**上一次的**结果 —— 绿色的测试可能根本没测新代码。
BUILD=1
if [ "${1:-}" = "--no-build" ]; then
  BUILD=0
  shift
fi

if [ "$BUILD" = "1" ]; then
  xcodebuild -project ClearTone.xcodeproj -target ClearTone \
    -configuration Debug build CODE_SIGNING_ALLOWED=NO >/dev/null
  xcodebuild -project ClearTone.xcodeproj -target ClearToneTests \
    -configuration Debug build CODE_SIGNING_ALLOWED=NO >/dev/null
fi

if [ ! -d build/Debug/ClearToneTests.xctest ]; then
  echo "build/Debug/ClearToneTests.xctest 不存在，先构建一次" >&2
  exit 1
fi

# 同步桌面可能在清理属性后立刻写回 FinderInfo。在独立临时目录签名和运行同一副本，
# 保留原始构建产物，也避免多个测试进程同时改写一份签名。
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cleartone-tests-XXXXXX")"
cleanup() { rm -rf "$TEST_ROOT"; }
trap cleanup EXIT
TEST_BUNDLE="$TEST_ROOT/ClearToneTests.xctest"
ditto --norsrc --noextattr build/Debug/ClearToneTests.xctest "$TEST_BUNDLE"
if ! SIGN_LOG="$(codesign --force --sign - "$TEST_BUNDLE" 2>&1)"; then
  printf '测试包签名失败，尚未运行 XCTest\n%s\n' "$SIGN_LOG" >&2
  exit 1
fi

# 持久化隔离。
#
# `PersistenceStore.storageRoot` 是 `static let`（只求值一次），所以隔离必须
# 在**进程启动前**由环境变量决定。之前由两个测试类各自 `setenv` 了不同的目录，
# 另一个静默无效；而 `DemoAudioGeneratorTests` 压根不隔离，直接删改开发者真实
# App 目录下的 tone_440.wav（同一个文件正被其它测试的 AVPlayer 打开）。
# 现在一个环境变量管住全部：queue.json、settings、测试音频。
export CLEARTONE_TEST_STORAGE_DIR="$TEST_ROOT/storage"
mkdir "$CLEARTONE_TEST_STORAGE_DIR"

LOG="$(mktemp -t cleartone-xctest)"

STATUS=0
TOTAL_CASES=0
if [ "$#" -eq 0 ]; then
  set +e
  xcrun xctest "$TEST_BUNDLE" >> "$LOG" 2>&1
  STATUS=$?
  set -e
  TOTAL_CASES=$(grep -c "^Test Case .* started\\." "$LOG" || true)
else
  # 一个 -XCTest 只接受一个选择器。逐个运行才能覆盖命令行里的每一个类，
  # 并能识别「选择器拼错、0 个用例但进程仍返回 0」的假绿。
  for SELECTOR in "$@"; do
    SELECTOR_LOG="$(mktemp -t cleartone-xctest-selector)"
    set +e
    xcrun xctest -XCTest "$SELECTOR" "$TEST_BUNDLE" > "$SELECTOR_LOG" 2>&1
    SELECTOR_STATUS=$?
    set -e
    cat "$SELECTOR_LOG" >> "$LOG"
    SELECTOR_CASES=$(grep -c "^Test Case .* started\\." "$SELECTOR_LOG" || true)
    TOTAL_CASES=$((TOTAL_CASES + SELECTOR_CASES))
    if [ "$SELECTOR_STATUS" -ne 0 ]; then
      STATUS="$SELECTOR_STATUS"
    elif [ "$SELECTOR_CASES" -eq 0 ]; then
      echo "选择器 '$SELECTOR' 没有匹配到任何 XCTest 用例" >> "$LOG"
      STATUS=1
    fi
    rm -f "$SELECTOR_LOG"
  done
fi

if [ "$TOTAL_CASES" -eq 0 ] && [ "$STATUS" -eq 0 ]; then
  STATUS=1
fi
echo "XCTest 实际执行：$TOTAL_CASES 项"
if [ "$STATUS" -ne 0 ] && [ "$TOTAL_CASES" -eq 0 ]; then
  echo "⚠️  没有执行到测试用例，这次运行不能视为通过"
fi
# 跳过数必须显式报出来：XCTSkip 会让用例「不失败」，
# 一次 6 条全跳过的运行和一次全绿在默认输出里长得一模一样。
SKIPPED=$(grep -c "was skipped" "$LOG" || true)
if [ "${SKIPPED:-0}" -gt 0 ]; then
  echo "⚠️  $SKIPPED 处被 XCTSkip 跳过（环境原因），别把这次运行当成全绿"
  grep -m 20 "was skipped" "$LOG" | sed 's/^/   /'
fi

if [ "$STATUS" -ne 0 ]; then
  echo "--- 失败详情 ---"
  grep -m 40 -E "error:|failed \(|选择器|没有执行到测试用例" "$LOG" || tail -20 "$LOG"
  echo "--- 完整日志：$LOG"
  exit "$STATUS"
fi
rm -f "$LOG"
