#!/usr/bin/env bash
# 验证矩阵。逐项检查，失败不中断，最后汇总。
#
#   ./scripts/verify.sh             验证未打包目录和已存在的当前版本安装包
#   ./scripts/verify.sh --dir       只验证未打包目录，忽略安装包
#   ./scripts/verify.sh --all       要求当版 AppImage / deb / rpm 各一件（CI）
#   ./scripts/verify.sh --runtime   额外跑活体矩阵：真的拉起未打包目录，用 DevTools
#                                   协议读渲染文档，结束时自动收掉
#
# 活体部分需要显示器，且刻意只碰临时 DSH_HOME；同时断言真实的 ~/.dsh 未被触碰。
# 每项检查为什么这么判，都写在它自己的注释里。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM="$ROOT/upstream"
# shellcheck source=scripts/common.sh
source "$ROOT/scripts/common.sh" || exit 1
dsh_isolate_home || exit 1

# 目标架构跟本机走：x64 与 arm64 的产物目录、未打包目录名、ELF 机器类型都不同。
ARCH="$(dsh_linux_arch)" || exit 1
TARGET="linux-$ARCH"
case "$ARCH" in
  x64)   UNPACKED_NAME=linux-unpacked;       EXPECTED_ELF='X86-64' ;;
  arm64) UNPACKED_NAME=linux-arm64-unpacked; EXPECTED_ELF='AArch64' ;;
esac

MODE=auto
RUNTIME=0
for arg in "$@"; do
  case "$arg" in
    --runtime) RUNTIME=1 ;;
    --dir|--all)
      [[ "$MODE" == auto ]] || { echo "只能指定一种产物验证模式" >&2; exit 2; }
      MODE="${arg#--}" ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done

pass=0; fail=0; skipped=0
ok()   { echo "  [PASS] $1"; pass=$((pass+1)); }
bad()  { echo "  [FAIL] $1"; fail=$((fail+1)); }
skip() { echo "  [SKIP] $1"; skipped=$((skipped+1)); }
# 断言一个字符串包含另一段文本；$3 是给人看的说明。
has()  { if [[ "$1" == *"$2"* ]]; then ok "$3"; else bad "$3（期望包含：$2）"; fi; }

# 会话总线上已注册的 StatusNotifierItem，每行一个 "<bus>/<path>"。
#
# 条目名有两种形态，都得认：Electron ≤41 与 44.1.0 之后注册的是自己的总线名
# （`:1.666/StatusNotifierItem` 或 `org.freedesktop.StatusNotifierItem-<pid>-1/StatusNotifierItem`），
# 而 44.0.0 那种「服务名拼对象路径」的注册会被宿主静默丢弃，不会出现在这里。
tray_items() {
  dbus-send --session --print-reply --dest=org.kde.StatusNotifierWatcher /StatusNotifierWatcher \
    org.freedesktop.DBus.Properties.Get string:org.kde.StatusNotifierWatcher \
    string:RegisteredStatusNotifierItems 2>/dev/null | grep -o 'string "[^"]*"' | cut -d'"' -f2
}

# shellcheck source=scripts/verify-package.sh
source "$ROOT/scripts/verify-package.sh" || exit 1
# shellcheck source=scripts/verify-desktop.sh
source "$ROOT/scripts/verify-desktop.sh" || exit 1

# unsigned 构建的输出目录（见 electron-builder-config.mjs 的 directories.output）
OUT="$UPSTREAM/apps/desktop/.desktop-build/targets/$TARGET/unsigned-artifacts"
UNPACKED="$OUT/$UNPACKED_NAME"
APP="$UNPACKED/deepseek-harness"
PRIMARY_NODE="$UNPACKED/resources/runtime/primary-runtime/dependencies/node/bin/node"
CLI="$UNPACKED/resources/runtime/cli/bin/dsh"

# 系统 Node 负责 ELF、图标和 UI 探测。ASAR 内的代码交给随包 Electron。
NODE="$(command -v node || true)"

