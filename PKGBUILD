# Maintainer: ffyfox <299493445+ffyfox@users.noreply.github.com>
#
# 官方 DeepSeek Harness 桌面端（Linux），从上游 monorepo 的 release 源码包构建。
# 这不是社区套壳版：跑的就是上游 apps/desktop 的 Electron 打包流水线。
#
# 本目录里的 *.patch 是补丁系列（见 patches/README.md）。它们必须平铺在 PKGBUILD 旁边：
# makepkg 只在 PKGBUILD 所在目录里按 basename 找本地 source，放进 patches/ 子目录会直接报
# "<file> was not found in the build directory and is not a URL"（实测）。用
# scripts/pkgbuild-dir.sh 从仓库根目录生成这个平铺目录。
#
# 注意：namcap 的 invalidstartdir 规则会连注释一起扫，所以上面刻意用「PKGBUILD 所在目录」
# 而不是 makepkg 那个起始目录变量名——写了字面量就会被报成 "File referenced in ..."，
# 让 namcap 出假阳性。精确写法见 scripts/pkgbuild-dir.sh 的注释。
#
# 硬性前提：pnpm 11.x。pnpm 11 会按上游 packageManager 自动切换版本；
# pnpm 9 会报 ERR_PNPM_LOCKFILE_CONFIG_MISMATCH。

pkgname=dsh-desktop-linux
pkgver=0.4.0alpha2
pkgrel=1
_tag='dsh-v0.4.0-alpha.2'
_commit='22f5e5ba5fe4990824a6d5101e75d752763d9ac0'
# GitHub 源码包的顶层目录名 = <repo>-<tag>，tag 自带的 "v" 不剥（实测 dsh-v0.2.1-alpha.2）
_srcdirname="deepseek-harness-$_tag"
_pnpm_version='11.28.5'

pkgdesc='Official DeepSeek Harness desktop application (Electron shell around a bundled dsh runtime)'
# 两个架构都出，但都必须在各自的机器上原生打：package-target 的宿主守卫要求宿主架构 == 目标
# 架构（交叉构建在 prepare 阶段就会去执行目标平台的 Electron/Node/Python）。所以 CI 是两个
# arch job：x86_64 跑在 ubuntu-26.04 + archlinux 镜像，aarch64 跑在 ubuntu-26.04-arm +
# Arch Linux ARM 镜像。makepkg 侧按 $CARCH 选目标，见 build() 与 package()。
arch=('x86_64' 'aarch64')
url='https://github.com/ffyfox/dsh-desktop-linux'
license=('MIT')
# 上游 deb/rpm 的 control 里声明的运行时依赖，换成 Arch 的包名，再加上 ldd 显示而
# Debian 那边由传递依赖带来的 alsa-lib / dbus。剩下的（cairo、pango、libx11、libcups、
# libgbm、libxkbcommon、at-spi2-core、libepoxy、wayland …）都由 gtk3 拉进来——实测
# `pactree -u gtk3` 含 mesa，包级别 namcap 对这些一条也没报。
# libxcrypt-compat 是唯一落在 gtk3 闭包外的：捆绑 Python 里那个已废弃的 _crypt 模块链接
# libcrypt.so.1，而 glibc 2.38 之后这个 soname 由 libxcrypt-compat 提供。namcap 会报它。
# libdbusmenu-glib 同理是 namcap 看不见的一项，但成因不同：它不是 ELF 依赖而是 dlopen 的。
# Electron 的 Linux 托盘走进程内 StatusNotifierItem（二进制里没有 appindicator 字样，
# ldd/NEEDED 里也没有），图标本身不需要 libappindicator；但托盘菜单要靠
# libdbusmenu-glib.so.4 才能导出（二进制里有这个库名和 dbusmenu_* 符号名，却不在 NEEDED 里）。
# 缺了它，托盘图标还在、右键菜单是空的——等于没有退出入口。
depends=('gtk3' 'nss' 'libnotify' 'libxtst' 'xdg-utils' 'at-spi2-core'
         'libsecret' 'alsa-lib' 'dbus' 'libxcrypt-compat' 'libdbusmenu-glib')
