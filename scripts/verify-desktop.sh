# shellcheck shell=bash
# 由 verify.sh source。本次实例的路径、PID 和运行前快照由入口设置。

# 同一份产物可能同时运行多次。只认本次启动的 Electron 及其后代。
is_app_descendant() {
  local p="${1:-}" hops=0
  [[ -n "${APP_PID:-}" && -n "$p" ]] || return 1
  while [[ -n "$p" && "$p" != "0" && "$p" != "1" && $hops -lt 32 ]]; do
    [[ "$p" == "$APP_PID" ]] && return 0
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]')"
    hops=$((hops + 1))
  done
  return 1
}

# 主进程、渲染进程和 Host 使用同一个可执行文件。通过完整入口参数区分角色。
desktop_host_pid() {
  local pid app entry
  app="$(readlink -f "$APP")" || return 1
  entry="${app%/*}/resources/app.asar/dsh/node_modules/@deepseek-ai/dsh-desktop-host/lib/index.js"
  for pid in $(pgrep -f 'dsh-desktop-host/lib/index\.js' 2>/dev/null); do
    [[ "$(readlink -f "/proc/$pid/exe" 2>/dev/null)" == "$app" ]] || continue
    grep -zFxq -- "$entry" "/proc/$pid/cmdline" 2>/dev/null || continue
    is_app_descendant "$pid" || continue
    printf '%s' "$pid"
    return 0
  done
  return 1
}

# 纪律判据：整个活体过程不许改真实的 ~/.dsh。
# 比的是「跑前跑后是否一致」，不是「目录是否存在」—— 只要这台机器上装过并用过桌面端，
# ~/.dsh/profiles/desktop 就必然存在（已装版用的就是真实的 DSH_HOME），断言不存在的话
# 每次都会误报。指纹取文件名/类型/大小/mtime，改动或新增都会被看出来。
real_desktop_fingerprint() {
  local d="$HOME/.dsh/profiles/desktop"
  [[ -e "$d" ]] || { printf 'absent\n'; return 0; }
  find "$d" -mindepth 1 -printf '%P\t%y\t%s\t%T@\n' 2>/dev/null | sort
}

ui_metric() {
  env -u NODE_OPTIONS -u NODE_USE_ENV_PROXY -u http_proxy -u https_proxy \
    -u HTTP_PROXY -u HTTPS_PROXY "$NODE" "$ROOT/scripts/verify-ui.mjs" "$1" "$2"
}

verify_ui() {
  # 每次覆盖上一次诊断。成功时只解析 stdout，失败时丢弃可能不完整的值。
  local port="$1" err="$2" cur_nodes="" prev_nodes="" app_nodes="" has_titlebar has_menu
  # 主窗口加载完成后，连续两次采样的节点数应当稳定。
  for _ in $(seq 1 60); do
    cur_nodes="$(ui_metric "$port" nodes 2>"$err")" || cur_nodes=""
    if [[ "$cur_nodes" =~ ^[0-9]+$ ]] && (( cur_nodes > 100 )) && [[ "$cur_nodes" == "$prev_nodes" ]]; then
      app_nodes="$cur_nodes"
      break
    fi
    prev_nodes="$cur_nodes"
    sleep 1
  done
  if [[ -n "$app_nodes" ]]; then
    ok "dsh-app:// 加载出了 UI（$app_nodes 个 DOM 节点，已稳定）"
  else
    bad "dsh-app:// 没有渲染出 UI（最后一次探测：${cur_nodes:-$(<"$err")}）"
  fi
  has_titlebar="$(ui_metric "$port" titlebar 2>"$err")" || has_titlebar=""
  if [[ "$has_titlebar" == true ]]; then
    ok "0016：Linux 自绘标题栏标记在场（data-windows-titlebar）"
  else
    bad "0016：主窗口没有 data-windows-titlebar（拿到 ${has_titlebar:-$(<"$err")}）"
  fi
  has_menu="$(ui_metric "$port" menu 2>"$err")" || has_menu=""
  if [[ "$has_menu" == true ]]; then
    ok "0016：页内 caption 菜单宿主已挂载（[data-windows-menu]）"
  else
    bad "0016：页内 caption 菜单宿主缺失（拿到 ${has_menu:-$(<"$err")}）"
  fi
}

