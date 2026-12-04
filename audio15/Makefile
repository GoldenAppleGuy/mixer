TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MixerAudio15
MixerAudio15_FILES = Tweak.x
MixerAudio15_CFLAGS = -fobjc-arc
MixerAudio15_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
