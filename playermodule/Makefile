TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MixerPlayerModule
MixerPlayerModule_FILES = MSPlayerModule.m
MixerPlayerModule_CFLAGS = -fobjc-arc
MixerPlayerModule_FRAMEWORKS = UIKit
MixerPlayerModule_PRIVATE_FRAMEWORKS = ControlCenterUIKit
MixerPlayerModule_LDFLAGS += -F$(THEOS)/sdks/iPhoneOS16.5.sdk/System/Library/PrivateFrameworks
MixerPlayerModule_INSTALL_PATH = /Library/ControlCenter/Bundles

include $(THEOS_MAKE_PATH)/bundle.mk
