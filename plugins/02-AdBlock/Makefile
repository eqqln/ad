NAME := AdBlock
SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC := xcrun --sdk iphoneos clang
CFLAGS := -arch arm64 -isysroot $(SDK) -fobjc-arc -fobjc-runtime=ios-12.0 -O2 -dynamiclib \
  -install_name @executable_path/Frameworks/$(NAME).dylib \
  -framework Foundation -framework UIKit -framework WebKit

# hook 全部通过 ObjC runtime 完成，fishhook 仅为兼容模板保留，本插件未使用
$(NAME).dylib: Tweak.m ../Hooking.h ../fishhook/fishhook.c
	$(CC) $(CFLAGS) -I.. -o $@ Tweak.m ../fishhook/fishhook.c

clean:
	rm -f $(NAME).dylib

.PHONY: clean
