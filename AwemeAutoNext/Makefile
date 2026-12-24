TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AwemeAutoNext
AwemeAutoNext_FILES = Tweak.xm
AwemeAutoNext_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
AwemeAutoNext_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
