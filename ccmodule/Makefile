TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MixerVolumeModule
MixerVolumeModule_FILES = MSMixerModule.m
MixerVolumeModule_CFLAGS = -fobjc-arc
MixerVolumeModule_FRAMEWORKS = UIKit
MixerVolumeModule_PRIVATE_FRAMEWORKS = ControlCenterUIKit
MixerVolumeModule_LDFLAGS += -F$(THEOS)/sdks/iPhoneOS16.5.sdk/System/Library/PrivateFrameworks
MixerVolumeModule_INSTALL_PATH = /Library/ControlCenter/Bundles

include $(THEOS_MAKE_PATH)/bundle.mk
