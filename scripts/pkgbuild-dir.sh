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

# 只在空目录或已识别的构建目录中更新文件。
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
if [[ ! -f "$OUT/$marker" ]]; then
  occupied="$(find "$OUT" -mindepth 1 -maxdepth 1 -printf x -quit)"
  if [[ -n "$occupied" ]]; then
    # 无清单的旧版只认默认目录，读取历史包名但不执行旧 PKGBUILD。
    legacy=""
    if [[ "$OUT" == "$ROOT/pkgbuild" && -f "$OUT/PKGBUILD" && ! -L "$OUT/PKGBUILD" ]]; then
      legacy="$(sed -En 's/^pkgname=(dsh-desktop-linux|deepseek-harness-desktop)$/\1/p' "$OUT/PKGBUILD")"
    fi
    if [[ -z "$legacy" || ! -f "$OUT/$legacy.install" || -L "$OUT/$legacy.install" ]]; then
      echo "错误：无法确认 $OUT 是本项目生成的目录，请另选空目录" >&2
      exit 1
    fi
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
  while IFS= read -r entry; do
    # 兼容旧清单的 SHA-256 前缀，只接受单个本地文件名。
    [[ "$entry" =~ ^([0-9a-f]{64}[[:space:]]{2})?([[:alnum:]_.+-]+\.(patch|png|install))$ ]] || continue
    name="${BASH_REMATCH[2]}"
    if [[ ! -v current[$name] && -f "$OUT/$name" && ! -L "$OUT/$name" ]]; then
      rm -- "$OUT/$name"
    fi
  done < "$OUT/$marker"
fi
mv -fT -- "$manifest" "$OUT/$marker"

# makepkg -si 遇到同名成品会直接安装。只清理本机当前版本，保留源码包和其他构建。
version="$(sed -n 's/^pkgver=//p' "$ROOT/PKGBUILD")"
release="$(sed -n 's/^pkgrel=//p' "$ROOT/PKGBUILD")"
base="$pkgname_parsed-$version-$release-$(uname -m).pkg.tar"
if [[ "$base" == */* || -z "$pkgname_parsed" || -z "$version" || -z "$release" ]]; then
  echo "错误：无法确定当前 Arch 包名，未清理旧包" >&2
  exit 1
fi
for package in "$OUT/$base"{,.zst,.xz,.gz,.bz2,.lz4,.lrz,.lzo,.Z,.lz}; do
  [[ -f "$package" ]] || continue
  echo "清理同名旧包：$package"
  rm -- "$package"
  if [[ -f "$package.sig" ]]; then
    rm -- "$package.sig"
  fi
done

echo "==> 已摊平 ${#patches[@]} 个补丁、${#assets[@]} 个本地资产到 $OUT"

echo "若自定义 PKGDEST 且已有同名包，请给 makepkg 加 -f 强制重建。"
echo "仅构建 Arch 包："
printf '  cd %q && makepkg -C -s --nocheck\n' "$OUT"
echo "构建并安装 Arch 包："
printf '  cd %q && makepkg -si\n' "$OUT"
