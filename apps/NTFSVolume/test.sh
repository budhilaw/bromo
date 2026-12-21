#!/bin/sh
# Build what the package links against, make a volume to test it on, and run the tests.
#
#   apps/NTFSVolume/test.sh          builds libntfs_ffi.a, formats an image and runs swift test
#
# The image is formatted by the command line tool rather than checked in, because a volume the tests
# must trust is one this workspace made. Nothing here touches a drive: the tests load the image into
# memory and every write they make lands there.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
FIXTURE="$HERE/.build/fixture"
IMAGE="$FIXTURE/volume.img"
SIZE=67108864

mkdir -p "$FIXTURE"
rm -f "$IMAGE"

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
"$ENGINE/bromo" format "$IMAGE" --size "$SIZE" --whole-disk --label SWIFT >/dev/null

[ -s "$IMAGE" ] || { echo "no image was formatted" >&2; exit 1; }

cd "$HERE"
NTFS_VOLUME_TEST_IMAGE="$IMAGE" env -u DEVELOPER_DIR -u SDKROOT /usr/bin/swift test "$@"
