#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# selftest_script.sh —— rfs_admin script（写命令顺序执行引擎）验收
#
# 覆盖 Docs/rfs_admin/02_script_draft.md §12 全部验收项：
#   1. 写命令白名单（预解析）：读命令/未定义命令 → 退出 2，原镜像逐字节不变；
#   2. 成功执行：退出 0，外部 audit PASS，文件树/内容与预期一致；
#   3. fail-fast：第 N 行失败 → 退出 1，后续未执行，结果含 line/cmd/argv/rc；
#   4. 失败后重建路径：mkfs -f → 重新灌入 → audit PASS；
#   5. SIGINT：长命令中途中断 → 退出 1、interrupted/partial=true，可重建；
#   6. shebang：v1 接受，v2/乱写 → 退出 2；
#   7. JSONL 纯净：stdout 每行可解析，命令输出只在 stderr；
#   8. 规模压测：10,000 条写命令一次挂载执行完，audit PASS；
#   9. rm --batch 不带 --fail-fast → 预解析退出 2；
#  10. 无回滚产物：目录里不出现 .shadow/临时镜像；
#  11. 本脚本入库，纳入里程碑出口。
#
# 用法：
#   tools/rfs_admin/selftest_script.sh <build_dir>
#   例：tools/rfs_admin/selftest_script.sh build_v20
#
set -euo pipefail

BUILD=${1:?用法: $0 <build_dir>（如 build_v20，需已构建 rfs_admin + mkfs.ravenfs）}
BUILD=$(cd "$BUILD" && pwd)
A="$BUILD/tools/rfs_admin/rfs_admin"
MKFS="$BUILD/mkfs/mkfs.ravenfs"
[ -x "$A" ]    || { echo "找不到 $A" >&2; exit 2; }
[ -x "$MKFS" ] || { echo "找不到 $MKFS" >&2; exit 2; }

TMP=$(mktemp -d /tmp/rfs_script_selftest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

SRC="$TMP/src"
IMG="$TMP/img.rfs"
PLAN="$TMP/plan.rfs"
OUT="$TMP/out.jsonl"
ERR="$TMP/err.log"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  [PASS] $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "  [FAIL] $*"; }
check(){ if eval "$1"; then ok "$2"; else bad "$2"; fi; }

mkimg() {
    local img=$1 size=${2:-256M}
    rm -f "$img"
    truncate -s "$size" "$img"
    "$MKFS" -f "$img" >/dev/null
}

audit_clean() { "$A" "$1" audit 2>&1 | grep -q 'VERDICT: PASS'; }

# stdout 每行必须是合法 JSON 对象（JSONL 纯净性）
jsonl_pure() {
    python3 - "$1" <<'PY'
import json, sys
for ln, line in enumerate(open(sys.argv[1], encoding='utf-8'), 1):
    line = line.strip()
    if not line:
        raise SystemExit(f"line {ln}: empty line")
    try:
        obj = json.loads(line)
    except Exception as e:
        raise SystemExit(f"line {ln}: not JSON: {e}: {line!r}")
    if obj.get("v") != 1 or "type" not in obj:
        raise SystemExit(f"line {ln}: missing v/type")
PY
}

echo "── 造夹具 ──"
mkdir -p "$SRC/sub"
printf 'hello ravenfs\n' > "$SRC/a.txt"
head -c 8192 /dev/urandom > "$SRC/b.bin"
printf 'nested\n' > "$SRC/sub/c.txt"
echo "  src/{a.txt,b.bin,sub/c.txt}"

# ════════════════════════════════════════════════════════════════════
echo "══ 1. 写命令白名单（预解析，零写入）══"
mkimg "$IMG"
sum_before=$(sha256sum "$IMG" | awk '{print $1}')
for c in ls stat df info tree find hash get cpout cat audit vmcore pwrite append zero serve script --help; do
    printf '%s /\n' "$c" > "$PLAN"
    set +e
    "$A" "$IMG" script "$PLAN" >"$OUT" 2>"$ERR"
    rc=$?
    set -e
    if [ "$rc" -ne 2 ]; then bad "禁止命令 '$c' 未返回 2（实际 $rc）"; continue; fi
    if ! grep -q '"type":"fatal"' "$OUT"; then bad "禁止命令 '$c' 未输出 fatal"; continue; fi
    ok "拒绝命令 '$c'（退出 2 + fatal）"