# 本次活体运行里 Web Host 实际监听的 127.0.0.1 端口（没有则返回非零）。
#
# 上游 0.2.1-alpha.1 起，桌面端默认端口从固定 19387 改成系统分配（apps/desktop-host 传
# `--port 0`，为的是避让 Windows 的保留端口段），所以「起没起来」不能再按固定端口判断 ——
# 那样只会等到超时。首选读应用自己打出来的那行 URL（`dsh web: http://127.0.0.1:<port>/?token=…`，
# rc.2 与 0.2.1 的日志里都是这个格式，它出现就意味着 Host 已经在监听）。
#
# 读不到才退回查询本次 Electron Host 的监听表。
# 退回时必须排掉 Electron 自己的监听 —— 它把 CDP 套接字的 fd 继承给了 Host 子进程，于是那个端口在
# `ss` 里同时挂在 Electron 主进程与 Host 两个 pid 上（实测 Electron 的 9223 就是这样），
# 只按「Host 的 pid 在监听」去找会把它误认成 Web Host，端口就报错了。还要排掉并发实例：回退
# 认到的进程必须是本次 Electron 的后代（见 is_app_descendant）。
desktop_host_port() {
  local p addr port
  if [[ -n "${LIVE:-}" && -f "$LIVE/app.log" ]]; then
    port="$(sed -n 's|.*dsh web: http://127\.0\.0\.1:\([0-9][0-9]*\).*|\1|p' "$LIVE/app.log" | head -1)"
    [[ -n "$port" ]] && { printf '%s' "$port"; return 0; }
  fi
  p="$(desktop_host_pid)" || return 1
  while read -r addr; do
    port="${addr##*:}"
    if [[ -n "${APP_PID:-}" ]] && ss -ltnpH 2>/dev/null | grep -E "127\.0\.0\.1:${port}[^0-9].*pid=$APP_PID," >/dev/null; then
      continue
    fi
    printf '%s' "$port"; return 0
  done < <(ss -ltnpH 2>/dev/null | grep -F "pid=$p," | awk '$4 ~ /^127\.0\.0\.1:/ {print $4}')
  return 1
}

# 当前基线的版本：PKGBUILD 的 _tag 去掉 "dsh-v" 前缀（dsh-v0.2.1-alpha.2 → 0.2.1-alpha.2）。产物文件名、
# 打包后的 package.json 用的都是这个版本。
#
# 为什么需要它：只跑了 build.sh --dir 时，$OUT 里还留着上一版基线的 AppImage/deb/rpm，原先的静态
# 检查对它们照样 PASS——验的其实是旧产物（2026-09-29 实测踩到：0.2.0-rc.1 的验证里有三条 PASS 是
# 9 月 26 日那份 0.1.7-rc.2 的包）。旧版本一律 skip 而不是 bad，因为 --dir 之后本来就没有新的
# AppImage/deb/rpm，那是正常状态，只有「拿旧产物当通过」才是缺陷。
EXPECTED_VERSION="$(bash -c 'source "$1" >/dev/null 2>&1; printf %s "${_tag:-}"' _ "$ROOT/PKGBUILD" | sed 's/^dsh-v//')"
if [[ -z "$EXPECTED_VERSION" ]]; then
  echo "错误：从 $ROOT/PKGBUILD 读不到 _tag，无法判断产物版本" >&2
  exit 1
fi

# 补丁 → 由哪一层覆盖。新增补丁必须在这里登记，否则本脚本直接 FAIL。
#   verify  = 本脚本的断言覆盖（静态或活体）
#   tests   = 上游桌面单测（S5 跑，不在本脚本里）
#   matrix  = 三发行版 VM 矩阵（本脚本不跑）
#   pending = 已知欠账，尚未补断言（SKIP，不拦 CI）
declare -A PATCH_COVERAGE=(
  [0001]=verify [0002]=verify [0003]=verify [0004]=verify [0005]=verify
  [0006]=verify [0007]=tests
  [0011]=verify [0012]=verify [0013]=verify [0016]=verify
  [0018]=matrix [0019]=matrix [0020]=verify
)

echo "== 0. 补丁覆盖登记（防过期）=="
while IFS= read -r patchfile; do
  id="$(basename "$patchfile" | cut -c1-4)"
  case "${PATCH_COVERAGE[$id]:-}" in
    verify|tests|matrix) ;;
    pending)  skip "补丁 $id 尚未有断言（登记为 pending，补上后改成 verify）" ;;
    *)        bad  "补丁 $id 没有覆盖登记：verify.sh 可能过期（补断言或改 PATCH_COVERAGE）" ;;
  esac
