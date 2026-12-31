#!/usr/bin/env bash
# 参数为 sharp-electron 临时检出和本次实验目录的绝对路径。只测试 emit 后的文件。
set -euo pipefail
ulimit -c 0
unset LD_LIBRARY_PATH NODE_PATH
export LC_ALL=C.UTF-8
src=$1
work=$2
probe=$(realpath "$(dirname "$0")/sharp-electron-probe.cjs")
cd "$work"
mkdir logs
out="$src/out/linux-arm64"
addon=sharp-linux-arm64-0.35.5.node
lib=libvips-cpp.so.8.18.7
(cd "$out" && sha256sum "$addon" "$lib") > logs/candidate.sha256
sha256sum "$out/$addon" "$out/$lib" stock/node_modules/@img/sharp-linux-arm64/lib/"$addon" \
  stock/node_modules/@img/sharp-libvips-linux-arm64/lib/"$lib" | tee logs/sha256.txt
for file in "$out/$addon" "$out/$lib"; do
  readelf -h "$file" | grep -E 'Machine: +AArch64$'
done
readelf -d "$out/$addon" | grep -F '(RPATH)' | grep -F "[\$ORIGIN]"
nm -D -j --undefined-only "$out/$addon" > logs/imports.txt
nm -D -j --defined-only "$out/$lib" > logs/exports.txt
if grep -E '^g_' logs/{imports,exports}.txt; then
  echo '仍有直接导入或导出的 GLib 符号' >&2
  exit 1
fi
jq -er '.symbols[].name | "vips_" + .' "$src/patches/wrapper-symbols.json" > logs/wrappers.txt
while read -r symbol; do
  grep -Fx "$symbol" logs/imports.txt
  grep -Fxq "$symbol" logs/exports.txt
done < logs/wrappers.txt

# 两组共用同一版 npm JS 和上游测试。补丁组移出原版 libvips，避免回退。
cp -R "$src/.work/sharp/test" stock/node_modules/sharp/
cp -a stock patched
mv patched/node_modules/@img/sharp-libvips-linux-arm64 original-libvips
cp "$out/$addon" "$out/$lib" patched/node_modules/@img/sharp-linux-arm64/lib/

failed=0
summary() {
  echo "$*" | tee -a logs/summary.md
}

summary "| 组别 | 测试 | 退出码 | GLib 诊断 | 结果 |"
summary "| --- | --- | --- | --- | --- |"
for group in stock patched; do
  export SHARP_MODULE_PATH="$work/$group/node_modules/sharp"
  log="logs/$group-unit.log"
  rc=0
  (cd "$SHARP_MODULE_PATH" && timeout -k 5s 8m node --test --test-reporter=tap \
    --test-concurrency=2 test/unit/*) > "$log" 2>&1 || rc=$?
  tail -12 "$log"
  # 编解码器不全时，sharp 连部分测试都不会注册。两边都绿仍要核对用例清单。
  sed -n 's/^[[:space:]]*# Subtest: //p' "$log" | sort > "logs/$group-cases.txt"
  counts=$(awk '/^# (tests|skipped) / {print $3}' "$log" | paste -sd /)
  result=PASS
  if (( rc != 0 )) || [[ ! -s logs/$group-cases.txt ]] || ! grep -Fxq '# fail 0' "$log"; then
    result=FAIL
  elif [[ $group == stock ]]; then
    grep -Fxq '# skipped 0' "$log" || result=FAIL
  elif ! diff -u logs/stock-cases.txt logs/patched-cases.txt ||
       ! grep -Fxq '# skipped 6' "$log" ||
       [[ $(grep -cE ' - text with .* # SKIP' "$log") != 6 ]]; then
    result=FAIL
  fi
  if [[ $result == FAIL ]]; then
    failed=1
  fi
  summary "| $group | Node 单测（总数/跳过 $counts） | $rc | — | $result |"

  for mode in repro pixel png jpeg webp tiff gif; do
    log="logs/$group-$mode.log"
    rc=0
    ELECTRON_RUN_AS_NODE=1 timeout -k 5s 45s electron/electron "$probe" "$group" "$mode" \
      "$src/test/electron-crash-repro.js" > "$log" 2>&1 || rc=$?
    issues=$(grep -Ec '(GLib|GObject).*(CRITICAL|ERROR|WARNING)' "$log" || true)
    result=PASS
    # 原版仅允许已进入用例后的 SIGSEGV 或 GLib 诊断，缺库、超时等仍判失败。
    if ! grep -q "^loaded $group $mode " "$log" || { (( rc == 0 )) && ! grep -q '^PASS:' "$log"; }; then
      result=FAIL
    elif [[ $group == stock ]] && (( rc == 139 || (rc == 0 && issues > 0) )); then
      result=复现
    elif (( rc != 0 || issues != 0 )); then
      result=FAIL
    fi
    if [[ $result == FAIL ]]; then
      failed=1
      tail -12 "$log"
    fi
    summary "| $group | Electron $mode | $rc | $issues | $result |"
  done
done

# SHARP_FORCE_GLOBAL_LIBVIPS 构建不暴露 Pango 版本，导致 text.js 跳过 6 项。
# 保留原始结果，仅补跑时从本次构建的清单读取版本，让这些用例真正执行。
rc=0
(cd patched/node_modules/sharp && timeout -k 5s 60s node --test-reporter=tap -e '
  const { pango } = require(process.argv[1]);
  if (!pango) throw Error("missing Pango");
  require("./").versions.pango = pango;
  require("./test/unit/text.js");
' "$src/dist/linux-arm64/versions.json") > logs/patched-text.log 2>&1 || rc=$?
tail -12 logs/patched-text.log
result=PASS
if (( rc != 0 )) || ! grep -Fxq '# pass 20' logs/patched-text.log; then
  result=FAIL
  failed=1
fi
summary "| patched | Node 文字补测 | $rc | — | $result |"
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  cat logs/summary.md >> "$GITHUB_STEP_SUMMARY"
fi
exit "$failed"
