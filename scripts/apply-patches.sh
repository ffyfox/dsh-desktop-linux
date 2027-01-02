#!/usr/bin/env bash
# 按文件名顺序将 patches/*.patch 应用到 ./upstream。
#
#   ./scripts/apply-patches.sh          # 打补丁
#   ./scripts/apply-patches.sh --check  # 从上游 HEAD 顺序试打，不读写本地改动
#   ./scripts/apply-patches.sh --revert # 反打补丁
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM="$ROOT/upstream"
PATCH_DIR="$ROOT/patches"

MODE="apply"
case "${1:-}" in
  --check)  MODE="check" ;;
  --revert) MODE="revert" ;;
  "")       ;;
  *) echo "未知参数：$1" >&2; exit 2 ;;
esac

[[ -d "$UPSTREAM/.git" ]] || { echo "找不到 $UPSTREAM，先跑 scripts/fetch-upstream.sh" >&2; exit 1; }

shopt -s nullglob
patches=("$PATCH_DIR"/*.patch)
if (( ${#patches[@]} == 0 )); then
  echo "==> patches/ 里没有 .patch 文件，无事可做"
  exit 0
fi

# --revert 要逆序撤销
if [[ "$MODE" == "revert" ]]; then
  for (( i=${#patches[@]}-1; i>=0; i-- )); do
    p="${patches[$i]}"
    echo "==> revert $(basename "$p")"
    git -C "$UPSTREAM" apply --reverse "$p"
  done
  echo "==> 全部撤销完成"
  exit 0
fi

# 0018 等补丁的部分上下文来自前序补丁。临时索引逐个累积改动，新对象也只写入临时目录。
if [[ "$MODE" == "check" ]]; then
  work="$(mktemp -d /tmp/dsh-patch-check-XXXXXX)"
  trap 'rm -rf -- "$work"' EXIT
  objects="$(git -C "$UPSTREAM" rev-parse --path-format=absolute --git-path objects)"
  export GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects${GIT_ALTERNATE_OBJECT_DIRECTORIES:+:$GIT_ALTERNATE_OBJECT_DIRECTORIES}"
  export GIT_INDEX_FILE="$work/index" GIT_OBJECT_DIRECTORY="$work/objects"
  mkdir "$GIT_OBJECT_DIRECTORY"
  git -C "$UPSTREAM" read-tree HEAD
  for p in "${patches[@]}"; do
    echo "==> check $(basename "$p")"
    git -C "$UPSTREAM" apply --cached "$p"
  done
else
  for p in "${patches[@]}"; do
    echo "==> apply $(basename "$p")"
    git -C "$UPSTREAM" apply "$p"
  done
fi

echo "==> 完成（$MODE）"
