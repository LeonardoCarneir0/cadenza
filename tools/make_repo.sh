#!/bin/sh
# Rebuilds the Cydia / Sileo / Zebra source that GitHub Pages serves from docs/.
# Run after tools/package.sh universal, then commit docs/.
set -e
cd "$(dirname "$0")/.."
command -v dpkg-scanpackages >/dev/null || { echo "needs dpkg-scanpackages (dpkg-dev)" >&2; exit 1; }
rm -f docs/debs/*.deb
VER=$(sed -n 's/^Version: //p' control)
cp "packages/com.ios4music.tempo_${VER}_iphoneos-arm.deb" docs/debs/      # universal only: one package id, installs everywhere
cd docs
dpkg-scanpackages -m debs /dev/null > Packages 2>/dev/null
gzip -9 -k -f Packages
bzip2 -9 -k -f Packages
cat > Release <<REL
Origin: Cadenza
Label: Cadenza
Suite: stable
Version: 1.0
Codename: ios
Architectures: iphoneos-arm
Components: main
Description: Cadenza - a fast, beautiful music player for iPhone and iPod touch, iOS 4.2.1 - 17
REL
echo "repo index written to docs/ ($(grep -c '^Package:' Packages) package)"
