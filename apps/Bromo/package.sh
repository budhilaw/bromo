#!/bin/sh
# Wrap the built, signed app in an installer package an administrator can push to many Macs.
#
# A disk image is for a person: it is opened, and the app is dragged. A management system has nobody
# to drag anything, so it wants a flat package it can hand to `installer` as root with no window.
#
#   apps/Bromo/package.sh           writes apps/Bromo/build/Bromo-<version>.pkg
#
# It packages what is already in apps/Bromo/build/Bromo.app and builds nothing. Run release.sh first
# for a copy that ships; a development build packages too, and is said to be one.
#
# What the package cannot do is in docs/deployment.md, and the short of it is that the file system
# extension is switched on by each user, in System Settings, and nothing here goes round that.
#
# Needs, for a package anybody else's Mac will accept:
#
#   1. A "Developer ID Installer" certificate in the keychain. It is not the "Developer ID
#      Application" one the app is signed with: a package is signed by a certificate of its own kind,
#      made at https://developer.apple.com/account/resources/certificates. Without it the package is
#      still written, unsigned, and is good for testing on a Mac you control and nothing else.
#   2. The notary credentials release.sh already uses, for the two commands printed at the end.
set -e

HERE=$(cd "$(dirname "$0")" && pwd)
APP=${BROMO_APP:-"$HERE/build/Bromo.app"}
OUT="$HERE/build"
KEYCHAIN_PROFILE=${BROMO_NOTARY_PROFILE:-bromo-notary}
PACKAGE_ID=com.budhilaw.bromo.pkg
# The same stepping around the dev shell that release.sh does, for the same reason.
XCRUN="env -u DEVELOPER_DIR -u SDKROOT /usr/bin/xcrun"

say() { printf '\n### %s\n' "$1"; }

if [ ! -d "$APP" ]; then
    echo "no app at $APP: build it first with apps/Bromo/build.sh or apps/Bromo/release.sh" >&2
    exit 1
fi

# From the built copy, not from the source property list: the package has to carry the version of
# the thing inside it, and the two differ whenever the source has moved on since the build.
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
MINIMUM=$(/usr/libexec/PlistBuddy -c "Print LSMinimumSystemVersion" "$APP/Contents/Info.plist")
PKG="$OUT/Bromo-$VERSION.pkg"

say "what is being packaged"
# A broken seal is not something a package repairs. It would install cleanly everywhere and then
# refuse to launch everywhere, so it stops here.
codesign --verify --deep --strict "$APP"
signature=$(codesign -dvv "$APP" 2>&1)
RELEASE=1
case "$(printf '%s' "$signature" | grep '^Authority=' | head -1)" in
    *"Developer ID Application"*) ;;
    *) RELEASE=0; echo "not signed with a Developer ID certificate" ;;
esac
printf '%s' "$signature" | grep -q '^Timestamp=' || { RELEASE=0; echo "no secure timestamp: a development build"; }
echo "Bromo $VERSION, for macOS $MINIMUM and later, $(lipo -archs "$APP/Contents/MacOS/Bromo")"
if [ "$RELEASE" = 0 ]; then
    echo "this copy will not pass notarisation, so the package is for testing only"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root/Applications" "$WORK/scripts"
# ditto, because it keeps the extended attributes and symlinks a signature is computed over.
ditto "$APP" "$WORK/root/Applications/Bromo.app"

# Before anything is replaced. Replacing the app ends its extension, and on macOS before 26.4 a
# volume the extension had mounted is then taken away without being synchronised (Apple's
# FB21287688). A volume that will not unmount cleanly has files open on it, and that is the one
# case where failing the install is kinder than finishing it: management systems try again later.
cat > "$WORK/scripts/preinstall" <<'EOF'
#!/bin/sh
[ -d /Applications/Bromo.app ] || exit 0
busy=0
mount | sed -n 's/^\(\/dev\/[^ ]*\) on .* (ntfs, .*fskit.*$/\1/p' | while IFS= read -r device; do
    echo "bromo: unmounting $device before the update"
    /usr/sbin/diskutil unmount "$device" || exit 1
done || busy=1
if [ "$busy" = 1 ]; then
    echo "bromo: an NTFS volume is in use, so the update was not installed. Eject it and try again."
    exit 1
fi
exit 0
EOF

# After the files are in place. Everything here is something the system offers to any installer:
# nothing is approved on anybody's behalf, and no consent database is read or written.
cat > "$WORK/scripts/postinstall" <<'EOF'
#!/bin/sh
APP=/Applications/Bromo.app
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# Only when installing onto the running system. Onto another volume there is no session to speak to.
[ "$3" = "/" ] || exit 0

# Launch Services keeps one database per user, and root's is not the one anybody's session reads.
# So the registration that matters is made as whoever is at the screen, and the file system
# extension inside the app is found by the system from that registration. With nobody logged in
# there is nothing to do: the app is registered for each user when their session first sees it.
user=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null)
uid=$(/usr/bin/id -u "$user" 2>/dev/null)
case "$user" in
    ""|root|loginwindow|_mbsetupuser) user="" ;;
