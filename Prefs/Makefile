TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = VoiceBridgePrefs

VoiceBridgePrefs_FILES = VBRootListController.m VBPrefs.m
VoiceBridgePrefs_FRAMEWORKS = UIKit Foundation Network
VoiceBridgePrefs_PRIVATE_FRAMEWORKS = Preferences
VoiceBridgePrefs_INSTALL_PATH = /Library/PreferenceBundles
VoiceBridgePrefs_CFLAGS = -fobjc-arc -I$(CURDIR)

PTRAUTH_FLAG := $(shell clang --target=arm64e-apple-ios15.0 -fno-ptrauth-objc-class-ro -x objective-c -c /dev/null -o /dev/null 2>/dev/null && echo -fno-ptrauth-objc-class-ro)
VoiceBridgePrefs_CFLAGS += $(PTRAUTH_FLAG)

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/PreferenceLoader/Preferences/VoiceBridgePrefs.plist$(ECHO_END)