# python 是 node-gyp 的后备：正常情况下 node-pty / sharp / koffi / native-system 都命中预编译
# 产物（实测这次构建没有编译任何东西），但预编译缺失时 pnpm install 会退回源码编译。
# 其余构建工具（patch、bsdtar、make、gcc）由 makepkg 假定存在的 base-devel 提供。
makedepends=('nodejs' 'pnpm' 'python')
# 与 AUR 上同上游的 deepseek-harness-desktop 撞一个文件：
# /usr/share/icons/hicolor/scalable/apps/deepseek-harness.svg。pacman 遇到同名文件会直接拒装，
# 声明冲突让它先提示卸掉对方；本机从旧包名升上来也走这条路。
conflicts=('deepseek-harness-desktop')
options=('!strip' '!debug' '!emptydirs')
install="$pkgname.install"

# makepkg 的 $CARCH → 上游的构建目标与「未打包目录」名。arm64 的未打包目录带架构后缀是
# 补丁 0009 定的（electron-builder 以 x64 为默认架构，arm64 那个叫 linux-arm64-unpacked），
# 与 scripts/verify.sh 里的同名映射一致。
_dsh_target() {
  case "${CARCH:-x86_64}" in
    x86_64)  printf 'linux-x64' ;;
    aarch64) printf 'linux-arm64' ;;
    *)       return 1 ;;
  esac
}

_dsh_unpacked_dir() {
  case "${CARCH:-x86_64}" in
    x86_64)  printf 'linux-unpacked' ;;
    aarch64) printf 'linux-arm64-unpacked' ;;
    *)       return 1 ;;
  esac
}

# 上游的 npm 脚本名用的是 electron-builder 的架构词（x64 / arm64），与目录名
# （linux-x64 / linux-arm64）不是一个写法：脚本是 package:linux:x64:unsigned:dir。
_dsh_pkgarch() {
  case "${CARCH:-x86_64}" in
    x86_64)  printf 'x64' ;;
    aarch64) printf 'arm64' ;;
    *)       return 1 ;;
  esac
}

source=("$pkgname-$pkgver.tar.gz::https://github.com/deepseek-ai/deepseek-harness/archive/refs/tags/$_tag.tar.gz"
        # 补丁必须平铺（见文件头说明），顺序即文件名顺序
        '0001-desktop-target-model-add-linux-x64.patch'
        '0002-package-target-add-linux-x64.patch'
        '0003-electron-builder-linux-configuration.patch'
        '0004-prepare-target-electron-distribution.patch'
        '0005-desktop-linux-release-settings.patch'
        '0006-desktop-package-linux-scripts.patch'
        '0007-tests-linux-x64-supported.patch'
        '0008-desktop-host-runtime-standalone-node.patch'
        '0009-desktop-packaging-host-runtime.patch'
        '0011-desktop-linux-package-metadata.patch'
        '0012-desktop-build-commit-release-archive.patch'
        '0013-desktop-linux-tray.patch'
        '0016-desktop-linux-caption.patch'
        '0017-desktop-host-resources-path.patch'
        '0018-desktop-linux-glass-mode.patch'
        '0019-desktop-linux-frameless.patch'
        '0020-desktop-linux-cli-command.patch'
        # 补丁系列是文本 diff，装不下托盘 PNG —— GNU patch（makepkg 与 PKGBUILD 都用它）
        # 不支持 git 的二进制补丁。所以这张图作为普通本地 source 平铺过来，由 prepare() 放进源码树。
        'tray-linux.png')
