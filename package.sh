#!/bin/zsh
# Packages the installed ~/Applications/Koe.app (run ./build.sh first) for a release:
# Publish Koe.zip, Koe-<version>.dmg and SHA256SUMS together.
set -euo pipefail
umask 022
cd "$(dirname "$0")"
app=~/Applications/Koe.app
[[ -d $app ]] || { echo "Build first: ./build.sh"; exit 1; }
if ! cmp -s Info.plist "$app/Contents/Info.plist" ||
   ! cmp -s Resources/ReadAloud.md "$app/Contents/Resources/ReadAloud.md"; then
    echo "The installed app does not match this checkout. Run ./build.sh first." >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
mkdir -p dist
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
dmg="Koe-$version.dmg"
mkdir "$staging/image"
ditto "$app" "$staging/image/Koe.app"
ditto -c -k --keepParent "$staging/image/Koe.app" "$staging/Koe.zip"
ln -s /Applications "$staging/image/Applications"
hdiutil create -volname "Koe $version" -srcfolder "$staging/image" -format UDZO "$staging/$dmg" >/dev/null
(cd "$staging" && shasum -a 256 Koe.zip "$dmg" > SHA256SUMS)
mv "$staging/Koe.zip" "$staging/$dmg" "$staging/SHA256SUMS" dist/
echo "Created dist/Koe.zip, dist/$dmg and dist/SHA256SUMS"
