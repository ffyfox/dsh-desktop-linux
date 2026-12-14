# shellcheck shell=bash
# 供本机构建、开发与验证脚本 source。不要继承会话中指向真实数据的 DSH_HOME。
dsh_isolate_home() {
  local requested="${DSH_DESKTOP_LINUX_HOME-/tmp/dsh-desktop-test}" resolved real_home
  # 与上游 resolveDshHome 对齐：空白会回落到真实根，~ 前缀会展开。
  # 先固定绝对路径，避免随后切换工作目录时相对路径指向另一处。
  if [[ -z "${HOME:-}" || -z "${HOME//[[:space:]]/}" ]]; then
    echo "错误：HOME 为空，无法确认真实数据目录" >&2
    return 1
  fi
  if ! resolved="$(env -u NODE_OPTIONS node -e '
    const path = require("node:path")
    const value = process.argv[1]
    if (!value.trim() || /[\r\n]/.test(value)) process.exit(1)
    const home = process.env.HOME
    const expanded = value === "~" ? home :
      /^~[\\/]/.test(value) ? path.join(home, value.slice(2)) : value
    process.stdout.write(path.resolve(expanded))
  ' -- "$requested")" || [[ -z "$resolved" ]]; then
    echo "错误：无法解析 DSH_DESKTOP_LINUX_HOME，请指定非空目录并确认已安装 Node" >&2
    return 1
  fi
  resolved="$(realpath -m -- "$resolved")" || return 1
  real_home="$(realpath -m -- "$HOME/.dsh")" || return 1
  if [[ "$resolved" == "$real_home" || "$resolved" == "$real_home/"* ]]; then
    echo "错误：隔离目录不能位于 $HOME/.dsh 内" >&2
    return 1
  fi
  export DSH_HOME="$resolved"
}

dsh_linux_arch() {
  case "$(uname -m)" in
    x86_64)        printf 'x64' ;;
    aarch64|arm64) printf 'arm64' ;;
    *) echo "不支持的架构：$(uname -m)" >&2; return 1 ;;
  esac
}
