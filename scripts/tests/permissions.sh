#!/usr/bin/env bash
# Real build-copy and pkgbuild/productbuild fixtures; never installs or launches.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d -t throttle-permission-tests.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
. "$ROOT/scripts/lib/app-permissions.sh"

expect_failure() {
    if "$@" > "$WORK/rejected.log" 2>&1; then
        echo "FAIL: accepted $*" >&2
        exit 1
    fi
}
fixture() {
    local app="$1"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>ai.parslee.throttle</string>
<key>CFBundleExecutable</key><string>Throttle</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.8.3</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
    cp /usr/bin/true "$app/Contents/MacOS/Throttle"
    cp /usr/bin/true "$app/Contents/MacOS/helper"
    printf 'resource\n' > "$app/Contents/Resources/ordinary resource"
    ln -s 'ordinary resource' "$app/Contents/Resources/link"
}

# The build script must fix a cached product too, not just change its umask.
for mask in 022 077; do
    for cached in normal restricted; do
        case_root="$WORK/$mask-$cached"
        mkdir -p "$case_root/scripts/lib" "$case_root/bin"
        cp "$ROOT/scripts/build.sh" "$case_root/scripts/build.sh"
        cp "$ROOT/scripts/lib/app-permissions.sh" "$case_root/scripts/lib/"
        printf '#!/bin/bash\nexit 0\n' > "$case_root/bin/xcodebuild"
        chmod 0755 "$case_root/bin/xcodebuild"
        product="$case_root/build/DerivedData/Build/Products/Release/Throttle.app"
        (umask 022; fixture "$product")
        if [ "$cached" = restricted ]; then
            find "$product" -type d -exec chmod 0700 {} +
            find "$product" -type f -exec chmod 0600 {} +
            chmod 0700 "$product/Contents/MacOS/helper"
        fi
        (umask "$mask"; PATH="$case_root/bin:$PATH" bash "$case_root/scripts/build.sh")
        app="$case_root/build/Throttle.app"
        throttle_verify_app_permissions "$app"
        [ "$(stat -f '%Lp' "$app/Contents/MacOS/Throttle")" = 755 ]
        [ "$(stat -f '%Lp' "$app/Contents/MacOS/helper")" = 755 ]
        [ "$(stat -f '%Lp' "$app/Contents/Resources/ordinary resource")" = 644 ]
        [ -L "$app/Contents/Resources/link" ]
        [ "$(readlink "$app/Contents/Resources/link")" = 'ordinary resource' ]
        # Match release.sh: only codesign gets 022; scratch keeps its mask.
        (umask 022; codesign --force --sign - "$app")
        codesign --verify --deep --strict "$app"
        (umask "$mask"; bash "$ROOT/scripts/package.sh" 0.8.3 --app "$app" --out "$case_root/good.pkg")
        pkgutil --expand "$case_root/good.pkg" "$case_root/expanded"
        bom="$case_root/expanded/.throttle-app.pkg/Bom"
        executable="$(throttle_bundle_executable "$app")"
        throttle_verify_bom_permissions "$bom" "$executable"
        lsbom -p fm "$bom" > "$case_root/modes.txt"
        ! grep -q '^./Applications' "$case_root/modes.txt"
        echo "PASS build/package: umask=$mask cached=$cached"
    done
done

# A valid signature does not make owner-only payload metadata acceptable.
app="$WORK/022-normal/build/Throttle.app"
while IFS='|' read -r entry bad; do
    path="$app/$entry"
    original="$(stat -f '%Lp' "$path")"
    chmod "$bad" "$path"
    codesign --verify --deep --strict "$app"
    expect_failure throttle_verify_app_permissions "$app"
    expect_failure bash "$ROOT/scripts/package.sh" 0.8.3 --app "$app" --out "$WORK/bad.pkg"
    mkdir -p "$WORK/bad-stage"
    chmod 0755 "$WORK/bad-stage"
    ditto "$app" "$WORK/bad-stage/Throttle.app"
    pkgbuild --root "$WORK/bad-stage" --identifier ai.parslee.throttle --version 0.8.3 --install-location /Applications "$WORK/bad-component.pkg" >/dev/null
    pkgutil --expand "$WORK/bad-component.pkg" "$WORK/bad-expanded"
    expect_failure throttle_verify_bom_permissions "$WORK/bad-expanded/Bom" Throttle
    rm -rf "$WORK/bad-stage" "$WORK/bad-expanded" "$WORK/bad-component.pkg"
    chmod "$original" "$path"
    echo "PASS reject signed source and real BOM: $entry mode=$bad"
