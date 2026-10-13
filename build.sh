#!/bin/bash
# 使い方: ./build.sh          → build/Rokuga.app を作成
#         ./build.sh install  → ~/Applications にインストールして起動
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP=build/Rokuga.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Rokuga "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
# 自己署名の証明書「Rokuga Local Signing」があればそれで署名する (再ビルドしても macOS の権限許可が消えない)
if security find-identity -p codesigning | grep -q "Rokuga Local Signing"; then
    codesign --force --sign "Rokuga Local Signing" "$APP"
else
    codesign --force --sign - "$APP"
fi
echo "built: $APP"

if [[ "${1:-}" == "install" ]]; then
    pkill -x Rokuga || true
    mkdir -p ~/Applications
    rm -rf ~/Applications/Rokuga.app
    ditto "$APP" ~/Applications/Rokuga.app
    open ~/Applications/Rokuga.app
    echo "installed: ~/Applications/Rokuga.app"
fi
