#!/usr/bin/env bash
# 轻量静态检查与上游补丁双路线校验。
#
#   ./scripts/check-static.sh                       # 离线静态检查（语法 / PKGBUILD / 补丁登记 / 文档 / Workflow / ShellCheck）
#   ./scripts/check-static.sh --with-upstream       # 在离线检查之外，追加上游双路线试打与远端源码包 sha256 校验
#   ./scripts/check-static.sh --upstream-only       # 仅运行上游双路线试打与源码包校验（供 CI 拆分步骤）
#   ./scripts/check-static.sh --require-shellcheck  # 缺少 shellcheck 时直接判失败（默认跳过）
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM_REPO_URL="${REPO_URL:-https://github.com/deepseek-ai/deepseek-harness.git}"

RUN_OFFLINE=1
RUN_UPSTREAM=0
REQUIRE_SHELLCHECK=0
seen_with_upstream=0
seen_upstream_only=0

usage() {
  cat <<'EOF'
用法：
  ./scripts/check-static.sh [选项]

选项：
  --with-upstream       除离线静态检查外，拉取（或复用）干净上游树做双路线试打，
                        并校验 PKGBUILD source[0] 远端源码包 sha256 与顶层目录名
  --upstream-only       仅运行上游双路线试打与源码包校验（供 CI 独立步骤调用）
  --require-shellcheck  缺少 shellcheck 时判失败（默认跳过）
  -h, --help            显示此帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-upstream)
      seen_with_upstream=1
      RUN_UPSTREAM=1
      shift
      ;;
    --upstream-only)
      seen_upstream_only=1
      RUN_OFFLINE=0
      RUN_UPSTREAM=1
      shift
      ;;
    --require-shellcheck)
      REQUIRE_SHELLCHECK=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数：$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if (( seen_with_upstream && seen_upstream_only )); then
  echo "错误：--with-upstream 与 --upstream-only 不能同时使用" >&2
  exit 2
fi

WORK_DIR="$(mktemp -d /tmp/dsh-check-static-XXXXXX)"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

pass=0
fail=0
skipped=0
ok()   { echo "  [PASS] $1"; pass=$((pass+1)); }
bad()  { echo "  [FAIL] $1"; fail=$((fail+1)); }
skip() { echo "  [SKIP] $1"; skipped=$((skipped+1)); }
info() { echo "  [INFO] $1"; }

# 消费结构化输出（每行 `<PASS|FAIL|SKIP|INFO|HEAD>\t<消息>`），保持计数器累加在当前 shell。
consume_report() {
  local report_file="$1" tag msg
  while IFS=$'\t' read -r tag msg; do
    case "$tag" in
      HEAD) echo "$msg" ;;
      PASS) ok "$msg" ;;
      FAIL) bad "$msg" ;;
      SKIP) skip "$msg" ;;
      INFO) info "$msg" ;;
      "")   ;;
      *)    info "$tag $msg" ;;
    esac
  done < "$report_file"
}

# 读取 PKGBUILD 核心元数据到 NUL 分隔流，供多个检查复用。
read_pkgbuild_stream() {
  bash -c '
    set -euo pipefail
    source "$1" >/dev/null 2>&1
    printf "pkgname\t%s\0pkgver\t%s\0pkgrel\t%s\0_tag\t%s\0_commit\t%s\0_srcdirname\t%s\0install\t%s\0" \
      "${pkgname:-}" "${pkgver:-}" "${pkgrel:-}" "${_tag:-}" "${_commit:-}" "${_srcdirname:-}" "${install:-}"
    printf "_pnpm_version\t%s\0" "${_pnpm_version:-}"
    for x in "${depends[@]-}"; do printf "depends\t%s\0" "$x"; done
    for x in "${source[@]-}"; do printf "source\t%s\0" "$x"; done
    for x in "${sha256sums[@]-}"; do printf "sha256sums\t%s\0" "$x"; done
  ' _ "$ROOT/PKGBUILD"
}

