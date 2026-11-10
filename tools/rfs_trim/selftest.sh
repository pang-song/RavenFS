#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════
# rfs_trim 自测（不联网、不 sudo、只碰 $TMP 临时目录）
#
# 覆盖：
#   1) --selftest-plan   纯函数（位图 → granularity 对齐段列表）离线单测
#   2) 合成 v2.0 镜像     16MiB 全分配 + 合法 SB(CRC) + 已知空闲游程 [1000,3000)：
#                       dry-run 只报告（字节纹丝不动）→ --apply 真打洞
#                       （st_blocks 精确下降、SB/占用区/位图字节不变、空闲区读回全 0）
#                       → 再 --apply 幂等
#   3) 拒跑              SB version/crc 坏、位图自述段非全 1 → exit 1 且不打洞
#   4) 真实 mkfs 镜像     mkfs --v2.0 → dry-run/--apply → 独立 audit 仍 PASS
#   5) 边角              用法 exit 2 / --help exit 0 / 非 RavenFS 魔数 exit 1
# 用法：./selftest.sh   （或 make check）
# ═══════════════════════════════════════════════════════════════════════
set -u
cd "$(dirname "$0")"

PASS=0; FAIL=0
ok() { printf 'ok    %s\n' "$*"; PASS=$((PASS + 1)); }
ng() { printf 'FAIL  %s\n' "$*"; FAIL=$((FAIL + 1)); }
expect_eq() { # desc got want
    if [ "$2" = "$3" ]; then ok "$1 → $2"; else ng "$1: got='$2' want='$3'"; fi
}
expect_grep() { # desc pattern file
    if grep -Eq "$2" "$3"; then ok "$1"; else ng "$1（$2 未命中 $3）"; fi
}

# ── 0. 构建（-Wall -Wextra，0 error 0 warn）──
MAKE_OUT=$(make 2>&1) || { echo "$MAKE_OUT"; ng "make 构建"; exit 1; }
if echo "$MAKE_OUT" | grep -qiE 'warning|error'; then
    echo "$MAKE_OUT"; ng "make 应 0 error 0 warn"
else
    ok "make 构建（0 error 0 warn）"
fi

# ── 1. 纯函数单测 ──
if ./rfs_trim --selftest-plan > /tmp/rfs_trim_plan.$$ 2>&1; then
    ok "--selftest-plan 纯函数 5 例全过"
else
    cat /tmp/rfs_trim_plan.$$; ng "--selftest-plan"
fi
rm -f /tmp/rfs_trim_plan.$$

command -v python3 >/dev/null 2>&1 || { echo "selftest: 需要 python3 构造测试镜像"; exit 1; }

