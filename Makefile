export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:14.0
export INSTALL_TARGET_PROCESSES = FreeFire

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MenuBridge
MenuBridge_FILES = MenuBridge.m
MenuBridge_CFLAGS = -fobjc-arc
MenuBridge_FRAMEWORKS = Foundation UIKit WebKit

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 FreeFire || true"
