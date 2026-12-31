#!/usr/bin/env bash
# 仅在 Electron 和 Node 验证通过后归档。参数同 sharp-electron-arm64.sh。
set -euo pipefail
root=$(realpath "$(dirname "$0")/../..")
src=$1
work=$2
sharp="$src/.work/sharp"
vips="$src/.work/sharp-libvips"
inputs="$vips/inputs"
dist="$src/dist/linux-arm64"
tested="$work/patched/node_modules/@img/sharp-linux-arm64/lib"
stage=$(mktemp -d "$work/pack.XXXXXXXX")
bin="$stage/linux-arm64"
sources="$stage/sources"
mkdir "$bin" "$sources" "$stage/archive"

# 核对用例实际加载的两个文件。原版 npm 模块和测试环境不进入候选包。
addon='sharp-linux-arm64-0.35.5.node'
lib=libvips-cpp.so.8.18.7
cp "$tested/$addon" "$tested/$lib" "$bin/"
(cd "$bin" && sha256sum "$addon" "$lib" | cmp - "$work/logs/candidate.sha256")
cp "$dist/versions.json" "$work/logs/summary.md" "$bin/"

# 本版 glibc arm64 构建下载 27 份源码和 5 个补丁。升级时须核对清单变化。
test "$(wc -l < "$inputs/SHA256SUMS")" -eq 32
(cd "$inputs" && sha256sum --strict -c SHA256SUMS)
for file in Cargo.lock .cargo/config.toml sources.tsv licenses/vips/LICENSE; do
  test -s "$inputs/$file" || { echo "缺少 $file" >&2; exit 1; }
done
test -d "$inputs/vendor"
cmp "$vips/THIRD-PARTY-NOTICES.md" "$dist/THIRD-PARTY-NOTICES.md"
cp -R "$inputs/licenses" "$bin/"
cp "$work"/{GPL-3,LGPL-3} "$bin/licenses/"
cp "$root/LICENSE" "$bin/licenses/dsh-desktop-linux-LICENSE"
for name in sharp-electron sharp sharp-libvips; do
  repo="$src/.work/$name"
  if [[ $name == sharp-electron ]]; then repo=$src; fi
  cp "$repo/LICENSE" "$bin/licenses/$name-LICENSE"
  if [[ $name != sharp ]]; then
    cp "$repo/THIRD-PARTY-NOTICES.md" "$bin/licenses/$name-NOTICES.md"
  fi
  # 保存打过补丁的工作树和原始补丁。限定受版本控制的文件，不扫缓存或凭据。
  echo "$name $(git -C "$repo" rev-parse HEAD)" >> "$bin/revisions.txt"
  mkdir "$sources/$name"
  git -C "$repo" ls-files -z -- . ':!.npmrc' | tar -cC "$repo" --null -T - | tar -xC "$sources/$name"
done
# 补丁新建的两个文件和容器入口均未被 git 跟踪。
mkdir -p "$sources/sharp-libvips"/{extra,build}
cp "$vips"/extra/glib_wrapper.{c,h} "$sources/sharp-libvips/extra/"
cp "$root/scripts/ci/sharp-libvips-inputs.sh" "$sources/sharp-libvips/build/"
cp -R "$sharp/node_modules/node-addon-api" "$sources/"
cp "$sources/node-addon-api/LICENSE.md" "$bin/licenses/node-addon-api-LICENSE.md"
cp "$sharp/package-lock.json" "$sources/sharp/"
cp "$work/stock/package-lock.json" "$sources/test-package-lock.json"
cp "$root/.github/workflows/sharp-electron-arm64.yml" "$root"/scripts/ci/sharp-* "$sources/"
echo "dsh-desktop-linux $(git -C "$root" rev-parse HEAD)" >> "$bin/revisions.txt"
cp "$bin/revisions.txt" "$sources/"

cd "$stage"
tar -czf archive/linux-arm64.tar.gz linux-arm64
tar -czf archive/sources.tar.gz sources -C "$vips" --transform='s,^inputs,sources/inputs,' inputs
cd archive
sha256sum linux-arm64.tar.gz sources.tar.gz > SHA256SUMS
sha256sum -c SHA256SUMS
mv -T "$stage/archive" "$work/archive"