TMP=$(mktemp -d "${RFS_TRIM_TESTDIR:-/tmp}/rfs_trim_selftest.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

# ── 合成镜像几何（v2.0：只有 block 位图尾部）──
#   world_base_lba=1、total_blocks=4095 → world 占满 16MiB-4K
#   bitmap_blocks = ⌈4095/32768⌉ = 1 → block 位图 = [4094,4095)
#   空闲游程 = FS_block [1000,3000) → 逻辑空闲 2000 块 = 8192000 B
export TOT=4095 WBL=1 FREE_LO=1000 FREE_HI=3000
EXP_FREE=$(( (FREE_HI - FREE_LO) * 4096 ))     # 8192000
EXP_FS=$(( TOT * 4096 ))                       # 16773120
EXP_BLOCKS=$(( 16 * 1024 * 1024 / 512 ))       # 32768（512B 记账单位）

cat > "$TMP/rfstest.py" <<'PYEOF'
import os, struct, sys, zlib

TOT   = int(os.environ["TOT"])
WBL   = int(os.environ["WBL"])
FLO   = int(os.environ["FREE_LO"])
FHI   = int(os.environ["FREE_HI"])
FSZ   = 16 * 1024 * 1024
WORLD = WBL * 4096
PAT   = bytes(((i * 7 + 13) & 0xFF) for i in range(4096))

MAGIC0     = 0x0053464E45564152      # "RAVENFS\0" 小端
VERSION    = 0                       # RAVENFS_VERSION（v2.0）
OFF_VERSION  = 32
OFF_WBL      = 40
OFF_TOTAL    = 48
OFF_CRC      = 152
INACTIVE     = (1 << 64) - 1         # RFS_IDP_CTL_INACTIVE / RFS_ND_FR_CTL_INACTIVE

def geometry():
    bb = (TOT + 32767) // 32768
    return TOT - bb, bb              # bitmap_start, bitmap_blocks

def make_sb(mode="ok"):
    sb = bytearray(4096)
    struct.pack_into("<Q", sb, 0,  MAGIC0)
    struct.pack_into("<Q", sb, 8,  0x1111111111111111)
    struct.pack_into("<Q", sb, 16, 0x2222222222222222)
    struct.pack_into("<Q", sb, 24, 0x3333333333333333)
    ver = 3 if mode == "badver" else VERSION
    struct.pack_into("<I", sb, OFF_VERSION, ver)
    struct.pack_into("<Q", sb, OFF_WBL,   WBL)
    struct.pack_into("<Q", sb, OFF_TOTAL, TOT)
    struct.pack_into("<Q", sb, 56, INACTIVE)     # inode_data_ctl（空态）
    struct.pack_into("<Q", sb, 64, 0)            # pieces
    struct.pack_into("<Q", sb, 72, INACTIVE)     # fr_ctl
    struct.pack_into("<Q", sb, 80, 0)            # fr_count
    sb[88:104] = bytes(range(16))                # uuid
    sb[104:152] = b"rfs_trim_selftest".ljust(48, b"\0")
    crc = zlib.crc32(bytes(sb)) & 0xFFFFFFFF
    struct.pack_into("<I", sb, OFF_CRC, crc)
    if mode == "badcrc":
        sb[200] ^= 0xFF                          # 改 payload，crc 失配
    return bytes(sb)

def make_bm(mode="ok"):
    bm = bytearray(b"\xff" * 4096)               # LSB-first，同 mkfs/god
    for b in range(FLO, FHI):
        bm[b // 8] &= ~(1 << (b % 8))
    if mode == "badtail":
        bitmap_start, _ = geometry()
        bm[bitmap_start // 8] &= ~(1 << (bitmap_start % 8))   # 自述段挖 0
    return bytes(bm)

def gen(img, mode="ok"):
    bitmap_start, _ = geometry()
    with open(img, "wb") as f:
        f.truncate(FSZ)
        for _ in range(FSZ // 4096):
            f.write(PAT)                         # 全盘占满（st_blocks = 满）
        f.seek(0); f.write(make_sb(mode))
        f.seek(WORLD + bitmap_start * 4096); f.write(make_bm(mode))
        f.flush(); os.fsync(f.fileno())

def verify(img, phase):                          # pre（未打洞）| post（已打洞）
    bitmap_start, _ = geometry()
    bm_off = WORLD + bitmap_start * 4096
    free_lo = WORLD + FLO * 4096
    free_len = (FHI - FLO) * 4096
    with open(img, "rb") as f:
        raw = f.read()
    bad = []
    if len(raw) != FSZ:                       bad.append("文件尺寸被改")
    if raw[0:4096] != make_sb():              bad.append("SB 字节被改")
    if raw[WORLD:free_lo] != PAT * FLO:       bad.append("占用头区 [0,1000) 字节被改")
    tail_lo = WORLD + FHI * 4096
    if raw[tail_lo:bm_off] != PAT * (bitmap_start - FHI):
                                              bad.append("占用尾区 [3000,4094) 字节被改")
    if raw[bm_off:bm_off + 4096] != make_bm(): bad.append("block 位图被改")
    if phase == "post":
        if raw[free_lo:free_lo + free_len] != b"\0" * free_len:
            bad.append("空闲区打洞后非全 0")
    elif phase == "pre":
        if raw[free_lo:free_lo + free_len] != PAT * (FHI - FLO):
            bad.append("打洞前空闲区已变")
    if bad:
        print("verify(%s) BAD: %s" % (phase, "; ".join(bad))); return 1
    print("verify(%s) ok" % phase); return 0

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "gen":     gen(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "ok")
    elif cmd == "verify": sys.exit(verify(sys.argv[2], sys.argv[3]))
    else: sys.exit("unknown")
PYEOF

gen()  { python3 "$TMP/rfstest.py" gen "$1" "${2:-ok}"; }
vfy()  { python3 "$TMP/rfstest.py" verify "$1" "$2"; }
sblk() { stat -c %b "$1"; }

# ── 2. 合成镜像：合法 SB + 已知空闲游程 ──
IMG="$TMP/fake.img"
gen "$IMG"
expect_eq "合成镜像 st_blocks（全分配）" "$(sblk "$IMG")" "$EXP_BLOCKS"
vfy "$IMG" pre || ng "构造后字节自检"

MD5_PRE=$(md5sum "$IMG" | awk '{print $1}')
if ./rfs_trim "$IMG" > "$TMP/dry.log" 2>&1; then ok "dry-run exit 0"; else ng "dry-run exit"; cat "$TMP/dry.log"; fi
expect_grep "dry-run FS 覆盖字节"      "FS 覆盖字节 *: $EXP_FS"                "$TMP/dry.log"
expect_grep "dry-run 逻辑空闲字节"     "逻辑空闲字节 *: $EXP_FREE \(2000 blocks\)" "$TMP/dry.log"
expect_grep "dry-run 对齐后可裁字节"   "对齐后可裁字节 *: $EXP_FREE"            "$TMP/dry.log"
expect_grep "dry-run 段数 1→1"         "段数 *: 原始 1 → 对齐后 1"              "$TMP/dry.log"
expect_eq   "dry-run 不动 st_blocks"   "$(sblk "$IMG")" "$EXP_BLOCKS"
expect_eq   "dry-run 不动镜像字节"     "$(md5sum "$IMG" | awk '{print $1}')" "$MD5_PRE"

# ── 3. --apply：真打洞 ──
if ./rfs_trim "$IMG" --apply > "$TMP/apply.log" 2>&1; then ok "apply exit 0"; else ng "apply exit"; cat "$TMP/apply.log"; fi
expect_grep "apply 裁掉 $EXP_FREE B"   "apply: 裁掉 $EXP_FREE B / 1 段 / 失败 0 批" "$TMP/apply.log"
EXP_AFTER=$(( EXP_BLOCKS - EXP_FREE / 512 ))
expect_eq   "apply st_blocks 精确下降" "$(sblk "$IMG")" "$EXP_AFTER"
vfy "$IMG" post || ng "打洞后字节自检（SB/占用区/位图不变、空闲区全 0）"

# ── 4. 幂等 ──
if ./rfs_trim "$IMG" --apply > "$TMP/apply2.log" 2>&1; then ok "二次 apply exit 0"; else ng "二次 apply exit"; fi
expect_eq "二次 apply st_blocks 不变" "$(sblk "$IMG")" "$EXP_AFTER"

# ── 5. 拒跑：位图自述段非全 1 ──
BAD="$TMP/badtail.img"
gen "$BAD" badtail
BAD_BLK=$(sblk "$BAD")
if ./rfs_trim "$BAD" --apply > "$TMP/badtail.log" 2>&1; then
    ng "自述段非全 1 应拒跑"
else
    expect_eq "自述段非全 1 → exit 1" "$?" "1"
fi
expect_grep "拒跑原因" "自述段 .* 非全 1" "$TMP/badtail.log"
expect_eq   "拒跑不动 st_blocks" "$(sblk "$BAD")" "$BAD_BLK"

# ── 6. 拒跑：version / crc ──
BADV="$TMP/badver.img"; gen "$BADV" badver
./rfs_trim "$BADV" > "$TMP/badver.log" 2>&1; expect_eq "version=3 → exit 1" "$?" "1"
expect_grep "version 诊断" "不是 v2.0" "$TMP/badver.log"
BADC="$TMP/badcrc.img"; gen "$BADC" badcrc
./rfs_trim "$BADC" > "$TMP/badcrc.log" 2>&1; expect_eq "crc 坏 → exit 1" "$?" "1"
expect_grep "crc 诊断" "crc32 .*实测" "$TMP/badcrc.log"

# ── 7. 边角：用法 / 魔数 ──
./rfs_trim > /dev/null 2>&1;                 expect_eq "无参数 exit 2" "$?" "2"
./rfs_trim --help > /dev/null 2>&1;          expect_eq "--help exit 0"  "$?" "0"
head -c 65536 /dev/urandom > "$TMP/notrfs.img"
./rfs_trim "$TMP/notrfs.img" > /dev/null 2>&1; expect_eq "非 RavenFS 魔数 exit 1" "$?" "1"

# ── 8. 真实 mkfs --v2.0 镜像：dry-run/apply 后独立 audit 仍 PASS ──
ROOT=../..
MKFS="$ROOT/build_v20/mkfs/mkfs.ravenfs"
AUDIT="$ROOT/build_v20/audit/audit"
if [ -x "$MKFS" ] && [ -x "$AUDIT" ]; then
    REAL="$TMP/real.img"
    truncate -s 64M "$REAL"
    if "$MKFS" --v2.0 -f "$REAL" > /dev/null 2>&1; then
        ok "mkfs --v2.0 造 64MiB 真镜像"
        RB=$(sblk "$REAL")
        if ./rfs_trim "$REAL" > "$TMP/real_dry.log" 2>&1; then ok "真镜像 dry-run exit 0"; else ng "真镜像 dry-run"; cat "$TMP/real_dry.log"; fi
        expect_eq "真镜像 dry-run 不动 st_blocks" "$(sblk "$REAL")" "$RB"
        if ./rfs_trim "$REAL" --apply > "$TMP/real_apply.log" 2>&1; then ok "真镜像 apply exit 0"; else ng "真镜像 apply"; cat "$TMP/real_apply.log"; fi
        if "$AUDIT" "$REAL" > "$TMP/real_audit.log" 2>&1; then ok "裁剪后独立 audit PASS"; else ng "裁剪后 audit 失败"; tail -5 "$TMP/real_audit.log"; fi
        expect_grep "audit 结论" "VERDICT\] PASS" "$TMP/real_audit.log"
    else
        ng "mkfs --v2.0 造镜像失败"
    fi
else
    printf 'skip  真实 mkfs/audit 镜像 E2E（未找到 %s）\n' "$MKFS"
fi

printf '\n══════ rfs_trim selftest: PASS %d, FAIL %d ══════\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
