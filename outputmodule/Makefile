TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
include $(THEOS)/makefiles/common.mk
# one source, three modules: switchable, pinned to the iPhone speaker, pinned to the route
BUNDLE_NAME = OutputVolumeModule SpeakerVolumeModule RouteVolumeModule
COMMON_FRAMEWORKS = UIKit AVFoundation
OutputVolumeModule_FILES = OVModule.m
OutputVolumeModule_CFLAGS = -fobjc-arc -DOVPIN=0
OutputVolumeModule_RESOURCE_DIRS = Resources
SpeakerVolumeModule_FILES = OVModule.m
SpeakerVolumeModule_CFLAGS = -fobjc-arc -DOVPIN=1
SpeakerVolumeModule_RESOURCE_DIRS = ResSpeaker
RouteVolumeModule_FILES = OVModule.m
RouteVolumeModule_CFLAGS = -fobjc-arc -DOVPIN=2
RouteVolumeModule_RESOURCE_DIRS = ResRoute
$(foreach b,$(BUNDLE_NAME),$(eval $(b)_FRAMEWORKS = $(COMMON_FRAMEWORKS)) $(eval $(b)_PRIVATE_FRAMEWORKS = ControlCenterUIKit) $(eval $(b)_LDFLAGS += -F$(THEOS)/sdks/iPhoneOS16.5.sdk/System/Library/PrivateFrameworks) $(eval $(b)_INSTALL_PATH = /Library/ControlCenter/Bundles))
include $(THEOS_MAKE_PATH)/bundle.mk
