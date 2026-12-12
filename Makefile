THEOS ?= /opt/theos
ifeq ($(SIM),1)
# Simulator test build of the SpringBoard part alone (make SIM=1)
TARGET := simulator:clang:latest:15.0
ARCHS = x86_64
else
TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e
endif
THEOS_PACKAGE_SCHEME ?= rootless
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

# Package architecture follows the scheme: rootless (iphoneos-arm64), roothide (iphoneos-arm64e, needs
# roothide's Theos) or rootful (iphoneos-arm). Build rootful with: make package THEOS_PACKAGE_SCHEME=
ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
THEOS_PACKAGE_ARCH = iphoneos-arm64
else ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
THEOS_PACKAGE_ARCH = iphoneos-arm64e
else
THEOS_PACKAGE_ARCH = iphoneos-arm
endif

# SpringBoard: player pages, the volume mixer, settings and Now Playing
TWEAK_NAME = Mixer
Mixer_FILES = Tweak.x
Mixer_CFLAGS = -fobjc-arc
# make MEMTEST=1: test build with the Control Center open/close memory test (memtest file trigger)
ifeq ($(MEMTEST),1)
Mixer_CFLAGS += -DMS_MEMTEST=1
endif
Mixer_FRAMEWORKS = Foundation UIKit AVFoundation
ifeq ($(SIM),1)
Mixer_LOGOS_DEFAULT_GENERATOR = internal
endif

include $(THEOS_MAKE_PATH)/tweak.mk

ifneq ($(SIM),1)
# app: inside media apps; audio: audiomxd (iOS 17+); headset: mediaremoted (headphone presses); outputmodule: Output Volume modules (iOS 17+); audio15/audio14: mediaserverd (iOS 14-16); ctl: mixerctl
SUBPROJECTS += app audio audio15 audio14 headset prefs ccmodule playermodule outputmodule ctl
include $(THEOS_MAKE_PATH)/aggregate.mk
endif
