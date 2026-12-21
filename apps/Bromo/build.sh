#!/bin/sh
# Build the menu bar app, with the command line tool inside it.
#
# No Xcode project: a menu bar app is one binary and a property list, and assembling the bundle by
# hand keeps the build the same whether it runs here or in continuous integration.
#
#   apps/Bromo/build.sh             builds apps/Bromo/build/Bromo.app
#
# Both architectures are built when the toolchain has them. An Intel Mac is if anything more likely
# to need this than a new one, since it is older machines that have drives from the Windows era
# lying beside them. A toolchain carrying only the host's standard library still produces a working
# app, for that machine alone.
set -e

# One certificate for every build, and it is the one that ships. Signing local builds with a
# development certificate instead sounds tidier and is really a second thing to keep valid: it
# needs profiles of its own, it has to agree with them, and when it lapses or is revoked the failure
# arrives as macOS deleting the app as malware without naming a certificate anywhere. Developer ID
# does the same job here and is already the thing a release is tested against.
CERTIFICATE="Developer ID Application"
# A secure timestamp comes from Apple's server. Notarisation will not take a signature without one,
# and a build that is staying on this Mac should not fail because the network is down.
if [ "${BROMO_RELEASE:-}" = "1" ]; then
    STAMP="--timestamp"
else
    STAMP="--timestamp=none"
fi
# Whether a certificate is still one Apple stands behind, which is not what `find-identity -v`
# answers: that says the Mac holds a usable key and nothing about revocation, which lives on Apple's
# side. The difference matters more than it sounds. An app signed with a revoked certificate is not
# merely untrusted, it is treated as malware: macOS refuses to launch it and moves it to the Trash,
# naming neither the certificate nor the revocation. Probing costs a moment and turns that into a
# sentence that says what to do.
usable() {
    probe="$(mktemp -d)/probe"
    cp /bin/echo "$probe" || return 1
    codesign -f -s "$1" --timestamp=none "$probe" >/dev/null 2>&1 || return 1
    ! spctl -a -t install "$probe" 2>&1 | grep -q CSSMERR_TP_CERT_REVOKED
}

pick() {
    security find-identity -v -p codesigning 2>/dev/null | grep "$1" | head -1 | sed 's/.*"\(.*\)"/\1/'
}

IDENTITY=$(pick "$CERTIFICATE")
if [ -n "$IDENTITY" ] && ! usable "$IDENTITY"; then
    echo "the \"$CERTIFICATE\" certificate on this Mac has been revoked" >&2
    echo "make another at https://developer.apple.com/account/resources/certificates, download it," >&2
    echo "and make matching Developer ID profiles for both bundle identifiers" >&2
    exit 1
fi
if [ -z "$IDENTITY" ]; then
    if [ "${BROMO_RELEASE:-}" = "1" ]; then
        echo "no \"Developer ID Application\" certificate on this Mac, and a release cannot be signed" >&2
        echo "make one at https://developer.apple.com/account/resources/certificates, then download it" >&2
        exit 1
    fi
    # Enough to compile and to run the app's own checks. macOS will not load the extension from it.
    echo "no \"Developer ID Application\" certificate: signing ad hoc, the extension will not load"
fi
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT="$HERE/build"
APP="$OUT/Bromo.app"
WORK="$OUT/slices"
DEPLOY=14.0
# FSKit is the version it is; the extension cannot run on anything older whatever the app does.
EXTENSION_DEPLOY=15.4
EXTENSION="$APP/Contents/Extensions/BromoFS.appex"
MODULEMAP="$ROOT/apps/NTFSVolume/Sources/CNTFS/module.modulemap"
[ -d "$ROOT/crates" ] || MODULEMAP="$ROOT/engine/module.modulemap"
# Rust comes from the flake and Swift from the system, so the two never share an environment: a
# DEVELOPER_DIR or SDKROOT left by one of them is what makes the other pick the wrong standard library.
SWIFTC="env -u DEVELOPER_DIR -u SDKROOT /usr/bin/swiftc"
SLICES=""

rm -rf "$APP" "$WORK"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$WORK"

