#!/bin/bash
# 使い方: ./build.sh          → build/Rokuga.app を作成
#         ./build.sh install  → ~/Applications にインストールして起動
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

# 文字起こし用の whisper-cli をビルドする (アプリに同梱するので、Homebrew の whisper-cpp は不要)。cmake が必要
WHISPER_VERSION=v1.9.6
WHISPER_SRC=.build/whisper.cpp
WHISPER_BIN=.build/whisper-build/bin/whisper-cli
if [[ ! -d "$WHISPER_SRC" ]] || [[ "$(git -C "$WHISPER_SRC" describe --tags 2>/dev/null)" != "$WHISPER_VERSION" ]]; then
    rm -rf "$WHISPER_SRC" .build/whisper-build
    git clone --depth 1 --branch "$WHISPER_VERSION" https://github.com/ggml-org/whisper.cpp.git "$WHISPER_SRC"
fi
if [[ ! -x "$WHISPER_BIN" ]]; then
    cmake -S "$WHISPER_SRC" -B .build/whisper-build -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.2 \
        -DBUILD_SHARED_LIBS=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF \
        -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF -DWHISPER_SDL2=OFF -DWHISPER_CURL=OFF
    cmake --build .build/whisper-build --target whisper-cli -j
fi

APP=build/Rokuga.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Rokuga "$APP/Contents/MacOS/"
cp "$WHISPER_BIN" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/THIRD_PARTY_LICENSES.txt "$APP/Contents/Resources/"
# 自己署名の証明書「Rokuga Local Signing」があればそれで署名する (再ビルドしても macOS の権限許可が消えない)
if security find-identity -p codesigning | grep -q "Rokuga Local Signing"; then
    IDENTITY="Rokuga Local Signing"
else
    IDENTITY=-
fi
codesign --force --sign "$IDENTITY" "$APP/Contents/MacOS/whisper-cli"
codesign --force --sign "$IDENTITY" "$APP"
echo "built: $APP"

if [[ "${1:-}" == "install" ]]; then
    pkill -x Rokuga || true
    mkdir -p ~/Applications
    rm -rf ~/Applications/Rokuga.app
    ditto "$APP" ~/Applications/Rokuga.app
    open ~/Applications/Rokuga.app
    echo "installed: ~/Applications/Rokuga.app"
fi