check_shell_and_shellcheck() {
  echo "== 1. Shell 语法、权限与 ShellCheck =="
  shopt -s nullglob
  local scripts=("$ROOT"/scripts/*.sh)
  local targets=("$ROOT/PKGBUILD" "$ROOT/dsh-desktop-linux.install" "${scripts[@]}")
  local f rel err_out syntax_bad=0 perm_bad=0 shebang_bad=0

  if (( ${#scripts[@]} == 0 )); then
    bad "scripts/ 下没有找到任何 .sh 脚本"
    return
  fi

  for f in "${targets[@]}"; do
    rel="${f#"$ROOT"/}"
    if ! err_out="$(bash -n "$f" 2>&1)"; then
      bad "$rel 存在 bash 语法错误：${err_out//$'\n'/ | }"
      syntax_bad=1
    fi
  done
  if (( ! syntax_bad )); then
    ok "bash -n 语法检查通过（${#targets[@]} 个文件）"
  fi

  local first_line=""
  for f in "${scripts[@]}"; do
    rel="${f#"$ROOT"/}"
    IFS= read -r first_line < "$f" || first_line=""
    # 被 source 的库也要跑 bash -n 和 ShellCheck，但不提供命令行入口。
    if [[ "$first_line" == '# shellcheck shell=bash' ]]; then
      if [[ -x "$f" ]]; then
        bad "$rel 是函数库，应移除可执行权限"
        perm_bad=1
      fi
      continue
    fi
    if [[ ! -x "$f" ]]; then
      bad "$rel 缺少可执行权限（+x）"
      perm_bad=1
    fi
    if [[ "$first_line" != '#!/usr/bin/env bash' ]]; then
      bad "$rel 首行 shebang 应为 #!/usr/bin/env bash（实际：${first_line:-空}）"
      shebang_bad=1
    fi
  done
  if (( ! perm_bad && ! shebang_bad )); then
    ok "Shell 入口和函数库的首行及执行权限正确（${#scripts[@]} 个文件）"
  fi

  if command -v shellcheck >/dev/null 2>&1; then
    local sc_out sc_rc=0
    sc_out="$(cd "$ROOT" && shellcheck -S warning -x scripts/*.sh 2>&1)" || sc_rc=$?
    if (( sc_rc == 0 )); then
      ok "shellcheck -S warning 通过（${#scripts[@]} 个脚本）"
    else
      bad "shellcheck -S warning 检查失败："
      printf '%s\n' "$sc_out" | head -n 40 | sed 's/^/         /'
    fi
  elif (( REQUIRE_SHELLCHECK )); then
    bad "系统未安装 shellcheck（已指定 --require-shellcheck）"
  else
    skip "系统未安装 shellcheck，跳过脚本静态分析"
  fi
}

check_offline_python() {
  local pkg_stream="$WORK_DIR/pkgbuild.nul"
  local report_file="$WORK_DIR/offline.report"
  if ! read_pkgbuild_stream > "$pkg_stream"; then
    bad "无法在干净 bash 子 shell 中 source PKGBUILD"
    return
  fi

  local py_rc=0
  python3 -B "$ROOT/scripts/check_static.py" offline "$pkg_stream" \
    > "$report_file" 2>"$WORK_DIR/offline.err" || py_rc=$?

  if (( py_rc != 0 )); then
    bad "离线检查 Python 校验器异常退出（exit $py_rc）：$(tr '\n' ' ' < "$WORK_DIR/offline.err")"
    return
  fi
  consume_report "$report_file"
}

check_pkgbuild_dir_dry_run() {
  echo "== 6. pkgbuild-dir.sh 摊平演练 =="
  local dry="$WORK_DIR/pkgbuild-dry"
  local pkg_out
  if ! pkg_out="$("$ROOT/scripts/pkgbuild-dir.sh" "$dry" 2>&1)"; then
    bad "scripts/pkgbuild-dir.sh 执行失败：${pkg_out//$'\n'/ | }"
    return
  fi

  local dry_err=0 count=0
  if ! cmp -s "$ROOT/PKGBUILD" "$dry/PKGBUILD"; then
    bad "摊平目录中的 PKGBUILD 与仓库根不一致"
    dry_err=1
  fi

  local pkg_stream="$WORK_DIR/pkgbuild-dry.nul"
  read_pkgbuild_stream > "$pkg_stream"
  local tag val pkg_install=""
  local -a local_sources=()
  while IFS= read -r -d '' entry; do
    tag="${entry%%$'\t'*}"
    val="${entry#*$'\t'}"
    case "$tag" in
      install) pkg_install="$val" ;;
      source)
        if [[ "$val" != *'://'* && "$val" != *'::'* ]]; then
          local_sources+=("$val")
        fi
        ;;
    esac
  done < "$pkg_stream"

  if [[ -n "$pkg_install" ]]; then
    if [[ ! -f "$dry/$pkg_install" ]] || ! cmp -s "$ROOT/$pkg_install" "$dry/$pkg_install"; then
      bad "摊平目录中缺失或不一致的 install 脚本：$pkg_install"
      dry_err=1
    fi
  fi

  local s src_orig
  for s in "${local_sources[@]}"; do
    if [[ "$s" == *.patch ]]; then
      src_orig="$ROOT/patches/$s"
    else
      src_orig="$ROOT/assets/$s"
    fi
    if [[ ! -f "$dry/$s" ]] || ! cmp -s "$src_orig" "$dry/$s"; then
      bad "摊平目录中缺失或不一致的本地 source：$s"
      dry_err=1
    else
      count=$((count + 1))
    fi
  done

  if (( ! dry_err )); then
    ok "pkgbuild-dir.sh 摊平完整且与源文件逐字节一致（PKGBUILD + $pkg_install + $count 项本地 source）"
  fi
}

check_upstream_dual_route_and_tarball() {
  echo "== 7. 上游基线双路线试打与远端源码包校验 =="
  local pkg_stream="$WORK_DIR/upstream-pkg.nul"
  if ! read_pkgbuild_stream > "$pkg_stream"; then
    bad "无法读取 PKGBUILD 元数据"
    return
  fi

  local tag val pkg_tag="" pkg_commit="" pkg_srcdirname="" pkg_url="" pkg_sha256=""
  local -a pkg_patches=()
  while IFS= read -r -d '' entry; do
    tag="${entry%%$'\t'*}"
    val="${entry#*$'\t'}"
    case "$tag" in
      _tag) pkg_tag="$val" ;;
      _commit) pkg_commit="$val" ;;
      _srcdirname) pkg_srcdirname="$val" ;;
      source)
        if [[ -z "$pkg_url" ]]; then
          pkg_url="${val#*::}"
        elif [[ "$val" == *.patch ]]; then
          pkg_patches+=("$val")
        fi
        ;;
      sha256sums)
        if [[ -z "$pkg_sha256" ]]; then
          pkg_sha256="$val"
        fi
        ;;
    esac
  done < "$pkg_stream"

  local -a asset_pairs=()
  if ! python3 -B "$ROOT/scripts/check_static.py" assets > "$WORK_DIR/assets"; then
    bad "无法解析 scripts/apply-patches.sh 中的 ASSETS"
    return
  fi
  mapfile -t asset_pairs < "$WORK_DIR/assets"

  local w="$WORK_DIR/upstream"
  mkdir -p "$w"

  # 绝不修改仓库中现有的 ./upstream：若提交匹配则直接用只读 git archive，否则在临时目录浅克隆。
  local upstream_src="" local_head=""
  if [[ -d "$ROOT/upstream/.git" ]]; then
    local_head="$(git -C "$ROOT/upstream" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$local_head" == "$pkg_commit" ]]; then
      upstream_src="$ROOT/upstream"
      ok "复用本地 upstream HEAD（${pkg_commit:0:8}，只读 git archive 不改动工作树）"
    else
      info "本地 upstream HEAD (${local_head:-未知}) != PKGBUILD _commit (${pkg_commit:0:8})，改为临时目录克隆"
    fi
  fi

  if [[ -z "$upstream_src" ]]; then
    info "正在临时目录克隆 $pkg_tag..."
    local repo="$w/repo"
    if ! git clone --depth 1 --branch "$pkg_tag" -- "$UPSTREAM_REPO_URL" "$repo" >/dev/null 2>&1; then
      rm -rf "$repo"
      if ! git clone -- "$UPSTREAM_REPO_URL" "$repo" >/dev/null 2>&1 \
        || ! ( git -C "$repo" checkout --detach "$pkg_tag" >/dev/null 2>&1 \
            || git -C "$repo" checkout --detach "origin/$pkg_tag" >/dev/null 2>&1 ); then
        bad "临时克隆上游 $pkg_tag 失败"
        repo=""
      fi
    fi
    if [[ -n "$repo" ]]; then
      local cloned_head
      cloned_head="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
      if [[ "$cloned_head" == "$pkg_commit" ]]; then
        ok "临时克隆基线校验通过：$pkg_tag == ${pkg_commit:0:8}"
        upstream_src="$repo"
      else
        bad "上游 $pkg_tag 的 HEAD (${cloned_head:-空}) 与 PKGBUILD _commit ($pkg_commit) 不一致"
      fi
    fi
  fi

  if [[ -n "$upstream_src" ]]; then
    mkdir -p "$w/tree-git" "$w/tree-patch"
    if ! git -C "$upstream_src" archive HEAD | tar -xf - -C "$w/tree-git" \
      || ! git -C "$upstream_src" archive HEAD | tar -xf - -C "$w/tree-patch"; then
      bad "从 $upstream_src 解出干净上游树失败"
    else
      # 在试打前读取锁定提交的原始声明，本地 upstream 的未提交改动不参与检查。
      local pnpm_result
      if pnpm_result="$(python3 -B "$ROOT/scripts/check_static.py" pnpm "$pkg_stream" "$w/tree-git/package.json" 2>&1)"; then
        ok "$pnpm_result"
      else
        bad "$pnpm_result"
      fi
      local git_apply_ok=1 gnu_patch_ok=1
      git -C "$w/tree-git" init -q

      shopt -s nullglob
      local disk_patches=("$ROOT"/patches/*.patch)
      local p err_msg=""
      for p in "${disk_patches[@]}"; do
        if ! err_msg="$(git -C "$w/tree-git" apply "$p" 2>&1)"; then
          bad "git apply 失败（$(basename "$p")）：${err_msg//$'\n'/ | }"
          git_apply_ok=0
          break
        fi
      done
      if (( git_apply_ok )); then
        ok "路线 1（git apply）按序应用全部 ${#disk_patches[@]} 个补丁成功"
      fi

      local pname
      for pname in "${pkg_patches[@]}"; do
        if ! err_msg="$(cd "$w/tree-patch" && patch -Np1 -i "$ROOT/patches/$pname" </dev/null 2>&1)"; then
          bad "GNU patch -Np1 失败（$pname）：${err_msg//$'\n'/ | }"
          gnu_patch_ok=0
          break
        fi
      done
      if (( gnu_patch_ok )); then
        ok "路线 2（patch -Np1）按 PKGBUILD 顺序应用全部 ${#pkg_patches[@]} 个补丁成功"
      fi

      local entry asset_src asset_dst
      for entry in "${asset_pairs[@]}"; do
        asset_src="${entry%%:*}"
        asset_dst="${entry#*:}"
        if ! install -Dm644 "$ROOT/$asset_src" "$w/tree-git/$asset_dst" \
          || ! install -Dm644 "$ROOT/$asset_src" "$w/tree-patch/$asset_dst"; then
          bad "无法放置资产 $asset_src → $asset_dst"
          return
        fi
      done

      if (( git_apply_ok && gnu_patch_ok )); then
        local diff_file="$w/routes.diff"
        if diff -ru --exclude=.git --exclude='*.orig' "$w/tree-git" "$w/tree-patch" > "$diff_file"; then
          ok "双路线产物树逐字节一致（git apply == patch -Np1）"
        else
          bad "git apply 与 GNU patch -Np1 两条路线结果不一致："
          head -n 40 "$diff_file" | sed 's/^/         /'
        fi
      fi
    fi
  fi

  # B2：校核 PKGBUILD source[0] 远端源码包 sha256 与顶层目录名
  info "正在下载并校验源码包：$pkg_url"
  local tarball="$w/source.tar.gz"
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 120 "$pkg_url" -o "$tarball"; then
    bad "下载 PKGBUILD source[0] 源码包失败：$pkg_url"
    return
  fi

  local got_sha256
  got_sha256="$(sha256sum "$tarball" | awk '{print $1}')"
  if [[ "$got_sha256" == "$pkg_sha256" ]]; then
    ok "PKGBUILD source[0] 远端源码包 sha256 一致（${got_sha256:0:12}…）"
  else
    bad "PKGBUILD source[0] 源码包 sha256 不一致：期望 $pkg_sha256 实际 $got_sha256"
  fi

  local first_member
  if first_member="$(python3 -B "$ROOT/scripts/check_static.py" first-member "$tarball" 2>&1)"; then
    if [[ -n "$first_member" ]] && [[ "$first_member" == "$pkg_srcdirname" || "$first_member" == "$pkg_srcdirname/"* ]]; then
      ok "源码包顶层目录与 _srcdirname 一致（$pkg_srcdirname）"
    else
      bad "源码包首个条目（${first_member:-空}）不匹配 _srcdirname（$pkg_srcdirname）"
    fi
  else
    bad "解析源码包 tar.gz 失败：$first_member"
  fi
}

if (( RUN_OFFLINE )); then
  check_shell_and_shellcheck
  check_offline_python
  check_pkgbuild_dir_dry_run
fi

if (( RUN_UPSTREAM )); then
  check_upstream_dual_route_and_tarball
fi

echo
echo "== 汇总：$pass 通过 / $fail 失败 / $skipped 跳过 =="
(( fail == 0 ))
