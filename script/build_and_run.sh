#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
APP_NAME="WaifuX"
BUNDLE_ID="com.waifux.app"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Keep local build products out of Spotlight/Launchpad indexing while preserving
# DerivedData across rebuilds.  Finder/Spotlight treats ".noindex" directories as
# non-indexed, so build app copies will not appear as duplicate Launchpad icons.
BUILD_DIR="${WAIFUX_BUILD_DIR:-$ROOT_DIR/build.noindex}"
DERIVED_DATA="$BUILD_DIR/DerivedData"
CONFIGURATION="${WAIFUX_CONFIGURATION:-Release}"
APP_BUNDLE="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
BUILD_LOG="$BUILD_DIR/build_and_run.log"
VERIFY_LOG="$BUILD_DIR/codesign_verify.log"
LOCAL_APP_ENTITLEMENTS="$BUILD_DIR/local-run-app.entitlements"

mkdir -p "$BUILD_DIR"

# Some SwiftPM binary artifacts generated before the .noindex migration keep an
# absolute reference to build/DerivedData. Keep that legacy path as a symlink so
# the cache remains reusable without moving app bundles back into an indexed dir.
LEGACY_DERIVED_DATA="$ROOT_DIR/build/DerivedData"
if [[ "$DERIVED_DATA" != "$LEGACY_DERIVED_DATA" && ! -e "$LEGACY_DERIVED_DATA" ]]; then
  mkdir -p "$(dirname "$LEGACY_DERIVED_DATA")"
  ln -s "$(python3 - <<PY
import os
print(os.path.relpath("$DERIVED_DATA", os.path.dirname("$LEGACY_DERIVED_DATA")))
PY
)" "$LEGACY_DERIVED_DATA"
fi

# 读取仓库根目录 VERSION，作为本地构建的单一版本来源。
# 作用域：仅影响当前脚本触发的 xcodebuild 命令，不改写仓库里的 xcodeproj。
# 调用方：run/debug/logs/telemetry/verify 五种本地运行模式共享。
# 失败处理：VERSION 缺失时立即失败，避免产物版本号回退到过期 xcodeproj 配置。
read_version() {
  tr -d '[:space:]' < "$ROOT_DIR/VERSION"
}

# 停止当前用户会话里已有的 WaifuX 相关进程，避免新旧构建同时占用菜单栏、壁纸扩展或 socket。
# 作用域：只杀精确进程名 WaifuX / WaifuXWallpaperExtension，不清理用户数据和系统权限。
# 调用方：每次构建运行前执行；失败处理为忽略未运行进程。
stop_existing_app() {
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
  pkill -x "WaifuXWallpaperExtension" >/dev/null 2>&1 || true
}

# 执行 Release/Debug 本地构建，并把完整 xcodebuild 输出写入 build/build_and_run.log。
# 输入：WAIFUX_CONFIGURATION 可覆盖构建配置，默认 Release；VERSION 覆盖 xcodeproj 中可能滞后的版本号。
# 输出：生成 DerivedData 下的 WaifuX.app；失败时打印最小错误摘要和日志尾部。
# 副作用：下载/复用 Swift Package 依赖，写入 build/DerivedData 和 build/build_and_run.log。
# 约束：不删除 build/DerivedData，保证后续新构建继续复用仓库内构建缓存和产物数据。
build_app() {
  local version
  version="$(read_version)"

  echo "🔨 构建 $APP_NAME ($CONFIGURATION, version=$version)..."
  set +e
  xcodebuild \
    -project "$ROOT_DIR/WaifuX.xcodeproj" \
    -scheme "$APP_NAME" \
    -configuration "$CONFIGURATION" \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGN_IDENTITY="-" \
    MARKETING_VERSION="$version" \
    CURRENT_PROJECT_VERSION="$version" \
    build >"$BUILD_LOG" 2>&1
  local status=$?
  set -e

  if [[ $status -ne 0 ]]; then
    echo "❌ xcodebuild 失败，完整日志: $BUILD_LOG" >&2
    rg -n "error:|fatal error:|BUILD FAILED|The following build commands failed" "$BUILD_LOG" | head -80 >&2 || true
    echo "--- build log tail ---" >&2
    tail -120 "$BUILD_LOG" >&2 || true
    exit "$status"
  fi

  if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "❌ 构建成功但找不到 App bundle: $APP_BUNDLE" >&2
    exit 1
  fi
}