sha256sums=('369ed0b6a487bb5a1b6d08416a97142750e8e46c2df388b97560bb1949dd2d48'
            'cd64cc309604a43ea8e6738eff7edf020e2ab6733b19d3853a1bfcf61cf31f6e'
            '29b0713c0f45c5091f71aae29382c2dd2d24352034fe0b515c6c417a278724b1'
            'd2762df6bfcfcee0d1f620e1bf8e36542e2824806941337c6ef6c875f710b574'
            '9d6f4b0c701d68ff350cbe97ae7ca1b9c723338417ac813ec90b0fb014c95968'
            '898571ff1464f68c7ba63cbb000e1eb30bd255e21c0c75dcdc51fa5e76220c4f'
            'd4450d34e75f696fd7fd57986525ba1751060a9f9001d308c6fd5a8cdd37dde1'
            '3f4ac89bd73483db043906d8b8ef714388c00db7bf57ff595ec39378d5018fa0'
            'c0ebcff445713bd091bd0d60cf1cb727958c8e1f5fc09325aec48683a3f5c0f4'
            '8331ff3252a8a41f0785a9d2a88b14a64d20c63b44c9c9d7fbbaaf5157159976'
            'a3ff4a524a4ebe28551797bd36dab7b7139516e668462f054e616e8a521e3e8f'
            '344ea3db1a2b8c36041dc4d732945524fe7b9953bed272985a00971e9ebb63c6'
            '1eb2d91810338e344b61c7f10d4ff00222a3c2f67793bd7da924ef4cc423616c'
            '198c86b68beac9fc5820720a8139b6888051f107283cbbf2746e3824bd9a3ac5'
            'd8fbc38fab08edb10f97fe5ea98562013036f6493c5a7e18eaa608428042b388'
            'a3ab8c1b01b6bd4ba6647879aa91317c9b208575131147e0b5129474e9fca444'
            'cf316a12d8a1c11dcf3750fac214832a3fac9db4289a25c6212a72e7ba2b3155'
            'a59627ea5a3ecec9305f862c9fcaca6d6a10c998b9f1b9e77d0f944e7ffa155e'
            'd1153ab7bb1c61ca7f6568b4525f6c3f3c7bf9a9e29af1697f3c02da7dee5322')

# 这两段函数也供 scripts/select-pnpm.sh 调用，摊平后的 PKGBUILD 仍可独立构建。
# 上游 package-target.ts、flock-entry.ts 和 dev.ts 会直接用 node 执行 npm_execpath。
# pnpm 自管理可能切到 @pnpm/exe 二进制，需要在相同的 packageManager 下实测入口。
_dsh_pnpm_entry_runs_under_node() (
  local probe
  probe="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$probe"' EXIT
  cd "$probe" || return 1
  cat > package.json <<JSON
{ "name": "pnpm-entry-probe", "private": true, "packageManager": "pnpm@$_pnpm_version",
  "scripts": { "probe": "node probe.cjs" } }
JSON
  cat > probe.cjs <<'JS'
require('node:child_process').execFileSync(process.execPath, [process.env.npm_execpath, '--version'], { stdio: 'ignore' })
JS
  "$1" run --silent probe >/dev/null 2>&1
)

# stdout 只返回被选中的可执行路径，诊断信息走 stderr。
_dsh_select_pnpm() {
  local system fallback candidate version
  system="$(command -v pnpm || true)"
  fallback="$HOME/.local/share/dsh-pnpm-11/node_modules/.bin/pnpm"
  for candidate in "$system" "$fallback"; do
    [[ -x "$candidate" ]] || continue
    version="$("$candidate" --version 2>/dev/null)" || continue
    if [[ "$version" != "${_pnpm_version%%.*}."* ]]; then
      echo "跳过 $candidate：版本 $version 与 pnpm@$_pnpm_version 主版本不符" >&2
    elif ! _dsh_pnpm_entry_runs_under_node "$candidate"; then
      echo "跳过 $candidate：npm_execpath 无法由 node 执行，请用 npm 或 corepack 安装" >&2
    else
      echo "==> 使用 $candidate ($version)" >&2
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  echo "请安装隔离版 pnpm（Arch 需另装 npm）：npm i --prefix ~/.local/share/dsh-pnpm-11 pnpm@$_pnpm_version" >&2
  return 1
}

