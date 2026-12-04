TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MixerAudio14
MixerAudio14_FILES = Tweak.x
MixerAudio14_CFLAGS = -fobjc-arc
MixerAudio14_FRAMEWORKS = Foundation CoreFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
