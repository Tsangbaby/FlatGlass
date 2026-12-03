include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = FlatGlassRefresh

FlatGlassRefresh_FILES = $(wildcard *.m)
FlatGlassRefresh_FRAMEWORKS = Foundation UIKit
FlatGlassRefresh_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
FlatGlassRefresh_CFLAGS = -fobjc-arc -O2

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
FlatGlassRefresh_CFLAGS += -DFG_ROOTHIDE=1
# SpringBoard reads the saved Mode through jbroot() when the daemon is absent.
FlatGlassRefresh_LIBRARIES += roothide
endif

include $(THEOS_MAKE_PATH)/library.mk
