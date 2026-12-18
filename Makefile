# Cadenza (internal name: Tempo) - a local-music player for the iPod touch 2G - 7G and iPhones (iOS 4.2.1 - 15)
#
# Built with Theos. This machine has no iOS linker, so the toolchain/bin shims
# route compiling to the host clang and armv6/armv7 linking/signing to tools/ios4ld.py.
# The arm64 slice uses a modern SDK (theos/sdks iPhoneOS15.6.sdk), ld64.lld and Procursus ldid (see DEVELOPMENT.md).
# On a machine with a real Theos iOS toolchain, delete the SDKBINPATH line.

export THEOS ?= $(HOME)/theos
SDKBINPATH = $(CURDIR)/toolchain/bin
export IOS4_SDK = $(THEOS)/sdks/iPhoneOS4.3.sdk

ARCHS = armv6 armv7 armv7s arm64
TARGET = iphone:clang:4.3:4.0
THEOS_PACKAGE_SCHEME =
FINALPACKAGE = 1
INSTALL_TARGET_PROCESSES = Tempo

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Tempo
OPUS = third_party/opus
OPUS_FILES = $(wildcard $(OPUS)/celt/*.c $(OPUS)/silk/*.c $(OPUS)/src/*.c)
# playback engine code shared by the app and the background service
SHARED_FILES = src/TPEngines.m src/TPPlayerCore.m src/TPIPC.m src/TPTags.m src/TPID3.m src/tp_opusfile.c src/tp_flac.c src/tp_mp4.c src/tp_mp4opus.c src/tp_eq.c $(OPUS_FILES)
APP_FILES = $(filter-out $(SHARED_FILES),$(wildcard src/*.m))
Tempo_FILES = $(APP_FILES) $(SHARED_FILES)
Tempo_FRAMEWORKS = UIKit Foundation CoreFoundation CoreGraphics QuartzCore AudioToolbox ImageIO
Tempo_CFLAGS = -fno-objc-arc -O2 -Wall -Wno-unused-variable \
	-DHAVE_CONFIG_H -I$(OPUS) -I$(OPUS)/include -I$(OPUS)/celt -I$(OPUS)/silk -I$(OPUS)/silk/fixed -I$(OPUS)/src -Isrc -Ithird_party/dr_flac -w
Tempo_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/application.mk

# tempod: the background player service (launchd keeps it alive, see layout/Library/LaunchDaemons)
TOOL_NAME = tempod
tempod_FILES = daemon/main.m $(SHARED_FILES)
tempod_FRAMEWORKS = Foundation CoreFoundation AudioToolbox
tempod_INSTALL_PATH = /usr/libexec
tempod_CFLAGS = $(Tempo_CFLAGS) -Idaemon
tempod_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk

after-install::
	install.exec "uicache >/dev/null 2>&1; killall -9 SpringBoard >/dev/null 2>&1 || true"
