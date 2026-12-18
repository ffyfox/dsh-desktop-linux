# shellcheck shell=bash
# 由 verify.sh source。复用入口解析的产物路径和 ok / bad / skip 计数器。

# 从产物文件名里取版本：deepseek-harness-<版本>-linux-<arch>-unsigned.<格式>
artifact_version() {
  sed -n 's/^deepseek-harness-\(.*\)-linux-\(x86_64\|amd64\|arm64\|aarch64\)-unsigned\.\(AppImage\|deb\|rpm\)$/\1/p' <<<"$(basename "$1")"
}

verify_layout() {
  # 真 Node 读不了 asar，Linux 上 dsh 必须是一棵真目录树。
  if [[ -d "$APPDSH/node_modules" ]]; then
    ok "resources/app/dsh 是解包目录树（asar 已关闭）"
  else
    bad "resources/app/dsh 不是解包目录树——真 Node 读不了 asar"
  fi
  # 0017：Host 是独立 Node，没有 process.resourcesPath；壳把 resources 根经环境变量传下去。
  # 静态判据是两件事同时成立：runtime 在 resources/ 下（真运行时），resources/app/runtime 不在
  # （asar 关掉后 CLI 自己的推导会指向那里，0008/0017 修的就是这个）。
  if [[ -d "$UNPACKED/resources/runtime" && ! -e "$UNPACKED/resources/app/runtime" ]]; then
    ok "resources/runtime 在、resources/app/runtime 不在（0017 的落点正确）"
  else
    bad "resources 布局不符合 0017（resources/runtime=$( [[ -d "$UNPACKED/resources/runtime" ]] && echo 在 || echo 缺 )，resources/app/runtime=$( [[ -e "$UNPACKED/resources/app/runtime" ]] && echo 在 || echo 缺 )）"
  fi
}

verify_tray_icon() {
  local tray_png tray_dims
  # 托盘图：补丁 0013 让 Linux 的托盘指向 resources/tray-linux.png，由 electron-builder 的
  # Linux extraResources 带进来；它不在补丁里（二进制），所以最可能在这里漏掉。
  tray_png="$UNPACKED/resources/tray-linux.png"
  if [[ -f "$tray_png" ]]; then
    tray_dims="$("$NODE" -e '
      const b = require("node:fs").readFileSync(process.argv[1])
      const png = b.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))
      process.stdout.write(png ? `${b.readUInt32BE(16)}x${b.readUInt32BE(20)}` : "not-png")
    ' "$tray_png" 2>/dev/null)"
    if [[ "$tray_dims" == "64x64" ]]; then
      ok "resources/tray-linux.png 在场且是 64x64 PNG"
    else
      bad "resources/tray-linux.png 内容不符：$tray_dims"
    fi
  else
    bad "resources/tray-linux.png 缺失（Linux 托盘会拿到空图标）"
  fi
}

verify_dependencies() {
  local a deb_depends rpm_depends arch_depends
  # Electron 既不链接也不加载 XScreenSaver；fpm 的默认依赖表却仍会把它写进 control。
  # 显式 depends 会替换整个默认数组，所以这里同时由上游 spec 固定其余默认依赖，包级检查只盯移除项。
  for a in "$@"; do
    case "$a" in
      *.deb)
        if command -v dpkg-deb >/dev/null 2>&1; then
          if ! deb_depends="$(dpkg-deb -f "$a" Depends 2>/dev/null)"; then
            bad "无法读取 $(basename "$a") 的 Depends"
          elif [[ "$deb_depends" == *libxss1* ]]; then
            bad "$(basename "$a") 仍依赖 libxss1"
          else
            ok "$(basename "$a") 不依赖 libxss1"
          fi
        else
          skip "缺少 dpkg-deb，跳过 $(basename "$a") 的依赖检查"
        fi
        ;;
      *.rpm)
        if command -v rpm >/dev/null 2>&1; then
          if ! rpm_depends="$(rpm -qp --requires "$a" 2>/dev/null)"; then
            bad "无法读取 $(basename "$a") 的 Requires"
          elif [[ "$rpm_depends" == *libXScrnSaver* ]]; then
            bad "$(basename "$a") 仍依赖 libXScrnSaver"
          else
            ok "$(basename "$a") 不依赖 libXScrnSaver"
          fi
        else
          skip "缺少 rpm，跳过 $(basename "$a") 的依赖检查"
        fi
        ;;
    esac
  done
  arch_depends="$(bash -c 'source "$1" >/dev/null 2>&1; printf " %s " "${depends[@]}"' _ "$ROOT/PKGBUILD")"
  if [[ "$arch_depends" == *' libxss '* ]]; then
    bad "PKGBUILD 仍依赖 libxss"
  else
    ok "PKGBUILD 不依赖 libxss"
  fi
}

