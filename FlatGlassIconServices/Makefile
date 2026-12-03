include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = FlatGlassIconServices

FlatGlassIconServices_FILES = $(wildcard *.m)
FlatGlassIconServices_FRAMEWORKS = Foundation CoreGraphics CoreFoundation
FlatGlassIconServices_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

FlatGlassIconServices_CFLAGS = -fobjc-arc -O2
FlatGlassIconServices_LIBRARIES = compression

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
FlatGlassIconServices_CFLAGS += -DFG_ROOTHIDE=1
FlatGlassIconServices_LIBRARIES += roothide
endif

include $(THEOS_MAKE_PATH)/library.mk
