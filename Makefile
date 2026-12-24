THEOS_PACKAGE_SCHEME ?= rootless
TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VoiceBridge

VoiceBridge_FILES = \
	Shared/VBPrefs.m \
	Engine/VBRealtimeClient.m \
	Engine/VBASRClient.m \
	Tweak/VBAudioHook.m

VoiceBridge_CFLAGS = -fobjc-arc -I$(CURDIR)/Shared -I$(CURDIR)/Engine
PTRAUTH_FLAG := $(shell clang --target=arm64e-apple-ios15.0 -fno-ptrauth-objc-class-ro -x objective-c -c /dev/null -o /dev/null 2>/dev/null && echo -fno-ptrauth-objc-class-ro)
VoiceBridge_CFLAGS += $(PTRAUTH_FLAG)

VoiceBridge_FRAMEWORKS = UIKit Foundation Network AudioToolbox AVFoundation CoreAudio QuartzCore

SUBPROJECTS += Prefs

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
