#!/usr/bin/env bash
# 在 ./upstream 里构建 Linux 桌面端。
#
#   ./scripts/build.sh --dir        # 只出未打包目录（快，先验证能不能起来）
#   ./scripts/build.sh              # 默认 AppImage
#   ./scripts/build.sh --deb        # 只出 .deb
#   ./scripts/build.sh --rpm        # 只出 .rpm（需要系统装 rpmbuild，Arch 上是 rpm-tools）
#   ./scripts/build.sh --all        # AppImage + deb + rpm
#
# 每次只出被点名的格式：整条流水线（build:official / release:pack / prepare:*）才是耗时大头，
# 多打一种格式只多一次 fpm/AppImage 打包，所以分开跑更快，也更容易定位失败。
#
# 环境变量：
#   DSH_DESKTOP_LINUX_HOME  隔离的 dsh 数据目录，默认 /tmp/dsh-desktop-test
#                           （刻意不读 DSH_HOME，见下方注释）
#
# 产物落在 .desktop-build/targets/<linux-x64|linux-arm64>/unsigned-artifacts/（unsigned 构建）。
# 构建目标由本机架构决定：arm64 必须原生构建，构建期会真的执行目标 Electron/Node/Python。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM="$ROOT/upstream"

# 目标架构跟本机走：交叉构建在 prepare 阶段就会失败（要执行目标平台的运行时）。
case "$(uname -m)" in
  x86_64)        ARCH=x64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "错误：不支持的构建机架构 $(uname -m)（只做 x86_64 与 aarch64）" >&2; exit 1 ;;
esac
TARGET="linux-$ARCH"
# 刻意不继承环境里的 DSH_HOME：DSH 会话自身把 DSH_HOME 指向用户真实的 ~/.dsh，直接继承会让
# 构建往正在使用的数据目录里写东西。要换路径请用 DSH_DESKTOP_LINUX_HOME。
export DSH_HOME="${DSH_DESKTOP_LINUX_HOME:-/tmp/dsh-desktop-test}"
if [[ "$DSH_HOME" == "$HOME/.dsh" ]]; then
  echo "错误：DSH_HOME 不能指向 $HOME/.dsh（正在使用的 dsh 数据目录）" >&2
  exit 1
fi

[[ -d "$UPSTREAM/apps/desktop" ]] || { echo "找不到 $UPSTREAM/apps/desktop，先跑 fetch-upstream.sh" >&2; exit 1; }

# --- pnpm 11（仓库要求 packageManager: pnpm@11.28.5）---
# 除了版本，还要求「它交给脚本的入口能被 node 执行」——理由与探法见 scripts/select-pnpm.sh。
# shellcheck source=scripts/select-pnpm.sh
source "$ROOT/scripts/select-pnpm.sh"

# DSH_DESKTOP_TARGET_FORMATS 是一次构建的选择器（和 DSH_DESKTOP_TARGET_PLATFORM/ARCH 同类），
# 不是发布设置，所以它只能从环境传。
MODE="${1:---appimage}"
case "$MODE" in
  --dir)      SCRIPT="package:linux:$ARCH:unsigned:dir"; FORMATS="" ;;
  --appimage) SCRIPT="package:linux:$ARCH:unsigned";     FORMATS="AppImage" ;;
  --deb)      SCRIPT="package:linux:$ARCH:unsigned";     FORMATS="deb" ;;
  --rpm)      SCRIPT="package:linux:$ARCH:unsigned";     FORMATS="rpm" ;;
  --all)      SCRIPT="package:linux:$ARCH:unsigned";     FORMATS="AppImage,deb,rpm" ;;
  *) echo "未知参数：$MODE" >&2; exit 2 ;;
esac

# --- Linux 包元数据（只有 deb/rpm 的 control 文件需要）---
# 上游 0.3.0 的 --unsigned 路径不读 .env.linux（localUnsignedPackageEnvironment 直接给出
# APP_ID=com.deepseek.harness），所以 MAINTAINER/HOMEPAGE 只能从环境传。默认值是本项目的
# 打包者；需要时用同名环境变量覆盖。
export DSH_DESKTOP_LINUX_MAINTAINER="${DSH_DESKTOP_LINUX_MAINTAINER:-ffyfox <299493445+ffyfox@users.noreply.github.com>}"
export DSH_DESKTOP_LINUX_HOMEPAGE="${DSH_DESKTOP_LINUX_HOMEPAGE:-https://github.com/deepseek-ai/deepseek-harness}"

echo "==> DSH_HOME=$DSH_HOME"
echo "==> 构建目标：$TARGET（$(uname -m)）"
echo "==> apps/desktop script: $SCRIPT${FORMATS:+ (formats: $FORMATS)}"
mkdir -p "$DSH_HOME"

# 原生模块现状（实测）：node-pty 与 sharp 的 linux-x64 / linux-arm64 二进制都随 pnpm install
# 就位，不需要额外编译。
if ! find "$UPSTREAM/node_modules" -name 'pty.node' -print -quit 2>/dev/null | grep -q .; then
  echo "==> 警告：没找到 pty.node" >&2
fi

if [[ -n "$FORMATS" ]]; then
  export DSH_DESKTOP_TARGET_FORMATS="$FORMATS"
fi
"$PNPM" --dir "$UPSTREAM/apps/desktop" run "$SCRIPT"
echo "==> 完成，产物见 $UPSTREAM/apps/desktop/.desktop-build/targets/$TARGET/unsigned-artifacts"
