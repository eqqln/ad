#!/bin/bash
# 在 macOS runner / 本地 Mac 上编译全部插件，产出自包含 arm64 dylib
set -e
cd "$(dirname "$0")"
ROOT="$(pwd)"
OUT="$ROOT/../release"
mkdir -p "$OUT"

echo "SDK: $(xcrun --sdk iphoneos --show-sdk-path)"

for d in "$ROOT"/0*/; do
  [ -d "$d" ] || continue
  name=$(basename "$d")
  echo ""
  echo "===== 编译 $name ====="
  make -C "$d" clean >/dev/null 2>&1 || true
  if make -C "$d" -j2; then
    dylib=$(find "$d" -maxdepth 1 -name '*.dylib' -type f | head -1)
    if [ -n "$dylib" ]; then
      cp "$dylib" "$OUT/"
      echo "OK -> $OUT/$(basename "$dylib")"
    else
      echo "ERROR: $name 未产出 dylib"
      exit 1
    fi
  else
    echo "ERROR: $name 编译失败"
    exit 1
  fi
done

echo ""
echo "===== 产物 ====="
ls -lh "$OUT"/*.dylib
