# shellcheck shell=bash
# 由 build.sh 和 dev-desktop.sh source。只在子 shell 读取 PKGBUILD，
# 避免将 makepkg 的变量和函数带进调用方。
PNPM="$(
  # shellcheck source=PKGBUILD
  source "$(dirname "${BASH_SOURCE[0]}")/../PKGBUILD" || exit 1
  _dsh_select_pnpm
)" || exit 1
