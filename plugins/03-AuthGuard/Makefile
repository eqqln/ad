NAME := AuthGuard
SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC := xcrun --sdk iphoneos clang
CFLAGS := -arch arm64 -isysroot $(SDK) -fobjc-arc -fobjc-runtime=ios-12.0 -O2 -dynamiclib \
  -install_name @executable_path/Frameworks/$(NAME).dylib \
  -framework Foundation -framework UIKit -framework SystemConfiguration -framework CFNetwork -framework CoreGraphics

$(NAME).dylib: Tweak.m ../Hooking.h ../fishhook/fishhook.c
	$(CC) $(CFLAGS) -I.. -o $@ Tweak.m ../fishhook/fishhook.c

clean:
	rm -f $(NAME).dylib

.PHONY: clean