done
sum_after=$(sha256sum "$IMG" | awk '{print $1}')
check '[ "$sum_before" = "$sum_after" ]' "白名单拒绝后镜像逐字节不变"
check 'audit_clean "$IMG"' "拒绝路径未写入，audit PASS"

echo "══ 2. 成功执行 + 内容一致 ══"
cat > "$PLAN" <<'EOF'
#!rfs-script v1
# 整行注释
mkdir -p /x/y
put src/a.txt /x/y/a.txt
put src/b.bin /x/y/b.bin --force
truncate /x/y/a.txt 100
chmod 600 /x/y/a.txt
chown 12:34 /x/y/a.txt
rm /x/y/b.bin
cpin src/sub /imp
mkdir "/sp ace"
put src/a.txt "/sp ace/f #1.txt"
put src/a.txt '/literal $HOME *?[x].txt'
EOF
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>"$ERR"
rc=$?
set -e
check '[ $rc -eq 0 ]' "合法脚本退出 0（实际 $rc）"
check 'jsonl_pure "$OUT"' "stdout 每行合法 JSON"
check '[ $(grep -c "\"type\":\"result\"" "$OUT") -eq 11 ]' "11 条 result（含引号/空格/#/字面路径）"
check 'grep -q "\"type\":\"summary\",\"total\":11,\"ok\":11,\"failed\":0" "$OUT"' "summary total=11 ok=11 failed=0"
check '! grep -q "mkdir: created" "$OUT"' "命令 stdout 输出未混入协议 stdout"
check 'grep -q "mkdir: created" "$ERR"' "命令的人类输出落在 stderr"
check 'audit_clean "$IMG"' "执行后 audit PASS"
check '"$A" "$IMG" ls "/sp ace" 2>/dev/null | grep -q "f #1.txt"' "含空格/# 的路径写入正确"
check '"$A" "$IMG" ls / 2>/dev/null | grep -qF "literal \$HOME *?[x].txt"' "零展开：\$HOME/*?[] 按字面"

# 内容校验：get 回来与 host 逐字节一致
set +e
"$A" "$IMG" get /imp/c.txt "$TMP/c.out" >/dev/null 2>&1
rc=$?
set -e
check '[ $rc -eq 0 ] && cmp -s "$SRC/sub/c.txt" "$TMP/c.out"' "cpin 内容逐字节一致"
set +e
"$A" "$IMG" get "/sp ace/f #1.txt" "$TMP/f.out" >/dev/null 2>&1
set -e
check 'cmp -s "$SRC/a.txt" "$TMP/f.out"' "put 内容逐字节一致"
trunc=$("$A" "$IMG" stat /x/y/a.txt 2>/dev/null | grep -oE 'size[^0-9]*[0-9]+' | grep -oE '[0-9]+$' || true)
check '[ "$trunc" = "100" ]' "truncate 扩展为 100B 稀疏零（实际 ${trunc:-?}）"

echo "══ 3. fail-fast ══"
cat > "$PLAN" <<'EOF'
mkdir /before
put /definitely/not/here.bin /after1
mkdir /after2
put src/a.txt /after3.txt
EOF
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>"$ERR"
rc=$?
set -e
check '[ $rc -eq 1 ]' "第 2 行失败 → 退出 1（实际 $rc）"
check '[ $(grep -c "\"type\":\"result\"" "$OUT") -eq 2 ]' "只执行前 2 条（失败后不再执行）"
check 'grep -q "\"line\":2,\"cmd\":\"put\",\"argv\":\[\"/definitely/not/here.bin\",\"/after1\"\]" "$OUT"' "失败 result 含正确 line/cmd/argv"
check 'grep -q "\"ok\":false,\"rc\":2,\"rc_name\"" "$OUT"' "失败 result 含 rc/rc_name"
check 'grep -q "\"stopped_at_line\":2" "$OUT" && grep -q "\"partial\":true" "$OUT"' "summary stopped_at_line=2 / partial=true"
check '"$A" "$IMG" stat /before >/dev/null 2>&1' "失败前已成功命令保留（无回滚）"
check '! "$A" "$IMG" stat /after2 >/dev/null 2>&1' "失败后命令未执行"
check '! "$A" "$IMG" stat /after3.txt >/dev/null 2>&1' "失败后命令未执行（末尾）"