for pair in arm64:aarch64-apple-darwin x86_64:x86_64-apple-darwin; do
    arch=${pair%%:*}
    target=${pair#*:}

    # A missing standard library for the other architecture is not a failure. It only means this
    # machine cannot produce that slice, and saying so is more use than stopping.
    # With the engine's source beside it this builds the engine; without, it links the published
    # binaries that tools/fetch-engine.sh puts under engine/.
    if [ -d "$ROOT/crates" ]; then
        if ! (cd "$ROOT" && cargo build --release --target "$target" -p bromo-cli -p ntfs-ffi) >/dev/null 2>&1; then
            echo "skipping $arch: the toolchain has no standard library for $target"
            continue
        fi
        ENGINE="$ROOT/target/$target/release"
    else
        ENGINE="$ROOT/engine/$target"
        if [ ! -f "$ENGINE/libntfs_ffi.a" ]; then
            echo "skipping $arch: no engine at $ENGINE, run tools/fetch-engine.sh"
            continue
        fi
    fi

    echo "compiling $arch"
    $SWIFTC -O -parse-as-library \
        -target "$arch-apple-macos$DEPLOY" \
        -o "$WORK/app-$arch" \
        "$HERE"/Sources/*.swift "$ROOT"/apps/BromoHelper/Sources/Protocol.swift

    # The root daemon behind every privileged action. One approval in Login Items replaces a
    # password prompt for each mount, check, repair, rename and erase.
    $SWIFTC -O \
        -target "$arch-apple-macos$DEPLOY" \
        -o "$WORK/helper-$arch" \
        "$ROOT"/apps/BromoHelper/Sources/*.swift
    cp "$ENGINE/bromo" "$WORK/tool-$arch"
    cp "$ENGINE/fsck_bromo" "$WORK/fsck-$arch"
    cp "$ENGINE/newfs_bromo" "$WORK/newfs-$arch"
    cp "$ENGINE/mount_bromo" "$WORK/mount-$arch"

    # The wrapper over the C ABI is built as its own module rather than folded into the extension,
    # so the package stays the one thing that knows how to talk to the library and the extension
    # keeps only what FSKit asks of it. The module map is the header itself, which is what stops a
    # restatement of the ABI from drifting away from it.
    mkdir -p "$WORK/$arch"
    $SWIFTC -O -wmo -parse-as-library -module-name NTFSVolume \
        -target "$arch-apple-macos$EXTENSION_DEPLOY" \
        -Xcc -fmodule-map-file="$MODULEMAP" \
        -emit-module-path "$WORK/$arch/NTFSVolume.swiftmodule" \
        -c -o "$WORK/module-$arch.o" \
        "$ROOT"/apps/NTFSVolume/Sources/NTFSVolume/*.swift
    $SWIFTC -O -parse-as-library -module-name BromoFS \
        -target "$arch-apple-macos$EXTENSION_DEPLOY" \
        -I "$WORK/$arch" -Xcc -fmodule-map-file="$MODULEMAP" \
        -o "$WORK/appex-$arch" \
        "$HERE"/../BromoFS/Sources/*.swift "$WORK/module-$arch.o" \
        -L "$ENGINE" -lntfs_ffi -framework Security \
        -Xlinker -e -Xlinker _NSExtensionMain
    SLICES="$SLICES $arch"
done

[ -n "$SLICES" ] || { echo "nothing built: no usable toolchain" >&2; exit 1; }

# shellcheck disable=SC2086
set -- $SLICES
if [ $# -eq 1 ]; then
    cp "$WORK/app-$1" "$APP/Contents/MacOS/Bromo"
    cp "$WORK/tool-$1" "$APP/Contents/Resources/bromo"
else
    apps=""
    tools=""
    for arch in $SLICES; do
        apps="$apps $WORK/app-$arch"
        tools="$tools $WORK/tool-$arch"
    done
    # shellcheck disable=SC2086
    lipo -create $apps -output "$APP/Contents/MacOS/Bromo"
    # shellcheck disable=SC2086
    lipo -create $tools -output "$APP/Contents/Resources/bromo"
fi

# The helper and the launchd job that starts it. `BundleProgram` in that job names this path
# relative to the bundle, so the two have to agree.
if [ $# -eq 1 ]; then
    cp "$WORK/helper-$1" "$APP/Contents/MacOS/BromoHelper"
else
    helpers=""
    for arch in $SLICES; do
        helpers="$helpers $WORK/helper-$arch"
    done
    # shellcheck disable=SC2086
    lipo -create $helpers -output "$APP/Contents/MacOS/BromoHelper"
fi
mkdir -p "$APP/Contents/Library/LaunchDaemons"
cp "$HERE/LaunchDaemons/com.budhilaw.bromo.helper.plist" "$APP/Contents/Library/LaunchDaemons/"
mkdir -p "$APP/Contents/Library/LaunchAgents"
cp "$HERE/LaunchAgents/com.budhilaw.bromo.watch.plist" "$APP/Contents/Library/LaunchAgents/"

# Contents/Extensions, not Contents/PlugIns. PlugIns is where an NSExtension lives and PlugInKit
# will register one from there, which is why the module looked installed while FSKit could not see
# it at all: an ExtensionKit extension is enumerated from Contents/Extensions.
mkdir -p "$EXTENSION/Contents/MacOS"
if [ $# -eq 1 ]; then
    cp "$WORK/appex-$1" "$EXTENSION/Contents/MacOS/BromoFS"
else
    appexes=""
    for arch in $SLICES; do
        appexes="$appexes $WORK/appex-$arch"
    done
    # shellcheck disable=SC2086
    lipo -create $appexes -output "$EXTENSION/Contents/MacOS/BromoFS"
fi
cp "$HERE/../BromoFS/Info.plist" "$EXTENSION/Contents/Info.plist"

# Disk Utility never asks a filesystem extension to check or erase anything: it runs the executables
# a filesystem bundle names. The bundle is carried here and installed into /Library/Filesystems on
# demand, because that directory belongs to root and an application cannot write to it unasked.
FSBUNDLE="$APP/Contents/Resources/bromo.fs"
mkdir -p "$FSBUNDLE/Contents/Resources"
cp "$HERE/bromo.fs/Contents/Info.plist" "$FSBUNDLE/Contents/Info.plist"
for tool in fsck newfs mount; do
    if [ $# -eq 1 ]; then
        cp "$WORK/$tool-$1" "$FSBUNDLE/Contents/Resources/${tool}_bromo"
    else
        slices=""
        for arch in $SLICES; do
            slices="$slices $WORK/$tool-$arch"
        done
        # shellcheck disable=SC2086
        lipo -create $slices -output "$FSBUNDLE/Contents/Resources/${tool}_bromo"
    fi
    chmod 755 "$FSBUNDLE/Contents/Resources/${tool}_bromo"
done
# Everything the app carries that it did not compile, copied before the icon is drawn: the icon is
# rendered by running the app, and the app reads its mark out of its own bundle.
cp "$HERE"/Resources/* "$APP/Contents/Resources/"

# The icon is drawn by the app itself, from the same view its screens use. Generated here rather
# than checked in, so the mark in the Dock cannot fall behind the mark in the interface.
if ! "$APP/Contents/MacOS/Bromo" --icon "$WORK/Bromo.iconset"; then
    echo "could not draw the icon" >&2
    exit 1
fi
iconutil -c icns "$WORK/Bromo.iconset" -o "$APP/Contents/Resources/Bromo.icns"
[ -s "$APP/Contents/Resources/Bromo.icns" ] || { echo "no icon was produced" >&2; exit 1; }

rm -rf "$WORK"

cp "$HERE/Info.plist" "$APP/Contents/Info.plist"

# The extension is signed for real, not ad hoc: its entitlement is only granted by a provisioning
# profile, and a profile is only honoured under the certificate it was issued to.
# The right profile for the certificate in hand, not merely one that names the right bundle. A
# development profile lists the machines it works on; a Developer ID one says it works on all of
# them. With both installed, taking the first match signs a release with a profile that only this
# Mac honours, and the failure appears as an extension that will not load on anybody else's.
profile_for() {
    wanted=$1
    for p in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.provisionprofile; do
        [ -e "$p" ] || continue
        decoded=$(security cms -D -i "$p" 2>/dev/null) || continue
        printf '%s' "$decoded" | grep -q "$wanted" || continue
        # A Developer ID profile, to match the Developer ID certificate everything is signed with.
        # A development profile names the machines it covers and is only honoured under the
        # certificate it was issued to; embedding one under this signature produces a bundle the
        # kernel refuses to spawn, with nothing anywhere naming the profile as the reason.
        printf '%s' "$decoded" | grep -q "ProvisionsAllDevices" || continue
        echo "$p"
        return
    done
}
PROFILE=$(profile_for "com.budhilaw.bromo.fsmodule")
APP_PROFILE=$(profile_for "U9972488NN.com.budhilaw.bromo<")
if [ "${BROMO_RELEASE:-}" = "1" ] && { [ -z "$PROFILE" ] || [ -z "$APP_PROFILE" ]; }; then
    echo "no Developer ID provisioning profile for one of the two bundle identifiers" >&2
    echo "make both at https://developer.apple.com/account/resources/profiles, of type Developer ID," >&2
    echo "then download them into ~/Library/Developer/Xcode/UserData/Provisioning Profiles" >&2
    exit 1
fi

if [ -n "$IDENTITY" ] && [ -n "$PROFILE" ]; then
    cp "$PROFILE" "$EXTENSION/Contents/embedded.provisionprofile"
    codesign --force --sign "$IDENTITY" \
        --entitlements "$HERE/../BromoFS/BromoFS.entitlements" \
        --options runtime $STAMP "$EXTENSION"
    echo "signed BromoFS.appex as team U9972488NN"
else
    # Ad hoc so the app around it can still be signed. FSKit will not load this one, since the
    # entitlement it needs comes only with a profile, but a machine without a certificate has no
    # way to produce a loadable extension anyway.
    codesign --force --sign - $STAMP "$EXTENSION" >/dev/null 2>&1 || true
    echo "ad hoc signed BromoFS.appex: no identity or no matching profile"
fi

# The filesystem bundle is signed before the app seals it. DiskManagement refuses to run a formatter
# out of an unsigned bundle, which it reports as the filesystem not supporting formatting at all.
if [ -n "$IDENTITY" ]; then
    for tool in fsck newfs mount; do
        codesign --force --sign "$IDENTITY" --options runtime $STAMP \
            "$FSBUNDLE/Contents/Resources/${tool}_bromo"
    done
    codesign --force --sign "$IDENTITY" --options runtime $STAMP "$FSBUNDLE"
    echo "signed bromo.fs as team U9972488NN"
else
    for tool in fsck newfs mount; do
        codesign --force --sign - --timestamp=none "$FSBUNDLE/Contents/Resources/${tool}_bromo" >/dev/null 2>&1 || true
    done
    codesign --force --sign - --timestamp=none "$FSBUNDLE" >/dev/null 2>&1 || true
    echo "ad hoc signed bromo.fs: no identity"
fi

# What the helper refuses is the whole of the boundary, so it is asked before it is signed.
if ! "$APP/Contents/MacOS/BromoHelper" --self-test; then
    echo "the helper's own checks failed" >&2
    exit 1
fi

# The command line tool inside Resources. Nothing loads it the way the system loads the extension,
# so it was left unsigned for a long time without anything complaining; Apple's notary service is
# what complains, and it refuses the whole archive over one unsigned binary in it.
if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --options runtime $STAMP "$APP/Contents/Resources/bromo"
    echo "signed bromo as team U9972488NN"
else
    codesign --force --sign - --timestamp=none "$APP/Contents/Resources/bromo" >/dev/null 2>&1 || true
    echo "ad hoc signed bromo: no identity"
fi

# The helper is signed before the app seals it. It runs as root and decides what it will do by the
# signature of whoever is calling, so an unsigned one would be a root daemon that trusts anybody.
if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --options runtime $STAMP \
        "$APP/Contents/MacOS/BromoHelper"
    echo "signed BromoHelper as team U9972488NN"
else
    codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/BromoHelper" >/dev/null 2>&1 || true
    echo "ad hoc signed BromoHelper: no identity"
fi

# Signed with the same team as the extension inside it, when that is possible. An ad hoc signature
# carries no team, and the system will not let an app with no team vouch for an extension that has
# one: the File System Extensions switch appears and refuses to stay on. Ad hoc remains the fallback
# for a machine with no certificate, where there is no extension to vouch for either.
if [ -n "$IDENTITY" ] && [ -n "$APP_PROFILE" ]; then
    cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile"
    codesign --force --sign "$IDENTITY" \
        --entitlements "$HERE/Bromo.entitlements" \
        --options runtime $STAMP "$APP"
    echo "signed Bromo.app as team U9972488NN"
else
    codesign --force --sign - --timestamp=none "$APP" >/dev/null 2>&1 || true
    echo "ad hoc signed Bromo.app: no identity or no matching profile"
fi

# Say that the bundle changed. The Finder keeps one icon per path and never looks again on its own,
# so without this a rebuilt app goes on showing whatever icon the first build at that path had.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f "$APP" >/dev/null 2>&1
touch "$APP"
# And then take the extension back out of the running. Registering the bundle offers its extension
# to the system beside the installed one, and which of two copies macOS loads at the next mount is
# not something this build gets a say in.
[ -x "$LSREGISTER" ] && "$LSREGISTER" -u "$EXTENSION" >/dev/null 2>&1
pluginkit -r "$EXTENSION" >/dev/null 2>&1 || true

echo "built $APP for$SLICES"
lipo -info "$APP/Contents/MacOS/Bromo" 2>/dev/null || true
