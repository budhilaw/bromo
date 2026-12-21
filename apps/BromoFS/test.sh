#!/bin/sh
# Build the extension's volume and run it against a formatted image.
#
#   apps/BromoFS/test.sh            builds libntfs_ffi.a, formats an image and runs the checks
#
# The image is formatted by the command line tool rather than checked in, because a volume the tests
# must trust is one this workspace made. Nothing here touches a drive: the image is a file and every
# write the checks make lands in it.
#
# The extension's entry point is built too, with its @main left off so the test keeps its own.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
WORK="$HERE/build/test"
IMAGE="$WORK/volume.img"
SIZE=67108864
DEPLOY=15.4

rm -rf "$WORK"
mkdir -p "$WORK"

# The engine is built here when its source is beside this, and taken from engine/ when it is not.
if [ -d "$ROOT/crates" ]; then
    (cd "$ROOT" && nix develop -c cargo build --release -p ntfs-ffi -p bromo-cli)
    ENGINE="$ROOT/target/release"
    MODULEMAP="$ROOT/apps/NTFSVolume/Sources/CNTFS/module.modulemap"
else
    ENGINE="$ROOT/engine/$(uname -m | sed 's/arm64/aarch64/')-apple-darwin"
    MODULEMAP="$ROOT/engine/module.modulemap"
    [ -f "$ENGINE/libntfs_ffi.a" ] || { echo "no engine at $ENGINE, run tools/fetch-engine.sh" >&2; exit 1; }
fi
"$ENGINE/bromo" format "$IMAGE" --size "$SIZE" --whole-disk --label BROMOFS >/dev/null

[ -s "$IMAGE" ] || { echo "no image was formatted" >&2; exit 1; }

env -u DEVELOPER_DIR -u SDKROOT /usr/bin/swiftc -wmo -parse-as-library -module-name NTFSVolume \
    -target "$(uname -m)-apple-macos$DEPLOY" \
    -Xcc -fmodule-map-file="$MODULEMAP" \
    -emit-module-path "$WORK/NTFSVolume.swiftmodule" \
    -c -o "$WORK/NTFSVolume.o" "$ROOT"/apps/NTFSVolume/Sources/NTFSVolume/*.swift

env -u DEVELOPER_DIR -u SDKROOT /usr/bin/swiftc -parse-as-library -module-name BromoFSTests \
    -target "$(uname -m)-apple-macos$DEPLOY" \
    -I "$WORK" -Xcc -fmodule-map-file="$MODULEMAP" \
    -o "$WORK/tests" \
    -DBROMO_TESTING \
    "$HERE/Sources/FileSystem.swift" "$HERE/Sources/Volume.swift" "$HERE/Sources/Items.swift" \
    "$HERE/Sources/Maintenance.swift" "$HERE/Sources/Extension.swift" "$HERE/Sources/Events.swift" \
    "$HERE/Tests/VolumeTests.swift" \
    "$WORK/NTFSVolume.o" -L "$ENGINE" -lntfs_ffi -framework Security

BROMO_TEST_IMAGE="$IMAGE" env -u DEVELOPER_DIR -u SDKROOT "$WORK/tests"