# 对本地源码构建产物做 ad-hoc 重签，修复 CODE_SIGNING_ALLOWED=NO 产物的资源封口。
# 作用域：只处理 DerivedData 内当前构建的 .app、内嵌 framework 和 wallpaper extension。
# 调用方：构建完成后、打开或调试前执行；失败时阻止启动，避免运行签名不完整的包。
# 约束：这是本机开发签名，不是 Developer ID 公证签名，Gatekeeper spctl 仍可能拒绝。
sign_for_local_run() {
  echo "🔏 本地 ad-hoc 签名..."

  cat >"$LOCAL_APP_ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.network.client</key>
  <true/>
  <key>com.apple.security.application-groups</key>
  <array>
    <string>group.com.waifux.app</string>
  </array>
  <key>com.apple.security.cs.disable-library-validation</key>
  <true/>
</dict>
</plist>
PLIST

  if [[ -d "$APP_BUNDLE/Contents/MacOS" ]]; then
    while IFS= read -r dylib; do
      codesign --force --options runtime -s - "$dylib"
    done < <(find "$APP_BUNDLE/Contents/MacOS" -maxdepth 1 -type f -name "*.dylib" -print)
  fi

  if [[ -d "$APP_BUNDLE/Contents/Frameworks" ]]; then
    while IFS= read -r framework; do
      codesign --force --deep --options runtime -s - "$framework"
    done < <(find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 1 -type d -name "*.framework" -print)
  fi

  local appex="$APP_BUNDLE/Contents/PlugIns/WaifuXWallpaperExtension.appex"
  if [[ -d "$appex" ]]; then
    if [[ -d "$appex/Contents/MacOS" ]]; then
      while IFS= read -r dylib; do
        codesign --force --options runtime -s - "$dylib"
      done < <(find "$appex/Contents/MacOS" -maxdepth 1 -type f -name "*.dylib" -print)
    fi
    codesign --force --options runtime \
      --entitlements "$ROOT_DIR/WaifuXWallpaperExtension/WaifuXWallpaperExtension.entitlements" \
      -s - "$appex"
  fi

  codesign --force --options runtime \
    --entitlements "$LOCAL_APP_ENTITLEMENTS" \
    -s - "$APP_BUNDLE"

  set +e
  codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE" >"$VERIFY_LOG" 2>&1
  local status=$?
  set -e
  if [[ $status -ne 0 ]]; then
    echo "❌ codesign 校验失败，完整日志: $VERIFY_LOG" >&2
    cat "$VERIFY_LOG" >&2
    exit "$status"
  fi
}

# 以前台应用 bundle 方式打开构建产物，保留 Dock/菜单栏/Bundle ID 行为。
# 输入：已完成签名的 APP_BUNDLE；输出：由 LaunchServices 启动应用。
# 副作用：会显示 WaifuX UI，并可能触发系统权限弹窗。
open_app() {
  /usr/bin/open -n "$APP_BUNDLE"
}

# 构建并签名当前产物，是 run/debug/logs/telemetry/verify 的共同前置条件。
# 失败处理：任一阶段失败即终止，避免后续模式使用旧产物。
prepare_app() {
  stop_existing_app
  build_app
  sign_for_local_run
}

case "$MODE" in
  run)
    prepare_app
    echo "🚀 打开 $APP_BUNDLE"
    open_app
    ;;
  --debug|debug)
    prepare_app
    lldb -- "$APP_BINARY"
    ;;
  --logs|logs)
    prepare_app
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry|telemetry)
    prepare_app
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\" OR subsystem BEGINSWITH \"$BUNDLE_ID\""
    ;;
  --verify|verify)
    prepare_app
    open_app
    sleep 2
    pgrep -x "$APP_NAME" >/dev/null
    echo "✅ $APP_NAME 已启动"
    ;;
  *)
    echo "usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
