#!/bin/bash
# 拉取远端 -> rebase -> 删除错误日志 -> 推送（带重试）
cd "$(dirname "$0")"
TOK=$(cat /tmp/ghtok.txt)
URL="https://x-access-token:${TOK}@github.com/eqqln/ad.git"

for i in $(seq 1 15); do
  if git -c credential.helper= fetch -q "$URL" main 2>/dev/null; then
    git -c user.name=dev -c user.email=dev@local rebase FETCH_HEAD >/dev/null 2>&1 || { echo "REBASE FAIL"; git rebase --abort 2>/dev/null; exit 1; }
    break
  fi
  echo "fetch retry $i"; sleep 5
done

if [ -f BUILD_ERROR.log ]; then
  git rm -q --cached BUILD_ERROR.log 2>/dev/null
  rm -f BUILD_ERROR.log
  git -c user.name=dev -c user.email=dev@local commit -q -m "chore: 清理错误日志" || true
fi

for i in $(seq 1 30); do
  if git -c credential.helper= push "$URL" HEAD:main 2>&1 | tail -2 | grep -q "main -> main\|Everything up-to-date"; then
    echo "PUSH OK after $i"; exit 0
  fi
  echo "push retry $i"; sleep 6
done
echo "PUSH FAILED"; exit 1
