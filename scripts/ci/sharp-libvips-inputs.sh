#!/usr/bin/env bash
# 在 sharp-libvips 的临时构建容器内运行。只有 /packaging 会带回宿主机。
set -e
inputs="$1/inputs"
mkdir "$inputs" "$inputs/files" "$inputs/licenses"

# 固定版本的 posix.sh 直接将下载流交给 tar 或 patch。先保存再重定向，
# 这样下载失败不会被管道末端掩盖，第二次构建 FreeType 也复用相同输入。
fetch_input() {
  local url=$1 name=${1##*/}
  input_file="$inputs/files/$name"
  if [[ -e $input_file ]]; then
    grep -Fxq "$name"$'\t'"$url" "$inputs/sources.tsv"
    return
  fi
  curl -fsSL --retry 3 --max-time 300 "$url" > "$input_file"
  test -s "$input_file"
  printf '%s\t%s\n' "$name" "$url" >> "$inputs/sources.tsv"
  (cd "$inputs" && sha256sum "files/$name" >> SHA256SUMS)
}

sed -E -f - "$1/build/posix.sh" > "$inputs/build.sh" <<'SED'
  s@^( *)\$CURL (https://.*) \| (tar .*|patch .*)$@\1fetch_input \2\n\1\3 < "$input_file"@
  s@^\$CURL -O .*THIRD-PARTY-NOTICES.md$@cp "$PACKAGE/THIRD-PARTY-NOTICES.md" .@
SED
if grep -F "\$CURL" "$inputs/build.sh"; then
  echo '发现未捕获的下载命令' >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$inputs/build.sh"

# 上游会修改 librsvg 的 Cargo.toml 并重新解析依赖，须取构建后的锁文件。
cd "$inputs"
cp "$DEPS/rsvg/Cargo.lock" .
mkdir .cargo
cargo vendor --locked --versioned-dirs --manifest-path "$DEPS/rsvg/Cargo.toml" vendor > .cargo/config.toml
cargo metadata --locked --offline --manifest-path "$DEPS/rsvg/Cargo.toml" --format-version 1 > /dev/null
cd "$DEPS"
# GLib 的 COPYING 是指向 LICENSES 目录的链接，mozjpeg 的条款还引用了 README.ijg。
find . -maxdepth 3 -type f \( -iname 'copying*' -o -iname 'license*' -o -iname 'notice*' \
  -o -iname 'copyright*' -o -path '*/LICENSES/*' -o -name 'PATENTS' -o -name 'README.ijg' \
  -o -name 'FTL.TXT' \) -exec cp --parents -t "$inputs/licenses" {} +
# 容器用 root 构建，部分 Rust 源文件原始权限为 0640。宿主的归档步骤用普通用户。
chmod -R a+rX "$inputs"