echo "══ 4. 失败后重建闭环 ══"
"$A" "$IMG" audit >/dev/null 2>&1 || true     # 失败镜像允许 audit 不净
mkimg "$IMG"
"$A" "$IMG" cpin "$SRC" /fixture >/dev/null 2>&1
check 'audit_clean "$IMG"' "mkfs -f → 重新灌入 → audit PASS"

echo "══ 5. SIGINT 优雅中断 ══"
mkimg "$IMG" 1G
# 512 MiB 的 put 足够长，确保 SIGINT 落在长命令内部的块边界
truncate -s 512M "$TMP/big.bin"
{
    echo "#!rfs-script v1"
    echo "mkdir -p /slow"
    echo "put big.bin /slow/big.bin"
    for i in $(seq 1 200); do echo "mkdir /after$i"; done
} > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>"$ERR" &
pid=$!
sleep 0.1
kill -INT "$pid" 2>/dev/null
wait "$pid"
rc=$?
set -e
check '[ $rc -eq 1 ]' "SIGINT → 退出 1（实际 $rc）"
check 'grep -q "\"interrupted\":true" "$OUT"' "summary interrupted=true"
check 'grep -q "\"partial\":true" "$OUT"' "summary partial=true"
check 'grep -q "\"stopped_at_line\":3" "$OUT"' "中断位置 stopped_at_line=3"
check 'grep -q "\"kind\":\"interrupt\"" "$OUT"' "失败 result kind=interrupt"
check 'audit_clean "$IMG"' "中断后正常提交，audit PASS（无泄漏）"
mkimg "$IMG"
"$A" "$IMG" cpin "$SRC" /fixture >/dev/null 2>&1
check 'audit_clean "$IMG"' "中断后 mkfs -f 重建可用"

echo "══ 6. shebang ══"
printf '#!rfs-script v1\nmkdir /v1ok\n' > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
rc=$?
set -e
check '[ $rc -eq 0 ]' "v1 shebang 接受（退出 $rc）"
for h in '#!rfs-script v2' '#!/bin/bash' '#!rfs-script' '#!rfs-script v1 '; do
    printf '%s\nmkdir /nope\n' "$h" > "$PLAN"
    set +e
    "$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
    rc=$?
    set -e
    check '[ $rc -eq 2 ]' "拒绝 shebang '$h'（退出 2）"
done
printf 'mkdir /noshebang\n' > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
rc=$?
set -e
check '[ $rc -eq 0 ]' "无 shebang 按 v1 处理（退出 $rc）"

echo "══ 7. 词法/CLI 边界 ══"
printf 'mkdir /crlf\r\n' > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
rc=$?
set -e
check '[ $rc -eq 0 ]' "CRLF 行尾兼容（退出 $rc）"
: > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
rc=$?
set -e
check '[ $rc -eq 0 ]' "空脚本退出 0"
check 'grep -q "\"total\":0" "$OUT" && [ $(wc -l < "$OUT") -eq 1 ]' "空脚本只发一条 summary"
set +e
"$A" --readonly "$IMG" script <(printf 'mkdir /x\n') >"$OUT" 2>"$ERR"
rc=$?
set -e
check '[ $rc -eq 2 ]' "--readonly + script 拒绝（退出 2）"
for bad in 'rm --batch list.txt /x' 'rm --stdin /x' 'put a.txt /a --uid=3' 'mkdir /a --json' "mkdir 'oops" 'mkdir "oops' 'mkdir a\'; do
    printf '%s\n' "$bad" > "$PLAN"
    set +e
    "$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
    rc=$?
    set -e
    check '[ $rc -eq 2 ]' "预解析拒绝: $bad"