esac
if [ -n "$user" ] && [ -n "$uid" ] && [ -x "$LSREGISTER" ]; then
    /bin/launchctl asuser "$uid" /usr/bin/sudo -u "$user" "$LSREGISTER" -f "$APP" \
        && echo "bromo: registered with Launch Services for $user"

    # Ask for the root helper the way the app itself asks, through SMAppService, as that user. With
    # the managed login item profile installed the system allows it without a prompt; without the
    # profile this leaves it waiting in Login Items, which is where the first launch would leave it.
    /bin/launchctl asuser "$uid" /usr/bin/sudo -u "$user" "$APP/Contents/MacOS/Bromo" --helper \
        || echo "bromo: the helper is not switched on yet"
fi
exit 0
EOF
chmod 755 "$WORK/scripts/preinstall" "$WORK/scripts/postinstall"

say "building the component package"
# Not relocatable. A relocatable bundle is installed wherever the installer last saw one with the
# same identifier, which on the Mac that built it is the build directory, and on a user's Mac is
# wherever they dragged a copy. The background item and the extension are both tied to the path, so
# the package says /Applications and means it.
pkgbuild --analyze --root "$WORK/root" "$WORK/component.plist" > /dev/null
if ! /usr/libexec/PlistBuddy -c "Print :0:RootRelativeBundlePath" "$WORK/component.plist" > /dev/null 2>&1; then
    echo "the copy taken of $APP is not a whole bundle: is a build still running?" >&2
    exit 1
fi
# Not version checked either, so an administrator can put an older build back. Each key is removed
# and added, not set: pkgbuild on macOS 27 leaves out the ones it now defaults, and older ones do not.
for setting in BundleIsRelocatable:bool:false BundleIsVersionChecked:bool:false BundleOverwriteAction:string:upgrade; do
    key=${setting%%:*}
    rest=${setting#*:}
    /usr/libexec/PlistBuddy -c "Delete :0:$key" "$WORK/component.plist" > /dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :0:$key ${rest%%:*} ${rest#*:}" "$WORK/component.plist"
done
pkgbuild --root "$WORK/root" \
    --component-plist "$WORK/component.plist" \
    --identifier "$PACKAGE_ID" \
    --version "$VERSION" \
    --install-location / \
    --scripts "$WORK/scripts" \
    --ownership recommended \
    "$WORK/Bromo-component.pkg"

# The architectures the app was actually built for. A package that claims both and carries one
# installs an app that cannot start on the other.
HOSTS=$(lipo -archs "$APP/Contents/MacOS/Bromo" | tr ' ' ',')
cat > "$WORK/distribution.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Bromo</title>
    <options customize="never" require-scripts="false" rootVolumeOnly="true" hostArchitectures="$HOSTS"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <allowed-os-versions>
        <os-version min="$MINIMUM"/>
    </allowed-os-versions>
    <choices-outline>
        <line choice="default"/>
    </choices-outline>
    <choice id="default" title="Bromo">
        <pkg-ref id="$PACKAGE_ID"/>
    </choice>
    <pkg-ref id="$PACKAGE_ID" version="$VERSION">Bromo-component.pkg</pkg-ref>
</installer-gui-script>
EOF

say "building the installer package"
# Found, not named. `-p codesigning` does not list installer certificates, so the plain list is read.
INSTALLER=$(security find-identity -v 2>/dev/null | grep "Developer ID Installer" | head -1 | sed 's/.*"\(.*\)"/\1/')
rm -f "$PKG"
if [ -n "$INSTALLER" ]; then
    productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK" \
        --sign "$INSTALLER" --timestamp "$PKG"
    SIGNED=1
else
    productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK" "$PKG"
    SIGNED=0
fi
echo "wrote $PKG"

say "what the package says about itself"
pkgutil --check-signature "$PKG" || true
installer -pkginfo -pkg "$PKG"

say "done"
if [ "$SIGNED" = 0 ]; then
    echo "No \"Developer ID Installer\" certificate on this Mac, so the package is UNSIGNED."
    echo "It is for testing only: Gatekeeper refuses it when opened, most management systems refuse"
    echo "to deploy it, and Apple will not notarise it. Make the certificate at"
    echo "https://developer.apple.com/account/resources/certificates, download it, and run this again."
elif [ "$RELEASE" = 0 ]; then
    echo "The package is signed but the app inside is a development build. Run release.sh, then this."
else
    echo "The package is signed and not yet notarised. To finish it:"
    echo
    echo "  xcrun notarytool submit \"$PKG\" --keychain-profile $KEYCHAIN_PROFILE --wait"
    echo "  xcrun stapler staple \"$PKG\""
    echo "  xcrun stapler validate \"$PKG\""
    echo "  spctl --assess --type install --verbose=2 \"$PKG\""
    echo
    echo "Read the status notarytool prints, not its exit code: it returns zero for a rejection."
    echo "Inside the dev shell, call it as: $XCRUN notarytool ..."
fi
echo
echo "To install without a window:  sudo installer -pkg \"$PKG\" -target /"