done <<'CASES'
.|0700
Contents|0750
Contents/Info.plist|0600
Contents/Resources/ordinary resource|0640
Contents/MacOS/Throttle|0700
Contents/MacOS/Throttle|0600
CASES

# Corrupt each boundary independently: a valid source must not mask a bad
# staged copy or a component swapped in during distribution assembly.
mkdir -p "$WORK/tools" "$WORK/bad-stage"
ditto "$app" "$WORK/bad-stage/Throttle.app"
chmod 0700 "$WORK/bad-stage/Throttle.app"
pkgbuild --analyze --root "$WORK/bad-stage" "$WORK/component.plist"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$WORK/component.plist"
pkgbuild --root "$WORK/bad-stage" --component-plist "$WORK/component.plist" --identifier ai.parslee.throttle --version 0.8.3 --install-location /Applications "$WORK/bad-component.pkg" >/dev/null
cat > "$WORK/tools/ditto" <<'SH'
#!/bin/bash
/usr/bin/ditto "$@" || exit
chmod 0700 "$2"
SH
chmod 0755 "$WORK/tools/ditto"
expect_failure env PATH="$WORK/tools:$PATH" bash "$ROOT/scripts/package.sh" 0.8.3 --app "$app" --out "$WORK/bad-stage.pkg"
grep -q 'unsafe payload permissions' "$WORK/rejected.log"
rm "$WORK/tools/ditto"
cat > "$WORK/tools/productbuild" <<'SH'
#!/bin/bash
args=("$@")
while [ "$#" -gt 0 ]; do
    if [ "$1" = --package-path ]; then
        cp "$THROTTLE_TEST_BAD_COMPONENT" "$2/.throttle-app.pkg"
        break
    fi
    shift
done
exec /usr/bin/productbuild "${args[@]}"
SH
chmod 0755 "$WORK/tools/productbuild"
expect_failure env PATH="$WORK/tools:$PATH" THROTTLE_TEST_BAD_COMPONENT="$WORK/bad-component.pkg" bash "$ROOT/scripts/package.sh" 0.8.3 --app "$app" --out "$WORK/bad-final.pkg"
grep -q 'unsafe payload permissions' "$WORK/rejected.log"
# This archive exists: only its final BOM, after productbuild, is unsafe.
[ -f "$WORK/bad-final.pkg" ]
echo 'PASS reject independently corrupted staged copy and final distribution BOM'

# Neither normalization nor verification follows resource symlinks outside it.
printf 'private\n' > "$WORK/private"
chmod 0600 "$WORK/private"
ln -s "$WORK/private" "$app/Contents/Resources/external"
throttle_normalize_app_permissions "$app"
[ "$(stat -f '%Lp' "$WORK/private")" = 600 ]
[ "$(stat -f '%Lp' "$WORK")" = 700 ]
echo 'PASS symlink target and scratch remain private'

mkdir -p "$WORK/metadata-stage/Applications"
chmod 0755 "$WORK/metadata-stage" "$WORK/metadata-stage/Applications"
ditto "$app" "$WORK/metadata-stage/Throttle.app"
pkgbuild --root "$WORK/metadata-stage" --identifier ai.parslee.throttle --version 0.8.3 --install-location /Applications "$WORK/metadata.pkg" >/dev/null
pkgutil --expand "$WORK/metadata.pkg" "$WORK/metadata-expanded"
expect_failure throttle_verify_bom_permissions "$WORK/metadata-expanded/Bom" Throttle
grep -q 'payload must not own /Applications metadata' "$WORK/rejected.log"
echo 'PASS reject /Applications metadata ownership'
echo 'PASS all permission regressions'
