#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# selftest_batch_rm.sh —— D1「批量/递归删除」验收（rfs_admin rm --batch/--stdin）
#
# 覆盖（对应 Docs/ravenfs/trimmed_dirty_volume_defects_draft.md §2.4）：
#   1. 批量删除结果与逐条删除逐 inode 等价（ls -lR / df / audit 逐字节一致）；
#   2. 父目录先删 → 后续子路径按 NOT_FOUND 静默跳过，退出码 0；
#      递归删除整棵树后 audit 全净；
#   3. 失败策略：默认 continue（退出 1）、--fail-fast（退出 1 且不继续）、
#      目录不加 -r → 该条失败、用法错误 → 退出 2；
#   4. Ctrl-C：批量删除中途 SIGINT → 优雅退出并正常提交，
#      重挂载 audit 无新增 bad（无泄漏块/inode）。
#
# 用法：
#   tools/rfs_admin/selftest_batch_rm.sh <build_dir>
#   例：tools/rfs_admin/selftest_batch_rm.sh build_v20
#
set -euo pipefail

BUILD=${1:?用法: $0 <build_dir>（如 build_v20，需已构建 rfs_admin + mkfs.ravenfs）}
BUILD=$(cd "$BUILD" && pwd)
A="$BUILD/tools/rfs_admin/rfs_admin"
MKFS="$BUILD/mkfs/mkfs.ravenfs"
[ -x "$A" ]    || { echo "找不到 $A" >&2; exit 2; }
[ -x "$MKFS" ] || { echo "找不到 $MKFS" >&2; exit 2; }

TMP=$(mktemp -d /tmp/rfs_batch_rm.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

SRC="$TMP/src"
IMG_A="$TMP/a.img"
IMG_B="$TMP/b.img"
IMG_C="$TMP/c.img"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  [PASS] $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "  [FAIL] $*"; }
check(){ if eval "$1"; then ok "$2"; else bad "$2"; fi; }

mkimg() {
    local img=$1
    truncate -s 512M "$img"
    "$MKFS" -f "$img" >/dev/null
    "$A" "$img" cpin "$SRC" /dirty >/dev/null
}

audit_clean() {
    "$A" "$1" audit 2>&1 | grep -q 'VERDICT: PASS'
}

# ── 夹具：10 个目录 × 120 个 128 KiB 文件（=1200 文件，shred 足够慢到可中断）──
echo "── 造夹具 ──"
mkdir -p "$SRC"
for d in $(seq -w 0 9); do
    mkdir -p "$SRC/d$d"
    for i in $(seq -w 0 119); do
        head -c 131072 /dev/zero > "$SRC/d$d/f$i.bin"
    done
done
echo "  1200 × 128 KiB"

echo "── 挂载/灌入三份镜像 ──"
mkimg "$IMG_A"
mkimg "$IMG_B"
mkimg "$IMG_C"
check 'audit_clean "$IMG_A"' "灌入后 audit PASS (A)"
check 'audit_clean "$IMG_B"' "灌入后 audit PASS (B)"
check 'audit_clean "$IMG_C"' "灌入后 audit PASS (C)"

# ── 1. 批量 vs 逐条：逐 inode 等价 ──
echo "── 1. 批量 vs 逐条等价 ──"
"$A" "$IMG_A" find /dirty | grep -E '/f[0-9]+\.bin$' | sed -n '1,300p' > "$TMP/sample.txt"
[ "$(wc -l < "$TMP/sample.txt")" -eq 300 ] || { echo "取样失败" >&2; exit 1; }

"$A" "$IMG_A" rm --batch "$TMP/sample.txt" --progress 0 2>/dev/null
rc=$?
check '[ $rc -eq 0 ]' "批量删除 300 条退出 0（实际 $rc）"

while IFS= read -r p; do
    "$A" "$IMG_B" rm "$p" >/dev/null 2>&1
done < "$TMP/sample.txt"
check 'diff -q <("$A" "$IMG_A" ls -lR /dirty) <("$A" "$IMG_B" ls -lR /dirty) >/dev/null' \
      "两镜像目录树一致（ls -lR）"
check 'diff -q <("$A" "$IMG_A" df) <("$A" "$IMG_B" df) >/dev/null' \
      "两镜像空闲块一致（df）"
check 'diff -q <("$A" "$IMG_A" audit 2>&1) <("$A" "$IMG_B" audit 2>&1) >/dev/null' \
      "两镜像 audit 结果逐字节一致"