prepare() {
  cd "$srcdir"

  # makepkg 只在成功后才清 $srcdir。失败重跑时它会重新解包源码包，把补丁改过的文件恢复
  # 原状，却留下补丁新增的文件（如 0011 / 0018 / 0019 / 0020 的新文件）—— 于是后续补丁
  # 变成「一半已应用」，正向反向都打不上。直接从源码包重建工作树，prepare() 就可以反复执行。
  rm -rf "$_srcdirname"
  bsdtar -xf "$srcdir/$pkgname-$pkgver.tar.gz" -C "$srcdir"
  cd "$_srcdirname"

  # 全部补丁都相对同一个基线（$_tag）生成，互相独立，按文件名顺序应用即可。
  local patchfile
  for patchfile in "${source[@]}"; do
    [[ "$patchfile" == *.patch ]] || continue
    msg2 "applying $(basename "$patchfile")"
    patch -Np1 -i "$srcdir/$(basename "$patchfile")" || return 1
  done

  # 托盘 PNG 落进上游的资源目录（为什么不做成补丁见 source 里的说明）。补丁 0013 让 Linux 的
  # 托盘指向 resources/tray-linux.png，electron-builder 再把它拷进产物的 resources/。
  # 这张图由上游自己的渲染器生成：apps/desktop 里跑 `pnpm run render:tray-icon`（补丁 0013
  # 让该脚本除了 ICO 之外也输出这张 PNG），然后拷进仓库的 assets/。
  install -Dm644 "$srcdir/tray-linux.png" apps/desktop/resources/tray-linux.png
}

build() {
  cd "$_srcdirname"

  export PATH="/usr/bin:$PATH"

  # 隔离的 dsh 数据目录：构建期 Host 会往这里写东西，绝不能落到用户真实的 ~/.dsh。
  export DSH_HOME="$srcdir/dsh-home"

  # 上游平时从 git checkout 读这两个值（scripts/client-build-environment.ts 的
  # repositoryCommitHash、apps/desktop/scripts/desktop-build-commit.mjs 的
  # readDesktopBuildCommit）。release 源码包里没有 .git，所以显式给出；补丁 0012 让环境里
  # 记下的这一对优先于 git —— 否则 makepkg 的 $srcdir 落在本仓库工作树里，探针会成功，
  # 把本仓库的 HEAD 当成上游提交记进产物。dirty=1 是事实：这个构建确实打了补丁。
  export DSH_CLIENT_COMMIT_HASH="$_commit"
  export DSH_DESKTOP_BUILD_COMMIT="$_commit"
  export DSH_DESKTOP_BUILD_DIRTY=1

  local PNPM
  PNPM="$(_dsh_select_pnpm)" || return 1

  # 上游 0.3.0 的 --unsigned 路径不读 .env.linux（localUnsignedPackageEnvironment 直接给出
  # APP_ID=com.deepseek.harness），所以这里不再写发布设置文件。构建期内部的 pnpm 要走镜像源时，
  # 直接把 DSH_DESKTOP_NPM_REGISTRY 传进环境即可（它不在被剥离的发布设置名单里）：
  #   DSH_DESKTOP_NPM_REGISTRY=https://registry.npmmirror.com makepkg -C -s --nocheck
  # （本机实测 registry.npmjs.org 单条请求要 30–40 秒，payload 安装会直接超时失败。）

  "$PNPM" install --frozen-lockfile

  # 可选：复用一份已有的打包流水线下载缓存。流水线自己的缓存是树内的
  # apps/desktop/.desktop-build/downloads/（键 = 资产内容的 sha256，Electron 那条是下载 URL 的
  # sha256），而 makepkg 每次从源码包重建这棵树，所以默认每次都要重下 Electron（~117MB）与
  # primary-runtime 的 Node/Python/wheels（~110MB）。指向一份已有的 downloads 目录即可跳过：
  #   DSH_DESKTOP_LINUX_DOWNLOAD_CACHE=/path/to/.desktop-build/downloads makepkg -C -s --nocheck
  # 不设这个变量时行为完全不变；设了也只是 cp -n，绝不覆盖已有文件。
  if [[ -n "${DSH_DESKTOP_LINUX_DOWNLOAD_CACHE:-}" ]]; then
    install -d apps/desktop/.desktop-build/downloads
    cp -an "$DSH_DESKTOP_LINUX_DOWNLOAD_CACHE/." apps/desktop/.desktop-build/downloads/
  fi

  # Electron 二进制（~117MB）平时由 require('electron') 首次自动下载到 ~/.cache/electron。
  # 这里显式预热一次，让下载失败发生在构建前，而不是打包流水线中途。
  #
  # 注意：@electron/get 即使在缓存命中时也会回源拉同源的 SHASUMS256.txt 校验，所以要打到
  # GitHub releases 的网络不通（实测 curl 直连/代理都超时）时这一步会以 `TypeError: fetch failed`
  # 失败。此时在 makepkg 前加一个镜像变量即可，缓存键随 URL 变、命中后只多拉那份 6.7KB 清单：
  #   ELECTRON_MIRROR=https://npmmirror.com/mirrors/electron/ makepkg -C -s --nocheck
  # 该镜像的清单与 GitHub 官方那份逐字节相同，CI（GitHub runner）不需要这个变量。
  node apps/desktop/node_modules/electron/install.js

  # 只要未打包目录：Arch 包直接把未打包树装进 /opt，不需要再套一层 AppImage/deb/rpm。
  local pkgarch
  if ! pkgarch="$(_dsh_pkgarch)"; then
    error "不支持的目标架构：${CARCH:-未设置}"
    return 1
  fi
  "$PNPM" --dir apps/desktop run "package:linux:${pkgarch}:unsigned:dir"
}

