set -euo pipefail

target=14.0
architectures=(arm64 x86_64)
derived="$PWD/build/ci"

if (( $# )); then
    schemes=("$@")
else
    schemes=(OpenDisk 'OpenDisk MAS')
fi

for scheme in "${schemes[@]}"; do
    echo "Building $scheme for macOS $target"
    xcodebuild -quiet -project OpenDisk.xcodeproj -scheme "$scheme" \
        -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
        -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile \
        -clonedSourcePackagesDirPath "${SOURCE_PACKAGES_DIR:-$derived/SourcePackages}" \
        CODE_SIGNING_ALLOWED=NO SWIFT_EMIT_LOC_STRINGS=NO \
        ONLY_ACTIVE_ARCH=NO "ARCHS=${architectures[*]}" build

    app="$derived/Build/Products/Release/$scheme.app/Contents"
    minimum=$(plutil -extract LSMinimumSystemVersion raw "$app/Info.plist")
    if [[ "$minimum" != "$target" ]]; then
        echo "::error::$scheme declares macOS $minimum instead of $target"
        exit 1
    fi

    binary="$app/MacOS/$(plutil -extract CFBundleExecutable raw "$app/Info.plist")"
    for arch in "${architectures[@]}"; do
        minimum=$(xcrun vtool -arch "$arch" -show-build "$binary" | awk '$1 == "minos" {print $2}')
        if [[ "$minimum" != "$target" ]]; then
            echo "::error::$scheme ($arch) requires macOS $minimum instead of $target"
            exit 1
        fi
        echo "Verified $scheme ($arch) minimum macOS $minimum"
    done
done