# 安装包里声明的架构，不能只看文件名：文件名是我们自己的 build.sh 起的，写错了它不会发现
# 「箱子里装的是另一种架构的零件」。deb 读 control 的 Architecture，rpm 读 RPM 头里的 ARCH。
# 目标架构跟本机走，与 verify.sh 入口对 ARCH 的判定保持一致。
verify_package_arches() {
  local a got expected_deb expected_rpm
  case "$ARCH" in
    x64)   expected_deb=amd64; expected_rpm=x86_64 ;;
    arm64) expected_deb=arm64; expected_rpm=aarch64 ;;
  esac
  for a in "$@"; do
    case "$a" in
      *.deb)
        if command -v dpkg-deb >/dev/null 2>&1; then
          if ! got="$(dpkg-deb -f "$a" Architecture 2>/dev/null)"; then
            bad "无法读取 $(basename "$a") 的 Architecture"
          elif [[ "$got" == "$expected_deb" ]]; then
            ok "$(basename "$a") 的 Architecture 是 $got"
          else
            bad "$(basename "$a") 的 Architecture 是 ${got:-空}（期望 $expected_deb）"
          fi
        else
          skip "缺少 dpkg-deb，跳过 $(basename "$a") 的 Architecture 检查"
        fi
        ;;
      *.rpm)
        if command -v rpm >/dev/null 2>&1; then
          if ! got="$(rpm -qp --qf '%{ARCH}' "$a" 2>/dev/null)"; then
            bad "无法读取 $(basename "$a") 的 ARCH"
          elif [[ "$got" == "$expected_rpm" ]]; then
            ok "$(basename "$a") 的 ARCH 是 $got"
          else
            bad "$(basename "$a") 的 ARCH 是 ${got:-空}（期望 $expected_rpm）"
          fi
        else
          skip "缺少 rpm，跳过 $(basename "$a") 的 ARCH 检查"
        fi
        ;;
    esac
  done
}

verify_manifests() {
  local pkg_desktop
  # PKGBUILD 手写一份 .desktop（Arch 包不走 fpm），内容取自上游 deb 里 electron-builder 生成的那份。
  pkg_desktop="$(awk '/applications\/deepseek-harness\.desktop/{f=1;next} f&&/^EOF$/{exit} f' "$ROOT/PKGBUILD" 2>/dev/null)"
  if [[ -n "$pkg_desktop" ]]; then
    has "$pkg_desktop" 'MimeType=x-scheme-handler/dsh;' 'PKGBUILD 的 .desktop 注册了 dsh:// 处理者'
    has "$pkg_desktop" 'StartupWMClass=deepseek-harness' 'PKGBUILD 的 .desktop 声明了 StartupWMClass'
    has "$pkg_desktop" 'Exec="/opt/deepseek-harness-desktop/deepseek-harness" %U' 'PKGBUILD 的 Exec 用了安装前缀'
  else
    skip "没能从 PKGBUILD 里取出 .desktop"
  fi

  # 策略通道是 Windows/macOS 专有的，Linux 产物里不该出现这个字段（上游 0.3.0 起
  # electron-builder 配置对非 Windows 的 unsigned 构建已直接跳过策略）。
  if [[ -f "$APPDSH/package.json" ]]; then
    if grep -q 'dshMandatoryUpdatePolicy' "$APPDSH/package.json"; then
      bad "Linux 产物的 manifest 里出现了 dshMandatoryUpdatePolicy"
    else
      ok "Linux 产物的 manifest 里没有策略字段"
    fi
  else
    skip "没有打包后的 manifest，跳过策略字段检查"
  fi
}

