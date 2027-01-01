#!/usr/bin/env bash
# 让 ./upstream 变成可构建的样子：按文件名顺序打进 patches/*.patch，再把补丁格式装不下的
# 二进制资产放到上游树里的落点。
#
#   ./scripts/apply-patches.sh          # 打补丁 + 放置资产
#   ./scripts/apply-patches.sh --check  # 从上游 HEAD 顺序试打，不读写本地改动
#   ./scripts/apply-patches.sh --revert # 反打补丁 + 撤掉资产
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM="$ROOT/upstream"
PATCH_DIR="$ROOT/patches"

# 补丁装不下的二进制资产：相对仓库根的源 → 在上游树里的落点。
#
# 托盘 PNG（补丁 0013 用）是二进制，而 makepkg 用的是 GNU patch —— 它不支持 git 的二进制
# 补丁，所以这张图不能放进 patches/。它像上游的 resources/tray-windows.ico 一样直接住在源码
# 树里，只是这一份存在我们仓库的 assets/ 下（PKGBUILD 那条路径由 prepare() 自己 install）。
ASSETS=(
  'assets/tray-linux.png:apps/desktop/resources/tray-linux.png'
)

# 放置或撤掉上表里的资产。
# @param $1 remove 时删除，其余值安装
place_assets() {
  local action="$1" entry src target
  for entry in "${ASSETS[@]}"; do
    src="$ROOT/${entry%%:*}"
    target="$UPSTREAM/${entry#*:}"
    if [[ "$action" == "remove" ]]; then
      [[ -e "$target" ]] || continue
      echo "==> remove ${entry#*:}"
      rm -f "$target"
      continue
    fi
    [[ -f "$src" ]] || { echo "找不到 $src" >&2; exit 1; }
    echo "==> install ${entry#*:}"
    install -Dm644 "$src" "$target"
  done
}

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
  place_assets remove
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
  place_assets install
fi

echo "==> 完成（$MODE）"
