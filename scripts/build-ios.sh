#!/bin/bash
# iOS 不需要 Node / npm。--ipa 生成供侧载工具重新签名的未签名设备包。
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:---simulator}"
case "$MODE" in
  --simulator) SDK=iphonesimulator; DESTINATION='generic/platform=iOS Simulator'; CONFIG=Debug ;;
  --device) SDK=iphoneos; DESTINATION='generic/platform=iOS'; CONFIG=Debug ;;
  --ipa) SDK=iphoneos; DESTINATION='generic/platform=iOS'; CONFIG=Release ;;
  *) echo "用法：$0 [--simulator|--device|--ipa]" >&2; exit 2 ;;
esac
xcodegen generate
OUTPUT="$PWD/build/iOS"
mkdir -p "$OUTPUT"
# 避开桌面 File Provider 的扩展属性；保留编译缓存加速后续构建。
DERIVED="${TMPDIR:-/tmp}/cleartone-ios-${SDK}-${CONFIG}"
LOG="$OUTPUT/build-${SDK}-${CONFIG}.log"
SIGNING=(CODE_SIGNING_ALLOWED=NO)
if [ "$SDK" = iphonesimulator ]; then
  # 模拟器需要本地签名来获得标准应用身份，否则 SecItem 可能返回 -34018。
  SIGNING=(CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-)
fi
if ! xcodebuild -project ClearTone.xcodeproj -scheme ClearToneiOS \
  -configuration "$CONFIG" -sdk "$SDK" -destination "$DESTINATION" \
  -derivedDataPath "$DERIVED" build "${SIGNING[@]}" > "$LOG" 2>&1; then
  tail -80 "$LOG" >&2
  exit 1
fi
APP="$DERIVED/Build/Products/${CONFIG}-${SDK}/ClearToneiOS.app"
# 主 App 与每个 appex 必须分别读取签名里的 entitlement；不能只看主 App，
# 否则 Widget 误加 App Group / iCloud 会被漏掉。设备与 IPA 允许未签名产物，
# 模拟器要求 ad-hoc 签名完整。空 entitlement、未签名与不可解析输出分别报告。
ENTITLEMENT_OPTIONS=()
if [ "$SDK" = iphonesimulator ]; then
  ENTITLEMENT_OPTIONS=(--require-signed)
fi
python3 scripts/check_ios_entitlements.py "$APP" \
  ${ENTITLEMENT_OPTIONS[@]+"${ENTITLEMENT_OPTIONS[@]}"}
if [ "$MODE" = --ipa ]; then
  STAGING="$(mktemp -d "${TMPDIR:-/tmp}/cleartone-ipa-XXXXXX")"
  trap 'rm -rf "$STAGING"' EXIT
  mkdir -p "$STAGING/Payload"
  ditto --norsrc --noextattr "$APP" "$STAGING/Payload/ClearToneiOS.app"
  ditto -c -k --norsrc --noextattr "$STAGING" "$OUTPUT/ClearTone-unsigned.ipa"
  echo "未签名 IPA：$OUTPUT/ClearTone-unsigned.ipa"
else
  echo "构建成功：$APP"
fi
# 验证实际打包产物：不允许把桌面 helper 或申请额外 capability 的 entitlement 混入。
VERSION=$(awk '$1 == "MARKETING_VERSION:" { print $2; exit }' project.yml)
BUILD_NUMBER=$(awk '$1 == "CURRENT_PROJECT_VERSION:" { print $2; exit }' project.yml)
python3 - "$APP" "$VERSION" "$BUILD_NUMBER" <<'PY'
import pathlib, plistlib, re, sys
app = pathlib.Path(sys.argv[1])
info = plistlib.loads((app / 'Info.plist').read_bytes())
assert info['CFBundleSupportedPlatforms'][0] in ('iPhoneOS', 'iPhoneSimulator')
assert info.get('UIBackgroundModes') == ['audio']
ats = info.get('NSAppTransportSecurity') or {}
assert ats.get('NSAllowsArbitraryLoads') is False, ats
assert not (app / 'HelperRuntime').exists()
assert not list(app.rglob('node_modules'))
assert not list(app.rglob('*.entitlements'))
conflict_copies = sorted(
    p.relative_to(app).as_posix() for p in app.rglob('*')
    if any(re.search(r' \d+(?=\.|$)', part) for part in p.relative_to(app).parts)
)
assert not conflict_copies, f'iOS 包内不得有同步冲突副本: {conflict_copies[:20]}'

# Widget 是唯一允许的扩展；它不建 App Group、不申请任何额外 entitlement，
# 只靠主 App 的 URL scheme 做跳转。多出任何其它 .appex 都视为打包事故。
appexes = sorted(p.relative_to(app).as_posix() for p in app.rglob('*.appex'))
assert appexes == ['PlugIns/ClearToneWidget.appex'], appexes
widget_info = plistlib.loads((app / 'PlugIns/ClearToneWidget.appex/Info.plist').read_bytes())
assert widget_info['NSExtension']['NSExtensionPointIdentifier'] == 'com.apple.widgetkit-extension'
assert not list((app / 'PlugIns/ClearToneWidget.appex').rglob('node_modules'))

# 版本号必须来自 build setting，而不是 XcodeGen 的 `1.0` 默认值
version, build_number = sys.argv[2:]
assert version and info.get('CFBundleShortVersionString') == version, info.get('CFBundleShortVersionString')
assert widget_info.get('CFBundleShortVersionString') == info['CFBundleShortVersionString'], widget_info
assert build_number and info.get('CFBundleVersion') == build_number, info.get('CFBundleVersion')
assert widget_info.get('CFBundleVersion') == build_number, widget_info

print('iOS 包检查通过：无 Node/同步副本、仅 Widget 扩展、后台模式仅 audio。')
PY
