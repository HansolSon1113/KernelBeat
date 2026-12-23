#!/bin/sh
# 앱을 빌드하고 검증해 dist/에 배포용 압축 파일을 만든다.
set -eu
cd "$(dirname "$0")/.."
rm -rf dist && mkdir dist
xcodebuild -quiet -project App/KernelBeat.xcodeproj -scheme KernelBeat -configuration Release \
  -derivedDataPath App/DerivedData ARCHS=arm64 build
ditto App/DerivedData/Build/Products/Release/KernelBeat.app dist/KernelBeat.app

# 디버그 정보에는 빌드한 사람의 폴더 경로가 들어 있다. 지우고 안쪽부터 다시 서명한다.
for binary in Helpers/kbeat Helpers/kbeatd MacOS/KernelBeat; do
  strip -S -x "dist/KernelBeat.app/Contents/$binary" 2>/dev/null
done
codesign -f -s - dist/KernelBeat.app/Contents/Helpers/kbeat dist/KernelBeat.app/Contents/Helpers/kbeatd
codesign -f -s - dist/KernelBeat.app
if grep -rqa "$HOME" dist/KernelBeat.app; then
  echo "error: the app still contains $HOME" >&2
  grep -rla "$HOME" dist/KernelBeat.app >&2
  exit 1
fi
codesign --verify --deep --strict dist/KernelBeat.app
version=$(plutil -extract CFBundleShortVersionString raw dist/KernelBeat.app/Contents/Info.plist)
ditto -c -k --keepParent dist/KernelBeat.app "dist/KernelBeat-$version.zip"
(cd dist && shasum -a 256 "KernelBeat-$version.zip" | tee "KernelBeat-$version.zip.sha256")
