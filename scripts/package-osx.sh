#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
configuration=Release
derived_data="$root/build/DerivedData"
output_directory="${1:-$root/release}"
app="$derived_data/Build/Products/$configuration/LocalSend EC.app"
helper="$root/WebRTC/bin/localsend-webrtc"
name="LocalSend EC $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$root/main/Info.plist")"
archive_name="${name// /-}-OS-X-10.11.zip"

if [ ! -f "$helper" ]; then
    echo 'Restore WebRTC/bin/localsend-webrtc from the source checkout or rebuild it with WebRTC/build-elcapitan.ps1.' >&2
    exit 1
fi
chmod +x "$helper"

xcodebuild -project "$root/LocalSendOSX.xcodeproj" -scheme LocalSend \
    -configuration "$configuration" -derivedDataPath "$derived_data" \
    STRIP_INSTALLED_PRODUCT=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO \
    ENABLE_NS_ASSERTIONS=NO VERSION_INFO_BUILDER= build

mkdir -p "$output_directory"
output_directory="$(cd "$output_directory" && pwd)"
staging="$(mktemp -d "$output_directory/.localsend-package.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
package="$staging/$name"
archive="$staging/$archive_name"
mkdir -p "$package/LICENSES/Go-WebRTC-dependencies"
ditto "$app" "$package/LocalSend EC.app"
info_plist="$package/LocalSend EC.app/Contents/Info.plist"
if /usr/libexec/PlistBuddy -c 'Print :BuildMachineOSBuild' "$info_plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c 'Delete :BuildMachineOSBuild' "$info_plist"
fi
cp "$root/README.md" "$root/LICENSE" "$root/NOTICE" "$package/"
cp "$root/ThirdParty/LocalSend-LICENSE" "$package/LICENSES/LocalSend-Apache-2.0.txt"
cp "$root/ThirdParty/CocoaAsyncSocket/LICENSE.txt" "$package/LICENSES/CocoaAsyncSocket.txt"
cp "$root/WebRTC/LICENSE-Go" "$package/LICENSES/Go.txt"
cp "$root/WebRTC/PATENTS-Go" "$package/LICENSES/Go-PATENTS.txt"
cp -R "$root/WebRTC/LICENSES/." "$package/LICENSES/Go-WebRTC-dependencies/"
ditto -c -k --sequesterRsrc --keepParent "$package" "$archive"
unzip -tq "$archive"
mv -f "$archive" "$output_directory/$archive_name"
shasum -a 256 "$output_directory/$archive_name"
