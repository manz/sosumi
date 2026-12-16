#!/bin/sh
# Builds a release's assets in zig-out/release: one zip per codec holding its sm1 image with
# LICENSE and NOTICE, and SHA1SUMS over the images. The .json source maps stay out of the
# release; `zig build sm1` writes them next to the images for debugging.
#
#     tools/release.sh 0.2.0
set -eu
cd "$(dirname "$0")/.."
v=${1:?usage: tools/release.sh VERSION}
out=zig-out/release
zig build sm1
rm -rf "$out"
mkdir -p "$out"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
for c in aac mp3 alac opus; do
	d="$t/sosumi-$v-$c"
	mkdir "$d"
	cp "zig-out/sm1/$c.x17i" LICENSE NOTICE "$d/"
	(cd "$t" && zip -qrX - "sosumi-$v-$c") >"$out/sosumi-$v-$c.zip"
done
(cd zig-out/sm1 && shasum -a 1 aac.x17i mp3.x17i alac.x17i opus.x17i) >"$out/SHA1SUMS"
ls -l "$out"
cat "$out/SHA1SUMS"
