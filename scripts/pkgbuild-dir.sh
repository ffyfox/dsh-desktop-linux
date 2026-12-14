#!/usr/bin/env bash
# 组装一个可以直接 makepkg 的平铺目录。
#
#   ./scripts/pkgbuild-dir.sh [输出目录]      # 默认 ./pkgbuild
#
# 为什么需要它：makepkg 只在 PKGBUILD 所在目录里按 basename 找本地 source。把补丁放在
# patches/ 子目录里、source=('patches/0001-....patch') 会直接失败：
#
#   ==> ERROR: 0001-....patch was not found in the build directory and is not a URL.
#
# 所以可构建的目录必须是 PKGBUILD + 补丁 + 本地资产平铺在一起。仓库里保留 patches/ 是为了补丁
# 系列本身可读（编号 + README），要构建时用这个脚本摊平。
#
# 输出目录里的内容是完整可构建的：PKGBUILD、.install、每个补丁，以及补丁装不下的本地资产
# （assets/tray-linux.png，见 PKGBUILD 的 source 说明）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
OUT="${1:-$ROOT/pkgbuild}"

[[ -f "$ROOT/PKGBUILD" ]] || { echo "找不到 $ROOT/PKGBUILD" >&2; exit 1; }
[[ -d "$ROOT/patches" ]] || { echo "找不到 $ROOT/patches" >&2; exit 1; }

shopt -s nullglob
patches=("$ROOT"/patches/*.patch)
if (( ${#patches[@]} == 0 )); then
  echo "错误：$ROOT/patches 里没有 .patch 文件" >&2
  exit 1
fi

# 默认目录可直接复用。自定义目录必须为空或有生成清单。
marker=".dsh-pkgbuild-dir"
if [[ -L "${OUT%/}" ]]; then
  echo "错误：输出目录不能是符号链接：$OUT" >&2
  exit 1
fi
mkdir -p -- "$OUT"
OUT="$(realpath -e -- "$OUT")"
if [[ "$OUT" == "$ROOT" || "$OUT" == / || "$ROOT" == "$OUT/"* ]]; then
  echo "错误：输出目录不能是仓库根目录或上级目录：$OUT" >&2
  exit 1
fi

if [[ -L "$OUT/$marker" || ( -e "$OUT/$marker" && ! -f "$OUT/$marker" ) ]]; then
  echo "错误：生成标记不是普通文件：$OUT/$marker" >&2
  exit 1
fi
if [[ "$OUT" != "$ROOT/pkgbuild" && ! -f "$OUT/$marker" ]]; then
  occupied="$(find "$OUT" -mindepth 1 -maxdepth 1 -printf x -quit)"
  if [[ -n "$occupied" ]]; then
    echo "错误：自定义目录 $OUT 非空且没有生成清单，请另选空目录" >&2
    exit 1
  fi
fi

files=("$ROOT/PKGBUILD" "${patches[@]}")
# install= 通常写成 "$pkgname.install"，所以先把 pkgname 取出来再展开。
pkgname_parsed="$(sed -n 's/^pkgname=\([^ ]*\)$/\1/p' "$ROOT/PKGBUILD" | head -1)"
install_name="$(sed -n 's/^install=["'"'"']\{0,1\}\([^"'"'"']*\)["'"'"']\{0,1\}$/\1/p' "$ROOT/PKGBUILD" | head -1)"
install_name="${install_name//'$pkgname'/$pkgname_parsed}"
if [[ -n "$install_name" ]]; then
  [[ -f "$ROOT/$install_name" ]] || { echo "找不到 $ROOT/$install_name" >&2; exit 1; }
  files+=("$ROOT/$install_name")
fi

# 补丁装不下的本地资产同样按 basename 摊平：assets/ 下的 PNG 全部拷过去，实际用哪一个是
# PKGBUILD 的 source= 说了算（scripts/apply-patches.sh 的 ASSETS 是同一批资产的另一条路径）。
assets=("$ROOT"/assets/*.png)
files+=("${assets[@]}")

# 生成目录中的副本可替换。只按上次清单清理退役文件，不触碰其他文件。
cp --remove-destination -t "$OUT" -- "${files[@]}"
manifest="$(mktemp "$OUT/$marker.XXXXXX")"
trap 'rm -f -- "$manifest"' EXIT
declare -A current=()
for name in "${files[@]##*/}"; do
  current["$name"]=1
  printf '%s\n' "$name"
done > "$manifest"
if [[ -f "$OUT/$marker" ]]; then
  while IFS= read -r name; do
    [[ "$name" =~ ^[[:alnum:]_.+-]+\.(patch|png|install)$ ]] || continue
    if [[ ! -v current[$name] && -f "$OUT/$name" && ! -L "$OUT/$name" ]]; then
      rm -- "$OUT/$name"
    fi
  done < "$OUT/$marker"
fi
mv -fT -- "$manifest" "$OUT/$marker"

# makepkg -si 会复用旧包。清理本项目各版本的 Arch 包和签名，避开同前缀的其他包及备份。
pkg_suffix='[0-9][[:alnum:].+_]*-[0-9]+(\.[0-9]+)?-(x86_64|aarch64)\.pkg\.tar'
compression='(\.(zst|xz|gz|bz2|lz4|lrz|lzo|Z|lz))?'
for package in "$OUT"/*.pkg.tar*; do
  [[ -f "$package" && ! -L "$package" ]] || continue
  [[ "${package##*/}" =~ ^"$pkgname_parsed"-$pkg_suffix$compression(\.sig)?$ ]] || continue
  echo "清理旧包或签名：$package"
  rm -- "$package"
done

echo "==> 已摊平 ${#patches[@]} 个补丁、${#assets[@]} 个本地资产到 $OUT"

echo "若自定义 PKGDEST 且已有同名包，请给 makepkg 加 -f 强制重建。"
echo "仅构建 Arch 包："
printf '  cd %q && makepkg -C -s --nocheck\n' "$OUT"
echo "构建并安装 Arch 包："
printf '  cd %q && makepkg -si\n' "$OUT"
