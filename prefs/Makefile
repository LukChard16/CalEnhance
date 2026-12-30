TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
ARCHS = arm64 arm64e
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = CalEnhance
CalEnhance_FILES = CERootListController.m CEStepperCell.m CEColorCell.m
CalEnhance_INSTALL_PATH = /Library/PreferenceBundles
CalEnhance_FRAMEWORKS = UIKit
CalEnhance_PRIVATE_FRAMEWORKS = Preferences
CalEnhance_LDFLAGS = -Wl,-undefined,dynamic_lookup
CalEnhance_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/bundle.mk
