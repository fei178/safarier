#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output_app="${SAFARIER_LICENSE_ISSUER_OUTPUT:-$HOME/Desktop/Safarier授权码生成器.app}"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/safarier-license-issuer.XXXXXX")"
app_bundle="$build_dir/Safarier授权码生成器.app"
source_file="$repo_root/Tools/license-issuer-macos/LicenseIssuerApp.swift"

trap 'rm -rf "$build_dir"' EXIT

mkdir -p "$app_bundle/Contents/MacOS"

for architecture in arm64 x86_64; do
    swiftc \
        -parse-as-library \
        -O \
        -target "${architecture}-apple-macosx12.0" \
        -framework AppKit \
        -framework CryptoKit \
        -framework SwiftUI \
        -o "$build_dir/SafarierLicenseIssuer-$architecture" \
        "$repo_root/Tools/license-issuer-macos/LicenseIssuer.swift" \
        "$source_file"
done

lipo -create \
    "$build_dir/SafarierLicenseIssuer-arm64" \
    "$build_dir/SafarierLicenseIssuer-x86_64" \
    -output "$app_bundle/Contents/MacOS/SafarierLicenseIssuer"

cat > "$app_bundle/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleExecutable</key>
	<string>SafarierLicenseIssuer</string>
	<key>CFBundleIdentifier</key>
	<string>sh.safarier.license-issuer</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Safarier授权码生成器</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>12.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
</dict>
</plist>
EOF

/usr/bin/codesign --force --deep --sign - --timestamp=none "$app_bundle"

mkdir -p "$(dirname "$output_app")"
if [[ -e "$output_app" ]]; then
    rm -rf "$output_app"
fi
mv "$app_bundle" "$output_app"

printf '已生成 macOS 通用应用：%s\n' "$output_app"
printf '应用需要本机的 .safarier-license-issuer.key 签发密钥文件。\n'
