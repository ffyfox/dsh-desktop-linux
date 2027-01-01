#!/usr/bin/env bash
# 在实验 job 的干净检出中应用本项目补丁，再撤回独立 Node Host 相关改动。
set -euo pipefail
cd "$(dirname "$0")/../.."
archive=$1
test "$(git -C upstream rev-parse HEAD)" = c66d0951286d8351e85186dc50d660ae2703ba4c
test -z "$(git -C upstream status --porcelain)"

case "${DSH_ARM64_EXPERIMENT:-desktop}" in
  desktop)
    # 固定 run 52986810796 的实际成品，不能只信同一下载目录里的 SHA256SUMS。
    (
      cd "$archive"
      echo '32116fd88c33ff0f7c52621357d4df3a5afc8611932b7007219b1fe2e3326ca7  linux-arm64.tar.gz' | sha256sum -c -
      tar -xzf linux-arm64.tar.gz --keep-old-files linux-arm64/sharp-linux-arm64-0.35.5.node linux-arm64/libvips-cpp.so.8.18.7
    )
    ;;
  desktop-ollm) ;; # prepare-dsh.ts 直接获取已锁定的 npm 包。
  *) echo "未知桌面实验：$DSH_ARM64_EXPERIMENT" >&2; exit 2 ;;
esac

./scripts/apply-patches.sh
git -C upstream apply --reverse "$PWD"/patches/0017-*.patch
git -C upstream apply --reverse "$PWD"/patches/0009-*.patch
# 0018、0019 在 main-startup.spec.ts 的导入区插入了新行，0008 需要缩短匹配上下文。
git -C upstream apply --reverse -C2 "$PWD"/patches/0008-*.patch
git -C upstream apply --reverse "$PWD"/patches/0004-*.patch
# 恢复上游使用 app.asar 的 dsh 启动器，保留 0020 的 Linux 命令管理。
git -C upstream apply --reverse --include=apps/desktop/scripts/prepare-cli.ts "$PWD"/patches/0020-*.patch
git -C upstream apply "$PWD/scripts/ci/desktop-arm64.patch"
git -C upstream diff --exit-code HEAD -- apps/desktop-host/src/{index,cli}.ts \
  apps/desktop/src/{node-environment,host-process}.ts apps/desktop/scripts/{prepare-cli.ts,node-bin/node,smoke-*.ts}
