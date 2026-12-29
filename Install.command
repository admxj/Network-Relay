#!/bin/bash
# Build locally with Apple's Xcode Command Line Tools. No downloads, no sudo.
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then echo '请在 Mac 上构建'; exit 1; fi
if [[ "$(id -u)" == 0 ]]; then echo '请使用登录用户执行，不需要 sudo'; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
  echo '请运行 xcode-select --install，完成安装后重新执行本脚本。'; exit 1
fi
if [[ "$(sw_vers -productVersion | cut -d. -f1)" -lt 13 ]]; then echo '需要 macOS 13 或以上';exit 1;fi
DEST="$HOME/Applications"
if [[ "${1:-}" == "--build-only" ]]; then DEST="$PWD/build"; fi
mkdir -p "$DEST"
APP="$DEST/Network Relay.app"
if [[ -e "$APP" || -L "$APP" ]]; then echo "未覆盖已存在的 $APP 。请先退出并移走旧版本。"; exit 1; fi
TEMP="$(mktemp -d "$DEST/.nr-build.XXXXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
OUT="$TEMP/Network Relay.app/Contents"
mkdir -p "$OUT/MacOS" "$OUT/Resources" "$TEMP/AppIcon.iconset"
cp Info.plist "$OUT/Info.plist"
if [[ -n "${NETWORK_RELAY_VERSION:-}" ]]; then
    if [[ ! "$NETWORK_RELAY_VERSION" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]]; then
        echo '版本标签格式应为 vMAJOR.MINOR.PATCH' >&2
        exit 1
    fi
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$NETWORK_RELAY_VERSION" "$OUT/Info.plist"
fi
/usr/bin/plutil -lint "$OUT/Info.plist"
export MACOSX_DEPLOYMENT_TARGET=13.0
ARCH="$(uname -m)"
echo "1/3 编译 PF 支持 ($ARCH)"
xcrun --sdk macosx clang -arch "$ARCH" -mmacosx-version-min=13.0 -std=gnu11 -O2 -Wall -Wextra -c Sources/PFState.c -o "$TEMP/PFState.o"
echo '2/3 编译原生界面及网络管理器'
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -target "$ARCH-apple-macosx13.0" \
   -import-objc-header Sources/Relay.h Sources/Model.swift Sources/RouteService.swift Sources/WGTunnel.swift Sources/PFTransparent.swift Sources/PFInterface.swift Sources/UI.swift Sources/Main.swift \
   "$TEMP/PFState.o" -framework SwiftUI -framework AppKit -framework ServiceManagement \
   -o "$OUT/MacOS/NetworkRelay"
# Build the unmodified upstream revision used by the macOS client.
WG_REPO="${WIREGUARD_GO_REPO:-$HOME/workspace/jinheyun/github/wireguard/wireguard-go}"
if git -C "$WG_REPO" cat-file -e '1e2c3e5a3c14^{commit}' 2>/dev/null; then
    mkdir "$TEMP/wg-src"
    git -C "$WG_REPO" archive 1e2c3e5a3c14 | tar -xf - -C "$TEMP/wg-src"
    (cd "$TEMP/wg-src" && GOWORK=off go build -ldflags=-checklinkname=0 -o "$OUT/MacOS/wireguard-go" .)
else
    GOBIN="$TEMP/wgbin" go install -ldflags=-checklinkname=0 golang.zx2c4.com/wireguard@v0.0.0-20230209153558-1e2c3e5a3c14
    cp "$TEMP/wgbin/wireguard" "$OUT/MacOS/wireguard-go"
fi
cp "$(command -v wg)" "$OUT/MacOS/wg"
codesign --force --sign - "$OUT/MacOS/wireguard-go"
codesign --force --sign - "$OUT/MacOS/wg"
echo '3/3 生成应用图标并进行本机临时签名'
if xcrun --sdk macosx swift Icon.swift "$TEMP/AppIcon.iconset"; then
    /usr/bin/iconutil -c icns "$TEMP/AppIcon.iconset" -o "$OUT/Resources/AppIcon.icns" || echo '图标转换失败，使用系统图标'
fi
/usr/bin/codesign --force --sign - "$TEMP/Network Relay.app"
/usr/bin/codesign --verify --strict "$TEMP/Network Relay.app"
mv "$TEMP/Network Relay.app" "$APP"
echo "构建完成：$APP"
if [[ "${1:-}" != "--build-only" ]]; then /usr/bin/open "$APP"; fi