package() {
  cd "$_srcdirname"

  local target unpacked
  if ! target="$(_dsh_target)" || ! unpacked="$(_dsh_unpacked_dir)"; then
    error "不支持的目标架构：${CARCH:-未设置}"
    return 1
  fi
  unpacked="apps/desktop/.desktop-build/targets/${target}/unsigned-artifacts/${unpacked}"
  if [[ ! -d "$unpacked" ]]; then
    error "找不到 $unpacked，构建产物路径可能变了"
    return 1
  fi

  install -d "$pkgdir/opt/deepseek-harness-desktop"
  cp -a "$unpacked"/. "$pkgdir/opt/deepseek-harness-desktop/"

  # 可执行文件名由上游 linux.executableName 决定（补丁 0003），是 deepseek-harness。
  install -d "$pkgdir/usr/bin"
  ln -s /opt/deepseek-harness-desktop/deepseek-harness "$pkgdir/usr/bin/deepseek-harness"

  # .desktop 照上游 deb/rpm 里 electron-builder 生成的那一份写，只改安装前缀。
  install -d "$pkgdir/usr/share/applications"
  cat > "$pkgdir/usr/share/applications/deepseek-harness.desktop" <<'EOF'
[Desktop Entry]
Name=DeepSeek Harness
Exec="/opt/deepseek-harness-desktop/deepseek-harness" %U
Terminal=false
Type=Application
Icon=deepseek-harness
StartupWMClass=deepseek-harness
Comment=Electron desktop shell for a bundled dsh runtime and external plugins
MimeType=x-scheme-handler/dsh;
Categories=Development;
EOF

  install -Dm644 apps/desktop/resources/icon-macos.svg \
    "$pkgdir/usr/share/icons/hicolor/scalable/apps/deepseek-harness.svg"

  install -Dm644 LICENSE "$pkgdir/usr/share/licenses/$pkgname/LICENSE"

  # 上游的 AppArmor profile 是 fpm 的 deb/rpm target 写进 linux-unpacked 的
  # （FpmTarget 里 copyFile(scripts.appArmor, resourceDir/apparmor-profile)），--dir 构建
  # 没有这个文件。这里照上游模板写一份，路径换成我们的安装前缀。Arch 默认不开 AppArmor，
  # 未启用时这个文件是惰性的；加载交给 .install。
  install -d "$pkgdir/etc/apparmor.d"
  cat > "$pkgdir/etc/apparmor.d/deepseek-harness" <<'EOF'
abi <abi/4.0>,
include <tunables/global>

profile "deepseek-harness" "/opt/deepseek-harness-desktop/deepseek-harness" flags=(unconfined) {
  userns,

  # Site-specific additions and overrides. See local/README for details.
  include if exists <local/deepseek-harness>
}
EOF

  # setuid 位由 .install 按内核是否支持非特权 user namespace 决定，与上游 postinst 一致。
  chmod 0755 "$pkgdir/opt/deepseek-harness-desktop/chrome-sandbox"
}
