#!/bin/bash
# 在 macOS runner / 本地 Mac 上编译全部插件，产出自包含 arm64 dylib
# 单个插件失败不中断，最后汇总失败列表，便于一次拿到所有错误
cd "$(dirname "$0")"
ROOT="$(pwd)"
OUT="$ROOT/../release"
mkdir -p "$OUT"

echo "SDK: $(xcrun --sdk iphoneos --show-sdk-path)"
echo ""

FAILED=""
OKED=""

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
      OKED="$OKED $name"
    else
      echo "ERROR: $name 未产出 dylib"
      FAILED="$FAILED $name"
    fi
  else
    echo "ERROR: $name 编译失败"
    FAILED="$FAILED $name"
  fi
done

echo ""
echo "===== 产物 ====="
ls -lh "$OUT"/*.dylib 2>/dev/null || echo "(无产物)"

echo ""
echo "成功:$OKED"
if [ -n "$FAILED" ]; then
  echo "失败:$FAILED"
  exit 1
fi
echo "全部编译成功"
