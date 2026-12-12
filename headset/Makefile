TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

# mediaremoted: tells SpringBoard about play/pause presses from headphones (Play and Pause All)
TWEAK_NAME = MixerHeadset
MixerHeadset_FILES = Tweak.x
MixerHeadset_CFLAGS = -fobjc-arc
MixerHeadset_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
