TARGET = iphone:clang:16.5:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

# 打包方案由 CI 通过环境变量注入（THEOS_PACKAGE_SCHEME=roothide）
# 本地构建时按环境取消注释：
# export THEOS_PACKAGE_SCHEME = roothide
# export THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ScreenCoreSwipe
ScreenCoreSwipe_FILES = Tweak.xm
ScreenCoreSwipe_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
ScreenCoreSwipe_FRAMEWORKS = UIKit AudioToolbox
# ScreenCore 的类由 ScreenCore.dylib 在运行时提供，链接期不解析
ScreenCoreSwipe_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