verify_renderers() {
  local main_ns sandboxed renderers p
  # 沙箱：渲染进程在独立 user namespace 里且 seccomp 生效，主进程不在。
  # 计数同样限定本次实例的后代，否则并发实例的渲染进程会把 $renderers 撑大，
  # 那几条断言看起来通过，实际分子分母都不是本次这份。
  main_ns="$(readlink "/proc/$APP_PID/ns/pid" 2>/dev/null)"
  sandboxed=0; renderers=0
  for p in $(pgrep -f -- '--type=renderer' 2>/dev/null); do
    [[ "$(readlink -f "/proc/$p/exe" 2>/dev/null)" == "$(readlink -f "$APP")" ]] || continue
    is_app_descendant "$p" || continue
    renderers=$((renderers+1))
    [[ "$(readlink "/proc/$p/ns/pid" 2>/dev/null)" != "$main_ns" ]] || continue
    grep -q '^Seccomp:\s*2' "/proc/$p/status" 2>/dev/null && sandboxed=$((sandboxed+1))
  done
  if (( renderers > 0 && sandboxed == renderers )); then
    ok "全部 $renderers 个渲染进程都在独立 user namespace 里且 seccomp 生效"
  else
    bad "渲染进程沙箱不完整（$sandboxed/$renderers）"
  fi
}

verify_workspace() {
  local live="$1" sentinel_before="$2" workspace_store
  # 共享根：工作区存储与凭据落在根上，而不是某个 profile 里。
  #
  # 这里原本断言 sessions/ 里出现 session.v*.jsonl（会话由 Host 在启动后异步建立）。那条的
  # 前提从上游 0.2.0 起就不成立了：全新根上的首启停在「Choose a workspace to start /
  # No sessions yet」，应用不再自动建会话 —— 2026-10-04 对照实测，0.2.1-alpha.1 与已安装的
  # 0.2.0rc2-1 在同一个隔离根上都不建，把用户真实 userData 拷进去也一样。改成断言应用确实把
  # 工作区存储写进了共享根：这是首启状态下「共享根活得起来」能拿到的最直接证据。要验会话本身，
  # 得先在 UI 里选一个工作区。
  [[ -d "$live/profiles/desktop" ]] && ok 'profiles/desktop 已建立' || bad 'profiles/desktop 没有建立'
  workspace_store=0
  for _ in $(seq 1 30); do
    if [[ -s "$live/storages/workspace.json" && -n "$NODE" ]] \
      && "$NODE" -e 'const j = require(process.argv[1]); process.exit(j?.unit?.name === "workspace" && j?.global?.initialized === true ? 0 : 1)' \
           "$live/storages/workspace.json" 2>/dev/null; then
      workspace_store=1; break
    fi
    sleep 1
  done
  (( workspace_store )) && ok '共享根里出现了已初始化的工作区存储（storages/workspace.json）' \
                        || bad '共享根里没有可用的工作区存储（storages/workspace.json）'
  [[ -f "$live/.credentials.yaml" ]] && ok '共享根里出现了凭据文件' || bad '共享根里没有凭据文件'
  if [[ "$(sha256sum "$live/profiles/web/SENTINEL" | cut -d' ' -f1)" == "$sentinel_before" ]]; then
    ok 'profiles/web 的哨兵未被触碰'
  else
    bad 'profiles/web 被改动了'
  fi
}

verify_real_profile() {
  local before="$1"
  # 纪律：整个活体过程不许碰真实的 ~/.dsh。
  if [[ "$(real_desktop_fingerprint)" == "$before" ]]; then
    if [[ "$before" == absent ]]; then
      ok '真实的 ~/.dsh 未被触碰（没有 profiles/desktop）'
    else
      ok '真实的 ~/.dsh/profiles/desktop 存在，但本次活体过程未改动它'
    fi
  else
    bad '真实的 ~/.dsh/profiles/desktop 被改动了——桌面端泄漏到了正在使用的数据目录'
  fi
}