done
printf 'mkdir a\0b\n' > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
rc=$?
set -e
check '[ $rc -eq 2 ]' "NUL 字节 → 退出 2"

echo "══ 8. 规模压测：10,000 条写命令 / 一次挂载 ══"
mkimg "$IMG" 1G
head -c 64 /dev/urandom > "$TMP/tiny.bin"
{
    echo '#!rfs-script v1'
    echo 'mkdir -p /scale'
    for d in $(seq 0 99); do
        echo "mkdir /scale/d$d"
        for i in $(seq 0 99); do echo "put tiny.bin /scale/d$d/f$i"; done
    done
} > "$PLAN"
ntok=$(grep -c '^put ' "$PLAN")
check '[ "$ntok" -eq 10000 ]' "脚本含 10,000 条 put（实际 $ntok）"
t0=$(date +%s%N)
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>"$ERR"
rc=$?
set -e
t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))
check '[ $rc -eq 0 ]' "10,000 条执行完成（退出 $rc）"
check 'grep -q "\"total\":10101,\"ok\":10101,\"failed\":0" "$OUT"' "summary total=ok=10101"
check '[ $(grep -c "\"type\":\"begin\"" "$OUT") -eq 1 ]' "begin 仅一条（一次挂载）"
check 'audit_clean "$IMG"' "10,000 条后 audit PASS"
nfiles=$("$A" "$IMG" find /scale | grep -c '/f[0-9]*$' || true)
check '[ "$nfiles" -eq 10000 ]' "盘上 10,000 个文件（实际 $nfiles）"
echo "  压测：10,000 put + 101 mkdir 一次挂载耗时 ${elapsed_ms} ms"

echo "══ 9. 脚本内 rm --batch（必须带 --fail-fast）══"
mkimg "$IMG" 512M
mkdir -p "$TMP/fixture/d0" "$TMP/fixture/d1"
for i in $(seq 1 100); do : > "$TMP/fixture/d0/f$i"; : > "$TMP/fixture/d1/f$i"; done
"$A" "$IMG" cpin "$TMP/fixture" /dirty >/dev/null 2>&1
"$A" "$IMG" find /dirty > "$TMP/list.txt"
sed -i '1i /dirty' "$TMP/list.txt"
{
    echo '#!rfs-script v1'
    echo "rm -r --batch $TMP/list.txt --fail-fast --progress 0"
} > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>"$ERR"
rc=$?
set -e
check '[ $rc -eq 0 ]' "rm --batch + --fail-fast 在脚本内成功（退出 $rc）"
check 'audit_clean "$IMG"' "批量删除后 audit PASS"
check '! "$A" "$IMG" stat /dirty >/dev/null 2>&1' "/dirty 已整棵删除"
# 清单含不存在条目 → 脚本 fail-fast 停在 rm 这一条
mkimg "$IMG" 512M
printf '/definitely-gone\n' > "$TMP/list.txt"
{
    echo '#!rfs-script v1'
    echo "rm -r --batch $TMP/list.txt --fail-fast --progress 0"
    echo "mkdir /should-not-run"
} > "$PLAN"
set +e
"$A" "$IMG" script "$PLAN" >"$OUT" 2>/dev/null
rc=$?
set -e
check '[ $rc -eq 1 ]' "批量条目失败 → 脚本退出 1（实际 $rc）"
check 'grep -q "\"stopped_at_line\":2" "$OUT"' "停在 rm 所在行"
check '! "$A" "$IMG" stat /should-not-run >/dev/null 2>&1' "后续命令未执行"

echo "══ 10. 无回滚产物 ══"
artifacts=$(find "$TMP" -maxdepth 1 \( -name '*.shadow*' -o -name '*.tmp' -o -name '*.rollback*' \) | wc -l)
check '[ "$artifacts" -eq 0 ]' "目录无 .shadow/临时镜像/回滚产物"

echo
echo "════════════════════════════════════════"
echo " SUMMARY: $PASS passed, $FAIL failed"
echo "════════════════════════════════════════"
[ "$FAIL" -eq 0 ]
