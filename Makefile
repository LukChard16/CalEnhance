TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
ARCHS = arm64 arm64e
DEBUG = 0
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = CalEnhance
CalEnhance_FILES = Tweak.xm
CalEnhance_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-parameter -Wno-unused-variable -Wno-objc-method-access
CalEnhance_FRAMEWORKS = Foundation UIKit EventKit
CalEnhance_LDFLAGS = -Wl,-undefined,dynamic_lookup -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk

# 偏好设置 bundle 已预编译好放在 layout/（见 prefs/ 子工程），打包时随 layout 一起带上

after-stage::
	$(ECHO_NOTHING)cp -f control $(THEOS_STAGING_DIR)/DEBIAN/control 2>/dev/null || true$(ECHO_END)
