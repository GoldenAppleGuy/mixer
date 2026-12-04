TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MixerApp
MixerApp_FILES = Tweak.x
MixerApp_CFLAGS = -fobjc-arc
MixerApp_FRAMEWORKS = Foundation UIKit MediaPlayer AVKit

include $(THEOS_MAKE_PATH)/tweak.mk
