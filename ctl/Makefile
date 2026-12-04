TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TOOL_NAME = mixerctl
mixerctl_FILES = main.m
mixerctl_CFLAGS = -fobjc-arc
mixerctl_FRAMEWORKS = Foundation
mixerctl_INSTALL_PATH = /usr/bin
mixerctl_CODESIGN_FLAGS = -S

include $(THEOS_MAKE_PATH)/tool.mk
