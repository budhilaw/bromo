#!/bin/sh
# Download the Bromo engine binaries this source links against, and check them against engine.lock.
#
# The engine's source is not in this repository. What comes down is a static library, the four
# command line tools the app carries, and the C header the Swift wrapper is written against.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LOCK="$ROOT/engine.lock"
BASE=${BROMO_ENGINE_BASE:-https://github.com/budhilaw/bromo/releases/download/engine}

target="$(uname -m | sed 's/arm64/aarch64/')-apple-darwin"
line=$(grep " $target\$" "$LOCK" || true)
[ -n "$line" ] || { echo "engine.lock has no engine for $target" >&2; exit 1; }
version=$(echo "$line" | cut -d' ' -f1)
expected=$(echo "$line" | cut -d' ' -f2)
name="bromo-engine-$version-$(echo "$expected" | cut -c1-12)-$target.tar.gz"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo "fetching $name"
curl --fail --location --silent --show-error -o "$work/$name" "$BASE/$name"
actual=$(shasum -a 256 "$work/$name" | cut -d' ' -f1)
if [ "$actual" != "$expected" ]; then
    echo "the download does not match engine.lock" >&2
    echo "  expected $expected" >&2
    echo "  received $actual" >&2
    exit 1
fi

rm -rf "$ROOT/engine"
mkdir -p "$ROOT/engine"
tar -xzf "$work/$name" -C "$ROOT/engine"
echo "engine $version for $target is in engine/"
