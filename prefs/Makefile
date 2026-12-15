TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MixerPrefs
MixerPrefs_FILES = MSRootListController.m MSAppAudio.m
MixerPrefs_CFLAGS = -fobjc-arc
MixerPrefs_FRAMEWORKS = UIKit
MixerPrefs_PRIVATE_FRAMEWORKS = Preferences
MixerPrefs_LDFLAGS += -F$(THEOS)/sdks/iPhoneOS16.5.sdk/System/Library/PrivateFrameworks
MixerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