verify_profiles() {
  local home_precedence home_blank platform_header cli_rc cli_out
  if [[ -n "$NODE" && -f "$APPDSH/node_modules/@deepseek-ai/dsh-home-paths/lib/index.js" ]]; then
    read -r home_precedence home_blank <<<"$("$NODE" --input-type=module -e "
      const { resolveDshHome, defaultDshHome } = await import('$APPDSH/node_modules/@deepseek-ai/dsh-home-paths/lib/index.js')
      process.stdout.write([
        resolveDshHome(undefined, { DSH_HOME: '/tmp/x' }) === '/tmp/x',
        resolveDshHome(undefined, { DSH_HOME: '   ' }) === defaultDshHome(),
      ].join(' '))
    " 2>/dev/null)"
    [[ "$home_precedence" == true ]] && ok 'DSH_HOME 覆盖默认根' || bad 'DSH_HOME 没有覆盖默认根'
    [[ "$home_blank" == true ]] && ok '空白的 DSH_HOME 回落到 ~/.dsh' || bad '空白 DSH_HOME 的处理与预期不符'
  else
    skip "缺少 dsh-home-paths 的 built lib，跳过根解析检查"
  fi

  # 0.3.0 起 Linux 客户端把 x-client-platform 报成 desktop-linux（darwin → desktop-mac，
  # 无平台 → web）；此前 Linux 会误报成 desktop-mac。这里锁定上游当前的身份映射。
  # 0.2.2-rc.2 起这个函数只能从 ./client-metadata 子路径拿到（包根不再转出），而该子路径在产物里
  # 落在 lib/types/client-metadata.js —— tsdown 只把入口打成 lib/index.js。
  if [[ -n "$NODE" && -f "$APPDSH/node_modules/@deepseek-ai/dsh-deepseek-account/lib/types/client-metadata.js" ]]; then
    platform_header="$("$NODE" --input-type=module -e "
      const { platformClientHeaders } = await import('$APPDSH/node_modules/@deepseek-ai/dsh-deepseek-account/lib/types/client-metadata.js')
      const c = { version: '0', locale: 'en-US', timezoneOffsetSeconds: 0 }
      process.stdout.write(['linux', 'darwin', 'null'].map(p =>
        p === 'null' ? platformClientHeaders(null, c)['x-client-platform']
                     : platformClientHeaders(p, c)['x-client-platform']).join(' '))
    " 2>/dev/null)"
    if [[ "$platform_header" == 'desktop-linux desktop-mac web' ]]; then
      ok "客户端身份：linux→desktop-linux、darwin→desktop-mac、null→web"
    else
      bad "客户端身份与记录不符：$platform_header"
    fi
  else
    skip "缺少 deepseek-account 的 built lib，跳过客户端身份检查"
  fi

  # desktop profile 由 Electron 独占：CLI 连参数层面都拒绝它，所以两者不可能写同一个 profile。
  if [[ -x "$PRIMARY_NODE" && -f "$CLI" ]]; then
    cli_out="$("$PRIMARY_NODE" "$CLI" --profile desktop --dump-config 2>&1)"; cli_rc=$?
    if (( cli_rc != 0 )) && [[ "$cli_out" == *'managed exclusively by the Electron application'* ]]; then
      ok "CLI 拒绝 desktop profile（exit $cli_rc）"
    else
      bad "CLI 没有拒绝 desktop profile：exit=$cli_rc $cli_out"
    fi
  else
    skip "缺少产物里的 CLI，跳过 desktop profile 独占检查"
  fi
}
