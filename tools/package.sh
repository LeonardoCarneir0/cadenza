#!/bin/sh
# Builds a .deb without fakeroot (useful in sandboxes / CI where libfakeroot cannot run).
# Normal route: `make package`.
#
#   tools/package.sh [variant]
#
#   universal (default)  armv6 + armv7 + arm64 in one fat binary; installs on every supported device
#                        (iPod touch 2G - 7G, iPhone 3GS ... and newer). The postinst enables the background
#                        service only on devices that cannot multitask.
#   armv6                iPod touch 2G only (iOS 4.2.1): smallest armv6 build, includes the tempod service.
#   armv7                iPod touch 3G / 4G / 5G (iOS 5 - 9): armv7 only, no tempod service (not needed there).
#   arm64                64-bit devices only (iPod touch 6G / 7G, iPhone 5s ... SE, iOS 7 - 15): no tempod service.
#   ipa                  the same arm64 build as an .ipa for TrollStore (packages/Cadenza_<version>_arm64.ipa).
#   rootless             the same arm64 build for rootless jailbreaks (Dopamine, palera1n rootless): files under
#                        /var/jb, Architecture iphoneos-arm64, rootless postinst/prerm (tools/rootless).
#
# Output: packages/com.ios4music.tempo_<version>_iphoneos-arm[_armv6|_armv7].deb
set -e
cd "$(dirname "$0")/.."
export THEOS="${THEOS:-$HOME/theos}"

VARIANT="${1:-universal}"
ROOTLESS=0
IPA=0
case "$VARIANT" in
    universal|all)              ARCHS_="armv6 armv7 armv7s arm64"; SUFFIX=""; WANT="armv6,armv7,armv7s,arm64"; SERVICE=1 ;;
    armv6|ipod2g|ipod2)         ARCHS_="armv6";       SUFFIX="_armv6";  WANT="armv6";       SERVICE=1 ;;
    armv7|ipod3|ipod4|ipod5)    ARCHS_="armv7";       SUFFIX="_armv7";  WANT="armv7";       SERVICE=0 ;;
    armv7s|iphone5|iphone5c)    ARCHS_="armv7s";      SUFFIX="_armv7s"; WANT="armv7s";      SERVICE=0 ;;
    arm64|ipod6|ipod7|iphone)   ARCHS_="arm64";       SUFFIX="_arm64";  WANT="arm64";       SERVICE=0 ;;
    rootless|dopamine)          ARCHS_="arm64";       SUFFIX="";        WANT="arm64";       SERVICE=0; ROOTLESS=1 ;;
    ipa|trollstore)             ARCHS_="arm64";       SUFFIX="";        WANT="arm64";       SERVICE=0; IPA=1 ;;
    *) echo "usage: $0 [universal|armv6|armv7|armv7s|arm64|rootless|ipa]" >&2; exit 2 ;;
esac

rm -rf .theos                                  # never reuse binaries built for another variant
# Stages .theos/_ (the final fakeroot step may fail; that's fine). Theos' own .deb goes to a scratch dir
# so a failed fakeroot step can never leave a stub in packages/.
make ARCHS="$ARCHS_" THEOS_PACKAGE_DIR="$PWD/.theos/pkg-scratch" package >/dev/null 2>&1 || true
[ -f .theos/_/DEBIAN/control ] || { echo "staging failed - run 'make ARCHS=\"$ARCHS_\"' to see why" >&2; exit 1; }

if [ "$SERVICE" = 0 ]; then
    rm -f .theos/_/usr/libexec/tempod .theos/_/Library/LaunchDaemons/com.ios4music.tempod.plist
    rmdir .theos/_/usr/libexec .theos/_/usr .theos/_/Library/LaunchDaemons .theos/_/Library 2>/dev/null || true
fi

python3 tools/verify_binary.py .theos/_/Applications/Tempo.app/Tempo "$WANT" >/dev/null \
    || { python3 tools/verify_binary.py .theos/_/Applications/Tempo.app/Tempo "$WANT"; exit 1; }
if [ "$SERVICE" = 1 ]; then
    python3 tools/verify_binary.py .theos/_/usr/libexec/tempod "$WANT" >/dev/null \
        || { python3 tools/verify_binary.py .theos/_/usr/libexec/tempod "$WANT"; exit 1; }
fi

if [ "$IPA" = 1 ]; then
    # TrollStore: Payload/<app>, zipped. It installs the app itself and keeps the entitlements embedded in the signature.
    command -v zip >/dev/null || { echo "needs zip" >&2; exit 1; }
    VER=$(sed -n 's/^Version: //p' .theos/_/DEBIAN/control)
    rm -rf .theos/ipa && mkdir -p .theos/ipa/Payload packages
    cp -R .theos/_/Applications/Tempo.app .theos/ipa/Payload/Tempo.app
    OUT="$PWD/packages/Cadenza_${VER}_arm64.ipa"
    rm -f "$OUT"
    (cd .theos/ipa && zip -q -r -9 -X "$OUT" Payload)
    echo "built packages/$(basename "$OUT") ($(du -k "$OUT" | cut -f1) KB, slices: arm64, for TrollStore)"
    exit 0
fi

ARCH_FIELD=iphoneos-arm
if [ "$ROOTLESS" = 1 ]; then
    # rootless layout: dpkg on these jailbreaks installs everything below /var/jb
    mkdir -p .theos/_/var/jb
    mv .theos/_/Applications .theos/_/var/jb/Applications
    sed -i -e 's/^Architecture: .*/Architecture: iphoneos-arm64/' -e 's#file:///Applications/#file:///var/jb/Applications/#' .theos/_/DEBIAN/control
    cp tools/rootless/postinst tools/rootless/prerm .theos/_/DEBIAN/
    chmod 755 .theos/_/DEBIAN/postinst .theos/_/DEBIAN/prerm
    ARCH_FIELD=iphoneos-arm64
fi

mkdir -p packages
VER=$(sed -n 's/^Version: //p' .theos/_/DEBIAN/control)
OUT="packages/com.ios4music.tempo_${VER}_${ARCH_FIELD}${SUFFIX}.deb"
rm -f "$OUT"
dpkg-deb --root-owner-group -Zgzip -b .theos/_ "$OUT" >/dev/null
echo "built $OUT ($(du -k "$OUT" | cut -f1) KB, slices: $WANT, service: $([ "$SERVICE" = 1 ] && echo included || echo none))"