# ── 2. Ctrl-C 中途中断：优雅退出 + 正常提交 ──
echo "── 2. 批量中断（SIGINT）──"
# rest = 全部文件（sample 的前 300 已删，剩余 900）
"$A" "$IMG_A" find /dirty | grep -E '/f[0-9]+\.bin$' > "$TMP/rest.txt"

set +e
"$A" "$IMG_A" rm --batch "$TMP/rest.txt" --shred --progress 0 >/dev/null 2>"$TMP/int.err" &
pid=$!
sleep 0.005
kill -INT "$pid" 2>/dev/null
wait "$pid"
int_rc=$?
set -e
if grep -q '中断' "$TMP/int.err"; then
    ok "SIGINT 被捕获并优雅退出"
else
    bad "SIGINT 未命中中断窗口（批量跑完了）"
fi
check '[ $int_rc -eq 1 ]' "中断退出码 1（实际 $int_rc）"
check 'audit_clean "$IMG_A"' "中断 → 重挂载 audit PASS（无泄漏）"
left=$("$A" "$IMG_A" find /dirty | grep -cE '/f[0-9]+\.bin$' || true)
check '[ "$left" -gt 0 ]' "中断后仍有未删条目（实际剩 $left）"

# ── 3. 失败策略 ──
echo "── 3. 失败策略 / 用法 ──"
victim=$("$A" "$IMG_B" find /dirty | grep -E '/f[0-9]+\.bin$' | sed -n '1p')
printf '/dirty/definitely-gone\n%s\n' "$victim" > "$TMP/cont.txt"
set +e
"$A" "$IMG_B" rm --batch "$TMP/cont.txt" --progress 0 >/dev/null 2>&1
cont_rc=$?
set -e
check '[ $cont_rc -eq 1 ]' "默认 continue：有失败 → 退出 1（实际 $cont_rc）"
check '! "$A" "$IMG_B" stat "$victim" >/dev/null 2>&1' "默认 continue：后续条目仍被删除"

victim2=$("$A" "$IMG_B" find /dirty | grep -E '/f[0-9]+\.bin$' | sed -n '1p')
printf '/dirty/definitely-gone\n%s\n' "$victim2" > "$TMP/ff.txt"
set +e
"$A" "$IMG_B" rm --batch "$TMP/ff.txt" --fail-fast --progress 0 >/dev/null 2>&1
ff_rc=$?
set -e
check '[ $ff_rc -eq 1 ]' "--fail-fast：首个失败 → 退出 1（实际 $ff_rc）"
check '"$A" "$IMG_B" stat "$victim2" >/dev/null 2>&1' "--fail-fast：后续条目未被处理"

printf '/dirty\n' > "$TMP/dir.txt"
set +e
"$A" "$IMG_B" rm --batch "$TMP/dir.txt" --progress 0 >/dev/null 2>&1
dir_rc=$?
"$A" "$IMG_B" rm --batch "$TMP/dir.txt" /x >/dev/null 2>&1
usage_rc=$?
"$A" "$IMG_B" rm --stdin --batch "$TMP/dir.txt" >/dev/null 2>&1
mix_rc=$?
set -e
check '[ $dir_rc -eq 1 ]' "目录不加 -r：该条失败 → 退出 1（实际 $dir_rc）"
check '[ $usage_rc -eq 2 ]' "位置路径与 --batch 混用 → 退出 2（实际 $usage_rc）"
check '[ $mix_rc -eq 2 ]' "--batch 与 --stdin 混用 → 退出 2（实际 $mix_rc）"
check 'audit_clean "$IMG_B"' "失败路径后 audit PASS (B)"

# ── 4. 递归批量：父目录先删 → 子路径跳过 ──
echo "── 4. 递归批量（父先删）──"
{ echo /dirty; "$A" "$IMG_C" find /dirty; } > "$TMP/rec.txt"
set +e
"$A" "$IMG_C" rm -r --batch "$TMP/rec.txt" --progress 0 >/dev/null 2>"$TMP/rec.err"
rec_rc=$?
set -e
check '[ $rec_rc -eq 0 ]' "父目录先删 + 子路径跳过 → 退出 0（实际 $rec_rc）"
grep -q 'skipped=.*' "$TMP/rec.err" && ok "汇总含 skipped 计数" || bad "汇总缺 skipped 计数"
check 'audit_clean "$IMG_C"' "递归删空后 audit PASS (C)"
check '! "$A" "$IMG_C" ls /dirty >/dev/null 2>&1' "/dirty 已整棵删除"

echo
echo "════════════════════════════════════════"
echo " SUMMARY: $PASS passed, $FAIL failed"
echo "════════════════════════════════════════"
[ "$FAIL" -eq 0 ]