done < <(find "$ROOT/patches" -maxdepth 1 -name '[0-9][0-9][0-9][0-9]-*.patch' | sort)
# 反向：登记了但补丁已不存在（退役或改名后忘了删）。
for id in "${!PATCH_COVERAGE[@]}"; do
  compgen -G "$ROOT/patches/$id-*.patch" >/dev/null || skip "覆盖表里的 $id 已没有对应补丁（退役？）"
done

echo "== 1. 产物存在 =="
fresh_artifacts=()
if [[ "$MODE" != dir ]]; then
  shopt -s nullglob
  artifacts=("$OUT"/*.AppImage "$OUT"/*.deb "$OUT"/*.rpm)
  declare -A seen=()
  for a in "${artifacts[@]}"; do
    name="${a##*/}"
    version="$(artifact_version "$a")"
    if [[ -z "$version" ]]; then
      bad "$name 的文件名里读不出版本"
      continue
    elif [[ "$version" != "$EXPECTED_VERSION" ]]; then
      skip "$name 属于其他版本（当前基线 $EXPECTED_VERSION）"
      continue
    fi
    format="${name##*.}"
    case "$ARCH/$format" in
      x64/deb)   suffix=amd64 ;;
      x64/*)     suffix=x86_64 ;;
      arm64/rpm) suffix=aarch64 ;;
      arm64/*)   suffix=arm64 ;;
    esac
    if [[ "$name" != "deepseek-harness-$EXPECTED_VERSION-linux-$suffix-unsigned.$format" ]]; then
      bad "$name 的架构标记与 $TARGET 的 $format 不一致"
    elif [[ ! -f "$a" || ! -s "$a" ]]; then
      bad "$name 不是非空的安装包文件"
    else
      ok "$name ($(du -h "$a" | cut -f1))"
      fresh_artifacts+=("$a")
      seen[$format]=1
    fi
  done
  if [[ "$MODE" == all ]]; then
    for format in AppImage deb rpm; do
      [[ -n "${seen[$format]:-}" ]] || bad "缺少 $EXPECTED_VERSION 的 $format"
    done
  fi
fi

echo "== 2. 未打包目录 =="
if [[ -f "$APP" && -x "$APP" ]]; then
  ok "$UNPACKED_NAME/deepseek-harness"
  if command -v readelf >/dev/null 2>&1; then
    if LC_ALL=C readelf -h "$UNPACKED/deepseek-harness" | grep -E "Machine:.*$EXPECTED_ELF" >/dev/null \
      && "$NODE" "$ROOT/scripts/verify-elf.mjs" "$UNPACKED" "$ARCH"; then
      ok "未打包目录的 ELF 架构和 GLIBC 上限符合要求"
    else
      bad "未打包目录的 ELF 校验失败（目标 $TARGET）"
    fi
  else
    bad "没有 readelf，无法检查 ELF 架构与 GLIBC 上限"
  fi
  verify_layout
  # 上游 node 入口应拒绝缺少可执行路径的调用，传入应用路径时使用 Electron 的 Node 模式。
  shim="$UNPACKED/resources/runtime/bin/node"
  if [[ ! -x "$shim" ]]; then
    bad "runtime/bin/node 缺失或不可执行"
  else
    if env -u DSH_DESKTOP_NODE_EXECUTABLE "$shim" -e 1 >/dev/null 2>&1; then
      bad "没有 DSH_DESKTOP_NODE_EXECUTABLE 时 node 入口仍返回成功"
    else
      ok "缺少 DSH_DESKTOP_NODE_EXECUTABLE 时 node 入口拒绝启动"
    fi
    if env -u ELECTRON_RUN_AS_NODE -u NODE_OPTIONS -u NODE_PATH DSH_DESKTOP_NODE_EXECUTABLE="$APP" \
        timeout -k 2s 15s "$shim" -e 'process.exit(process.versions.electron ? 0 : 1)'; then
      ok "runtime/bin/node 使用随包 Electron 的 Node 模式"
    else
      bad "runtime/bin/node 未能通过随包 Electron 执行脚本"
    fi
  fi
  verify_tray_icon
  # 0020：内置 dsh 启动脚本与命令管理 worker（不附带 Windows PowerShell 脚本），以及经多层带空格软链直呼。
  cli_mgr="$UNPACKED/resources/runtime/cli/command-manager.js"
  if [[ -x "$CLI" ]]; then
    ok "resources/runtime/cli/bin/dsh 存在且可执行"
    cli_probe="$(mktemp -d '/tmp/dsh cli probe XXXXXX')" || exit 1
    ln -s "$CLI" "$cli_probe/link-1"
    ln -s "$cli_probe/link-1" "$cli_probe/dsh"
    cli_ver="$(env -u ELECTRON_RUN_AS_NODE DSH_HOME="$cli_probe/home" "$cli_probe/dsh" --version 2>/dev/null || true)"
    rm -rf "$cli_probe"
    if [[ "$cli_ver" == "$EXPECTED_VERSION" ]]; then
      ok "多层软链调用 runtime/cli/bin/dsh --version 返回 $cli_ver"
    else
      bad "多层软链调用 runtime/cli/bin/dsh --version 失败（期望：$EXPECTED_VERSION，实际：${cli_ver:-空}）"
    fi
  else
    bad "resources/runtime/cli/bin/dsh 缺失或不可执行（0020）"
  fi
  if [[ -f "$cli_mgr" ]]; then
    ok "resources/runtime/cli/command-manager.js 存在"
    if [[ -x "$PRIMARY_NODE" ]]; then
      mgr_out="$("$PRIMARY_NODE" "$cli_mgr" inspect 2>/dev/null || true)"
      if [[ -n "$NODE" ]] && "$NODE" -e '
        const data = JSON.parse(process.argv[1])
        process.exit(data.ok === true && data.state?.destination === "/usr/local/bin/dsh" ? 0 : 1)
      ' "$mgr_out" 2>/dev/null; then
        ok "command-manager.js inspect 返回合法 JSON 且目标为 /usr/local/bin/dsh"
      else
        bad "command-manager.js inspect 输出异常：${mgr_out:-空}"
      fi
    else
      skip "没有 $PRIMARY_NODE，跳过 command-manager.js inspect 断言"
    fi
  else
    bad "resources/runtime/cli/command-manager.js 缺失（0020）"
  fi
  if [[ ! -e "$UNPACKED/resources/runtime/cli/command-path.ps1" ]]; then
    ok "Linux 产物不包含 Windows 的 command-path.ps1"
  else
    bad "Linux 产物意外带入了 command-path.ps1"
  fi
else
  bad "$UNPACKED_NAME/deepseek-harness 缺失或不可执行"
fi

echo "== 3. ASAR 与原生模块 =="
if env -u NODE_OPTIONS -u NODE_PATH -u ELECTRON_NO_ASAR ELECTRON_RUN_AS_NODE=1 \
    timeout -k 3s 45s "$APP" "$ROOT/scripts/verify-asar.mjs" "$ARCH" "$EXPECTED_VERSION"; then
  ok "ASAR 元数据、node-pty、PNG 解码、SVG 渲染和原生库路径"
else
  bad "随包 Electron 验证 ASAR 或原生模块失败"
fi

echo "== 4. 打包元数据 =="
# .desktop 决定三件事：菜单项、窗口与任务的关联（StartupWMClass）、以及 dsh:// 的处理者（MimeType）。
# AppImage 的那份在 squashfs 里，用运行时自带的解包开关取，不需要 FUSE。
appimage=""
if (( ${#fresh_artifacts[@]} > 0 )); then
  for a in "${fresh_artifacts[@]}"; do [[ "$a" == *.AppImage ]] && { appimage="$a"; break; }; done
fi
if [[ -n "$appimage" ]]; then
  extract="$(mktemp -d)" || exit 1
  if ( cd "$extract" && "$appimage" --appimage-extract '*.desktop' >/dev/null 2>&1 ) \
    && desktop="$(find "$extract" -type f -name '*.desktop' -print -quit)" && [[ -n "$desktop" ]]; then
    body="$(cat "$desktop")"
    has "$body" 'MimeType=x-scheme-handler/dsh;' 'AppImage 的 .desktop 注册了 dsh:// 处理者'
    has "$body" 'StartupWMClass=deepseek-harness' 'AppImage 的 .desktop 声明了 StartupWMClass'
    # AppRun 自己会探测 user namespace；写死 --no-sandbox 会让菜单启动的每一次都没有沙箱。
    exec_line="$(grep -m1 '^Exec=' "$desktop" || true)"
    if [[ -z "${exec_line#Exec=}" ]]; then
      bad "AppImage 的 .desktop 缺少启动命令"
    elif [[ "$exec_line" == *'--no-sandbox'* ]]; then
      bad "AppImage 的 Exec 写死了 --no-sandbox：$exec_line"
    else
      ok "AppImage 的 Exec 没有写死 --no-sandbox（$exec_line）"
    fi
  else
    bad "没能从 AppImage 里取出 .desktop"
  fi
  rm -rf "$extract"
elif [[ "$MODE" != dir ]]; then
  skip "没有当前基线（$EXPECTED_VERSION）的 AppImage，跳过 .desktop 检查"
fi

verify_dependencies "${fresh_artifacts[@]}"
verify_package_arches "${fresh_artifacts[@]}"
verify_manifests

echo "== 5. 共享根与 profile 独占（不需要 GUI）=="
verify_profiles

if (( RUNTIME )); then
  echo "== 6. 活体矩阵（--runtime）=="
  if [[ -z "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]]; then
    skip "没有显示器（WAYLAND_DISPLAY 与 DISPLAY 都为空）"
  else
    LIVE="$(mktemp -d /tmp/dsh-verify-live-XXXXXX)" || exit 1
    CDP_PORT=9223

    # 已经有别的桌面端在跑不再是障碍。Electron 的单实例锁（apps/desktop/src/single-instance.ts）
    # 按 userData 目录判定，而 Linux 上 userData = $XDG_CONFIG_HOME/<app.name>，所以这次活体运行
    # 带一个隔离的 XDG_CONFIG_HOME 就能与用户正在用的那份并存，也顺手不会碰对方真实的 userData。
    # 代价在托盘断言：宿主里可能同时挂着「别人那项」，只按产品名去认会认错人 —— 所以启动前先给
    # 已注册的项拍个快照，下面只认本次新增的。
    if pgrep -f '[d]eepseek-harness$' >/dev/null 2>&1; then
      echo "  [注意] 已有桌面端在跑；本次活体运行使用隔离的 userData（$LIVE/config）"
    fi
    tray_items_before=""
    if command -v dbus-send >/dev/null 2>&1; then
      tray_items_before="$(tray_items)"
    fi
    APP_PID=""
    cleanup() {
      [[ -n "$APP_PID" ]] && kill "$APP_PID" 2>/dev/null
      rm -rf "$LIVE"
    }
    trap cleanup EXIT

    real_desktop_before="$(real_desktop_fingerprint)"

    # 哨兵：桌面端只许动 profiles/desktop 与共享根，不许碰别的 profile。
    mkdir -p "$LIVE/profiles/web"
    echo "sentinel" >"$LIVE/profiles/web/SENTINEL"
    sentinel_before="$(sha256sum "$LIVE/profiles/web/SENTINEL" | cut -d' ' -f1)"

    DSH_HOME="$LIVE" XDG_CONFIG_HOME="$LIVE/config" "$APP" --remote-debugging-port="$CDP_PORT" >"$LIVE/app.log" 2>&1 &
    APP_PID=$!
    app_port=""
    for _ in $(seq 1 60); do
      app_port="$(desktop_host_port)" && break
      kill -0 "$APP_PID" 2>/dev/null || break
      sleep 1
    done

    if [[ -n "$app_port" ]]; then
      ok "应用起来了，Web Host 在 127.0.0.1:$app_port 监听（--port 0，端口由系统分配）"

      verify_ui "$CDP_PORT" "$LIVE/ui.err"

      if host_pid="$(desktop_host_pid)"; then
        ok "Host 由本次 Electron 从 app.asar 启动（pid $host_pid）"
        if grep -zFxq 'ELECTRON_RUN_AS_NODE=1' "/proc/$host_pid/environ"; then
          ok "Host 使用 Electron 的 Node 模式"
        else
          bad "Host 缺少 ELECTRON_RUN_AS_NODE=1"
        fi
      else
        bad "没有找到本次启动的 Electron Host"
      fi

      verify_renderers

      # 托盘：Linux 上它由 Electron 进程内的 StatusNotifierItem 提供。两条判据 —— 宿主真的注册了
      # 我们的项，且该项的菜单里读得到带产品名的条目（打开 + 退出）。第二条才是关键：菜单要的
      # libdbusmenu-glib 是 dlopen 的，缺了它图标照样出现、菜单却是空的，等于没有退出入口，
      # 而 ldd 和 namcap 都看不见这件事。
      # 产品名在两种界面语言里都是 "DeepSeek Harness"，所以断言与语言无关；「必须是本次启动新增的
      # 那一项」这条见启动前的快照。
      # 注册是异步的（实测要几秒，取决于面板何时来取），所以这里轮询而不是只看一眼。
      if command -v dbus-send >/dev/null 2>&1 \
        && dbus-send --session --print-reply --dest=org.kde.StatusNotifierWatcher /StatusNotifierWatcher \
             org.freedesktop.DBus.Properties.Get string:org.kde.StatusNotifierWatcher \
             string:RegisteredStatusNotifierItems >/dev/null 2>&1; then
        tray_item=""; tray_labels=0
        for _ in $(seq 1 30); do
          for item in $(tray_items); do
            # 只认本次启动新增的项：已有桌面端在跑时，宿主里那份属于别人。
            grep -qxF "$item" <<<"$tray_items_before" && continue
            bus="${item%%/*}"; item_path="/${item#*/}"
            dbus-send --session --print-reply --dest="$bus" "$item_path" \
              org.freedesktop.DBus.Properties.Get string:org.kde.StatusNotifierItem string:ToolTip 2>/dev/null \
              | grep -F 'DeepSeek Harness' >/dev/null || continue
            # 回复里印的是 `variant object path "/com/canonical/dbusmenu"`，不是调用时那种 objectpath。
            menu_path="$(dbus-send --session --print-reply --dest="$bus" "$item_path" \
              org.freedesktop.DBus.Properties.Get string:org.kde.StatusNotifierItem string:Menu 2>/dev/null \
              | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -1)"
            [[ -n "$menu_path" ]] || continue
            labels="$(dbus-send --session --print-reply --dest="$bus" "$menu_path" \
              com.canonical.dbusmenu.GetLayout int32:0 int32:-1 array:string: 2>/dev/null \
              | grep -o 'string "[^"]*"' | grep -c 'DeepSeek Harness')"
            if (( labels >= 2 )); then
              tray_item="$item"; tray_labels="$labels"; break 2
            fi
          done
          sleep 1
        done
        if [[ -n "$tray_item" ]]; then
          ok "托盘已注册（$tray_item），菜单里读到 $tray_labels 个带产品名的条目（打开 + 退出）"
        else
          bad "没找到本次启动新增的、菜单可读的托盘项——缺 libdbusmenu-glib 时就是这个症状"
        fi
      else
        skip "没有 StatusNotifierWatcher（非 KDE，或没有会话总线），跳过托盘检查"
      fi

      verify_workspace "$LIVE" "$sentinel_before"

      # 交叉验证：CLI 在同一个根上跑，profiles/desktop 必须逐字节不变。
      if [[ -x "$CLI" ]]; then
        desktop_before="$(find "$LIVE/profiles/desktop" -type f -exec sha256sum {} \; 2>/dev/null | sort)"
        DSH_HOME="$LIVE" timeout -k 2s 30s "$CLI" --profile web --dump-config >/dev/null 2>&1
        cli_rc=$?
        desktop_after="$(find "$LIVE/profiles/desktop" -type f -exec sha256sum {} \; 2>/dev/null | sort)"
        if (( cli_rc != 0 )); then
          bad "CLI --profile web --dump-config 失败（exit $cli_rc）"
        elif [[ -n "$desktop_before" && "$desktop_before" == "$desktop_after" ]]; then
          ok 'CLI 在同一根上跑完，profiles/desktop 逐字节未变'
        else
          bad 'CLI 动了 profiles/desktop'
        fi
      fi
    else
      bad "应用没能在 60 秒内起来（Host 没有监听端口，日志见下）"
      sed 's/^/         /' "$LIVE/app.log" | tail -10
    fi

    verify_real_profile "$real_desktop_before"

    kill "$APP_PID" 2>/dev/null
    wait "$APP_PID" 2>/dev/null
    APP_PID=""
  fi
else
  echo "== 6. 活体矩阵（--runtime）=="
  skip "没给 --runtime"
fi

echo "== 7. 端口不冲突 =="
if ss -ltnp 2>/dev/null | grep -E ':3080[[:space:]]' >/dev/null; then
  ok "3080 上的 web GUI 未受影响"
else
  skip "3080 没在监听"
fi

echo
echo "== 汇总：$pass 通过 / $fail 失败 / $skipped 跳过 =="
(( fail == 0 ))
