TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MixerAudio
MixerAudio_FILES = Tweak.x
MixerAudio_CFLAGS = -fobjc-arc
MixerAudio_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
