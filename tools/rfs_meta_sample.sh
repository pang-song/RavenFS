#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# rfs_meta_sample.sh —— RavenFS 元数据写入「分量」取样器
#                       基线版本：ravenfs-dkms 0.2.7（计数三分账）
#                       兼容 0.2.6（BBDB + fr 惰性）；0.2.6 无 io_data_/io_zero_ 列
#
# 与 rfs_tbw.sh 的分工：
#   · rfs_tbw.sh   看「总量棋盘」：设备层 / 用户 / 元数据 / swap / 未归属，回答 TBW 是多少
#   · 本脚本       看「元数据内部构成」：每一轮到底是谁在涨，回答 优化空间在哪
#
# 为什么需要它（0.2.6 之后）：
#   · BBDB 把位图 checkpoint 从「整片全量」改成「按脏块写回」，放大倍数从
#     slices×片块数 降到每轮 1~N 块 —— 必须看 al_checkpoint_blocks/轮 才看得出效果
#   · fr 惰性写回后，空闲面不变时 al_idp_snap_write 应恒为 0 —— 必须看窗口 Δ，
#     而不是开机以来累计值
#   · 两者都会让「累计 io_write_bytes」失去意义：必须看逐窗口 Δ 与分量分解
#
# 计数器口径（真值源：include/linux/ravenfs.h + linux/super.c 两张名字表）：
#   io_write_bytes        纯元数据块写字节（mdata 行/位图/SB/dentry/xattr/压实），4K/次
#   io_data_write_bytes   文件数据块提交（buffered+mmap 写回 / DIO / 迁移物化）
#   io_zero_write_bytes   零填（direct 增长段 / 占位洞 / 尾块 / DIO 回滚）
#   三者互斥；0.2.7 起 io_write_* 不再含零填（0.2.6 及以前会混入）
#   md_node_wb / md_flush_wb   mdata 脏行写回，行 = 1~2 块（尾部 4K），按 ≤8K/行推算
#   al_checkpoint_blocks  位图 checkpoint 实际写块数（4K/块，BBDB 的核心观测量）
#   al_idp_snap_blocks    fr 快照写块数（4K/块，**未计入** io_write_bytes，需单列补回）
#   al_idp_compact_pieces 数据面压实片（8K/片，仅挂载期）
#   xa_block_store        xattr 块（4K/次）
#   op_write_bytes        用户 write() 载荷（不含 mmap 回写）
#
# 已知口径限制（写报告时必须带上）：
#   1. io_write_bytes 里含 iomap 零填 / 迁移物化（linux/iomap.c:93 rfs_store_block、
#      :113 ravenfs_dio_zero_run、:417 direct→extent 增长段整段零填），写的是**用户
#      数据块**。实测：新 inode 首次 1 MiB 级 write() 会附加约 256 块（1 MiB）零填，
#      表现为「元数据」突然多 1 MiB —— 这是数据零填，不是元数据，归因时先扣除
#   2. op_write_bytes 不含 mmap 脏页回写 → 该部分落在设备层差额（用 rfs_tbw.sh 看）
#   3. md_node_wb × 8192 是上界，实际行 nblk ∈ {1,2}
#
# 用法：
#   ./rfs_meta_sample.sh [选项] [挂载点]
#
#   -i, --interval SEC   采样间隔秒（默认 1，可 0.5）
#   -w, --window SEC     速率窗口秒（默认 60；0 = 用整个运行期）
#   -d, --duration SEC   运行多少秒后退出（默认 0 = 一直跑）
#       --csv            逐窗口 CSV（stdout），提示走 stderr
#       --all            CSV 额外附带全部计数器 Δ 列（161 个）
#       --keys "a,b,c"   自定义 CSV 列 / 表格观测键
#       --stats PATH     手动指定 stats 文件
#       --dev NAME       手动指定块设备（默认由挂载点推断；用于设备层差额）
#       --save FILE      启动时写一份基线快照，退出时再写 FILE.end（A/B 用）
#       --diff FILE      与快照比较一次即退出（看某段时间/某次负载的累计分量）
#       --top N          --diff 输出前 N 行（默认 24，0 = 全部）
#       --label TEXT     CSV 行首标签（区分负载阶段）
#   -h, --help
#
# 示例：
#   ./rfs_meta_sample.sh /mnt/huge_data                      # 实时看分量 Δ
#   ./rfs_meta_sample.sh -d 600 --csv /mnt/huge_data > meta.csv
#   ./rfs_meta_sample.sh -d 600 --csv --all /mnt/huge_data > meta_all.csv
#   ./rfs_meta_sample.sh --save /tmp/base.txt -d 300 /mnt/huge_data   # 跑负载并留前后快照
#   ./rfs_meta_sample.sh --diff /tmp/base.txt /mnt/huge_data          # 看这段增长的分量
#
# 常用实验流程（优化空间判定）：
#   A. 静默基线：`-d 120 --csv` → 期望 al_idp_snap_write/Δ=0（fr 惰性生效）、
#      al_checkpoint_blocks/轮 远小于 slices×片块数（BBDB 生效）
#   B. 纯数据负载：`-d 300 --csv` 期间只跑 dd（不增删 inode）→ 用户 Δ 大、元数据 Δ 小
#   C. 元数据负载：create/unlink/rename 风暴 → 看 md_node_wb / al_checkpoint_blocks / snap
#   D. 优化前后同负载：两次 --save/--diff，按「每 checkpoint 写块数」「元数据/用户比」比

set -euo pipefail
export LC_ALL=C

PROG=$(basename "$0")
INTERVAL=1
WINDOW=60
DURATION=0
STATS="${STATS:-}"
DEV="${DEV:-}"
CSV=0
ALL=0
KEYS=""
SAVE=""
DIFF=""
TOPN=24
LABEL=""
MNT=""

DEFAULT_KEYS="meta_bytes,user_bytes,data_bytes,zero_bytes,io_write_ops,io_write_bytes,io_data_write_bytes,io_zero_write_bytes,io_flush_ops,md_node_wb,md_flush_wb,md_flush_drop,al_checkpoint,al_checkpoint_blocks,al_checkpoint_fail,al_idp_snap_write,al_idp_snap_blocks,md_reap,md_reap_strong,op_write_iter"

usage() {
	awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
	exit "${1:-0}"
}

die() { echo "$PROG: $*" >&2; exit 1; }
note() { if [ "$CSV" -eq 1 ]; then echo "$*" >&2; else echo "$*"; fi; }
is_num() { awk -v x="${1:-}" 'BEGIN { exit !(x ~ /^[0-9]+(\.[0-9]+)?$/ && x + 0 > 0) }'; }

while [ $# -gt 0 ]; do
	case "$1" in
	-i|--interval)   INTERVAL="${2:-}"; shift 2 ;;
	-w|--window)     WINDOW="${2:-}"; shift 2 ;;
	-d|--duration)   DURATION="${2:-}"; shift 2 ;;
	--csv)           CSV=1; shift ;;
	--all)           ALL=1; shift ;;
	--keys)          KEYS="${2:-}"; shift 2 ;;
	--stats)         STATS="${2:-}"; shift 2 ;;
	--dev)           DEV="${2:-}"; shift 2 ;;
	--save)          SAVE="${2:-}"; shift 2 ;;
	--diff)          DIFF="${2:-}"; shift 2 ;;
	--top)           TOPN="${2:-}"; shift 2 ;;
	--label)         LABEL="${2:-}"; shift 2 ;;
	-h|--help)       usage 0 ;;
	-*)              die "未知选项 '$1'（-h 看用法）" ;;
	*)
		[ -z "$MNT" ] || die "只能指定一个挂载点"
		MNT="$1"; shift ;;
	esac
done

is_num "$INTERVAL" || die "--interval 必须是正数"
case "$WINDOW" in *[!0-9]*|"") die "--window 必须是非负整数" ;; esac
case "$DURATION" in *[!0-9]*|"") die "--duration 必须是非负整数" ;; esac
case "$TOPN" in *[!0-9]*|"") die "--top 必须是非负整数" ;; esac

[ -z "$MNT" ] && MNT=$(findmnt -t ravenfs -n -o TARGET 2>/dev/null | head -1 || true)
[ -n "$MNT" ] || die "未指定挂载点，且系统里没有 ravenfs 挂载"
[ -d "$MNT" ] || die "不是目录: $MNT"
MNT=$(realpath "$MNT")

# ── 定位 stats 与设备 ────────────────────────────────────────────────
resolve() {
	local src base mm s_id entries
	if [ -n "$STATS" ]; then
		[ -r "$STATS" ] || die "stats 不可读: $STATS"
		return 0
	fi
	if command -v findmnt >/dev/null 2>&1; then
		src=$(findmnt -n -o SOURCE --target "$MNT" 2>/dev/null | head -1 || true)
		if [ -n "$src" ]; then
			base=$(basename "$src")
			if [ -r "/proc/fs/ravenfs/$base/stats" ]; then
				STATS="/proc/fs/ravenfs/$base/stats"
				[ -n "$DEV" ] || DEV=$base
				return 0
			fi
		fi
	fi
	mm=$(awk -v target="$MNT" '
		{
			sep = 0
			for (i = 6; i <= NF; i++)
				if ($i == "-") { sep = i; break }
			if (!sep || $(sep + 1) != "ravenfs")
				next
			mp = $5
			if (target == mp || index(target, mp "/") == 1)
				print $3
		}' /proc/self/mountinfo | tail -1)
	if [ -n "${mm:-}" ]; then
		s_id=$(basename "$(readlink -f "/sys/dev/block/$mm" 2>/dev/null || true)")
		if [ -n "$s_id" ] && [ -r "/proc/fs/ravenfs/$s_id/stats" ]; then
			STATS="/proc/fs/ravenfs/$s_id/stats"
			[ -n "$DEV" ] || DEV=$s_id
			return 0
		fi
	fi
	entries=$(find /proc/fs/ravenfs -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
	if [ "$entries" -eq 1 ]; then
		s_id=$(basename "$(find /proc/fs/ravenfs -mindepth 1 -maxdepth 1 -type d)")
		STATS="/proc/fs/ravenfs/$s_id/stats"
		[ -r "$STATS" ] || die "stats 不可读: $STATS"
		return 0
	fi
	die "无法定位 /proc/fs/ravenfs/<s_id>/stats（可用 --stats 指定）"
}

resolve
DEV=${DEV##*/}

# ── 运行时环境（写进快照，判读时不能丢）──────────────────────────────
KO_VER=$(cat /sys/module/ravenfs/version 2>/dev/null || echo "?")
PARAMS=""
for p in ttl_seconds reap_ms wb_age_seconds bitmap_sync_seconds idle_squeeze_seconds; do
	v=$(cat "/sys/module/ravenfs/parameters/$p" 2>/dev/null || echo "?")
	PARAMS="${PARAMS:+$PARAMS,}$p=$v"
done
case "$KO_VER" in
0.2.7) ;;
0.2.6|0.2.5|0.2.[0-4])
	note "note: 运行模块 $KO_VER < 0.2.7 → 无 io_data_/io_zero_ 计数器（两列恒 0，元数据桶含零填）" ;;
*)	note "note: 模块版本 $KO_VER 未登记；按 0.2.7 三分账口径解释计数器" ;;
esac

# ── 快照 ────────────────────────────────────────────────────────────
# 格式：key<TAB>value；状态 gauge 加 state. 前缀；# 行为元数据
snapshot() {
	awk '
		/^# state/ { st = 1; next }
		/^#/       { next }
		st && NF == 2 { print "state." $1 "\t" $2; next }
		NF == 2 && $1 ~ /^[a-z]/ { print $1 "\t" $2 }
	' "$STATS" > "$1"
}

add_dev_sectors() {
	[ -n "$DEV" ] || return 0
	local s
	s=$(awk -v d="$DEV" '$3 == d { print $10; f = 1 } END { if (!f) print "NA" }' /proc/diskstats)
	[ "$s" = "NA" ] && return 0
	printf 'dev.sectors\t%s\n' "$s" >> "$1"
}

declare -A CUR PREV START BS BASE
snapread() {
	local -n _dst=$1
	_dst=()
	while IFS=$'\t' read -r k v; do
		_dst["$k"]=$v
	done < "$2"
}
val() { echo "${CUR[$1]:-0}"; }
dval() {
	local k=$1
	echo $(( ${CUR[$k]:-0} - ${PREV[$k]:-0} ))
}

# 计数器 → 每计数推算字节（0 = 非字节计数）
bpc() {
	case "$1" in
	io_write_bytes|io_read_bytes|op_write_bytes|op_read_bytes|\
	io_data_write_bytes|io_zero_write_bytes|\
	md_resident_add_bytes|md_resident_del_bytes|md_table_add_bytes|md_table_del_bytes) echo 1 ;;
	md_node_wb|md_flush_wb|al_idp_compact_pieces) echo 8192 ;;
	al_checkpoint_blocks|al_idp_snap_blocks|xa_block_store|nd_write) echo 4096 ;;
	*) echo 0 ;;
	esac
}

desc_of() {
	case "$1" in
	io_write_bytes)          echo "纯元数据块写（mdata/ckpt/SB/dentry/xattr/压实）" ;;
	io_data_write_bytes)     echo "文件数据块提交（buffered+mmap 写回 / DIO / 迁移物化）" ;;
	io_zero_write_bytes)     echo "零填（增长段/占位洞/尾块/DIO 回滚）" ;;
	io_write_ops)            echo "块写次数（4K/次）" ;;
	io_flush_ops)            echo "flush 屏障次数" ;;
	md_node_wb)              echo "mdata 脏行回写（≤8K/行）" ;;
	md_flush_wb)             echo "flush 定向回写行（≤8K/行）" ;;
	md_flush_drop)           echo "flush 丢弃行" ;;
	al_checkpoint)           echo "位图 checkpoint 轮数" ;;
	al_checkpoint_blocks)    echo "BBDB 实际写块（4K/块）" ;;
	al_checkpoint_fail)      echo "checkpoint 失败" ;;
	al_idp_snap_write)       echo "fr 快照次数（惰性后空闲期=0）" ;;
	al_idp_snap_blocks)      echo "fr 快照块（4K/块，未计入 io_write_bytes）" ;;
	al_idp_compact_pieces)   echo "数据面压实片（8K/片，仅挂载期）" ;;
	xa_block_store)          echo "xattr 块（4K/次）" ;;
	nd_write)                echo "名字数据面写调用" ;;
	md_reap)                 echo "mdata 回收行" ;;
	md_reap_strong)          echo "强淘汰回收行" ;;
	md_idle_squeeze)         echo "空闲强淘汰触发" ;;
	op_write_iter)           echo "用户 write() 调用次数" ;;
	op_write_bytes)          echo "用户 write() 载荷字节" ;;
	*)                       echo "" ;;
	esac
}

fmt_size() {
	local b=${1:-0} s="" i
	((b < 0)) && { b=$(( -b )); s="-"; }
	if   ((b >= 1099511627776)); then i=$(( b / 1099511627776 )); printf '%s%d.%02d T' "$s" "$i" $(( (b % 1099511627776) * 100 / 1099511627776 ))
	elif ((b >= 1073741824));    then i=$(( b / 1073741824 ));    printf '%s%d.%02d G' "$s" "$i" $(( (b % 1073741824) * 100 / 1073741824 ))
	elif ((b >= 1048576));       then i=$(( b / 1048576 ));       printf '%s%d.%02d M' "$s" "$i" $(( (b % 1048576) * 100 / 1048576 ))
	elif ((b >= 1024));          then i=$(( b / 1024 ));          printf '%s%d.%02d K' "$s" "$i" $(( (b % 1024) * 100 / 1024 ))
	else printf '%s%d B' "$s" "$b"
	fi
}
fmt_rate() { printf '%s/s' "$(fmt_size "${1:-0}")"; }
ratio() { if [ "${2:-0}" -gt 0 ]; then awk -v b="$1" -v c="$2" 'BEGIN{printf "%.2f", b/c}'; else echo "-"; fi; }

meta_delta() { # 元数据口径 = io_write_bytes + fr 快照块 × 4K
	echo $(( ${CUR[io_write_bytes]:-0} - ${PREV[io_write_bytes]:-0} \
		+ ( ${CUR[al_idp_snap_blocks]:-0} - ${PREV[al_idp_snap_blocks]:-0} ) * 4096 ))
}
user_delta() { echo $(( ${CUR[op_write_bytes]:-0} - ${PREV[op_write_bytes]:-0} )); }
data_delta() { echo $(( ${CUR[io_data_write_bytes]:-0} - ${PREV[io_data_write_bytes]:-0} )); }
zero_delta() { echo $(( ${CUR[io_zero_write_bytes]:-0} - ${PREV[io_zero_write_bytes]:-0} )); }

# ── --diff：与快照比较（一次性）───────────────────────────────────────
if [ -n "$DIFF" ]; then
	[ -r "$DIFF" ] || die "快照不可读: $DIFF"
	BS_EPOCH="" BS_STATS="" BS_MOUNT="" BS_VERSION="" BS_PARAMS=""
	while IFS= read -r line; do
		case "$line" in
		"#epoch="*)   BS_EPOCH=${line#\#epoch=} ;;
		"#stats="*)   BS_STATS=${line#\#stats=} ;;
		"#mount="*)   BS_MOUNT=${line#\#mount=} ;;
		"#version="*) BS_VERSION=${line#\#version=} ;;
		"#params="*)  BS_PARAMS=${line#\#params=} ;;
		esac
	done < "$DIFF"
	TMPC=$(mktemp) || die "mktemp 失败"
	trap 'rm -f "$TMPC"' EXIT
	snapshot "$TMPC"
	add_dev_sectors "$TMPC"
	snapread BASE "$DIFF"
	snapread CUR "$TMPC"

	NOW=$(date +%s)
	SPAN=$(( NOW - ${BS_EPOCH:-$NOW} ))
	[ "$SPAN" -lt 0 ] && SPAN=0

	io_d=$(( ${CUR[io_write_bytes]:-0} - ${BASE[io_write_bytes]:-0} ))
	snapb_d=$(( ${CUR[al_idp_snap_blocks]:-0} - ${BASE[al_idp_snap_blocks]:-0} ))
	meta_d=$(( io_d + snapb_d * 4096 ))
	user_d=$(( ${CUR[op_write_bytes]:-0} - ${BASE[op_write_bytes]:-0} ))
	ck_d=$(( ${CUR[al_checkpoint]:-0} - ${BASE[al_checkpoint]:-0} ))
	ckb_d=$(( ${CUR[al_checkpoint_blocks]:-0} - ${BASE[al_checkpoint_blocks]:-0} ))
	snapw_d=$(( ${CUR[al_idp_snap_write]:-0} - ${BASE[al_idp_snap_write]:-0} ))
	dev_d=0
	if [ -n "${CUR[dev.sectors]:-}" ] && [ -n "${BASE[dev.sectors]:-}" ]; then
		dev_d=$(( (CUR[dev.sectors] - BASE[dev.sectors]) * 512 ))
	fi
	data_d=$(( ${CUR[io_data_write_bytes]:-0} - ${BASE[io_data_write_bytes]:-0} ))
	zero_d=$(( ${CUR[io_zero_write_bytes]:-0} - ${BASE[io_zero_write_bytes]:-0} ))

	note "== 分量增长（快照 → 现在）=="
	note "挂载点 : $MNT"
	note "stats  : $STATS"
	note "基线   : ${DIFF}  epoch=${BS_EPOCH:-?}  version=${BS_VERSION:-?}  params=${BS_PARAMS:-?}"
	note "现值   : version=${KO_VER}  params=${PARAMS}"
	note "跨度   : ${SPAN}s"
	note ""

	{
		for k in "${!CUR[@]}"; do
			case "$k" in state.*|dev.sectors) continue ;; esac
			d=$(( ${CUR[$k]:-0} - ${BASE[$k]:-0} ))
			[ "$d" -eq 0 ] && continue
			b=$(( d * $(bpc "$k") ))
			rate=0
			[ "$SPAN" -gt 0 ] && rate=$(( d / SPAN ))
			printf '%s\t%d\t%d\t%d\n' "$k" "$d" "$rate" "$b"
		done
	} | sort -t$'\t' -k4,4nr -k2,2nr > "$TMPC"

	{
		printf '%-26s %14s %12s %12s  %s\n' "计数器" "Δ" "Δ/s" "推算字节" "说明"
		while IFS=$'\t' read -r k d rate b; do
			if [ "$b" -gt 0 ]; then
				printf '%-26s %14d %12d %12s  %s\n' "$k" "$d" "$rate" "$(fmt_size "$b")" "$(desc_of "$k")"
			else
				printf '%-26s %14d %12d %12s  %s\n' "$k" "$d" "$rate" "-" "$(desc_of "$k")"
			fi
		done < "$TMPC"
	} > "$TMPC.table"
	if [ "$TOPN" -gt 0 ]; then head -n $(( TOPN + 1 )) "$TMPC.table"; else cat "$TMPC.table"; fi
	rm -f "$TMPC.table"

	note ""
	note "== 派生结论 =="
	note "元数据          : $(fmt_size "$meta_d")  (io_write_bytes $(fmt_size "$io_d") + fr快照 $(fmt_size $(( snapb_d * 4096 ))))"
	note "数据块提交      : $(fmt_size "$data_d")  (io_data_write_bytes：写回+DIO)"
	note "零填            : $(fmt_size "$zero_d")  (io_zero_write_bytes)"
	note "用户载荷        : $(fmt_size "$user_d")  (op_write_bytes，syscall 口径)"
	if [ "$data_d" -gt 0 ]; then
		note "元数据 / 数据块 : $(awk -v m="$meta_d" -v d="$data_d" 'BEGIN{printf "%.2f%%", m*100/d}')"
		note "零填 / 数据块   : $(awk -v z="$zero_d" -v d="$data_d" 'BEGIN{printf "%.2f%%", z*100/d}')"
	fi
	if [ "$dev_d" -gt 0 ]; then
		acc=$(( meta_d + data_d + zero_d ))
		note "设备层写入      : $(fmt_size "$dev_d")   未归属 $(fmt_size $(( dev_d - acc > 0 ? dev_d - acc : 0 )))  (swap/mmap 分流/块层)"
		note "  三分合计      : $(fmt_size "$acc")  = 元数据 + 数据块 + 零填"
	fi
	if [ "$user_d" -gt 0 ]; then
		note "元数据 / 用户   : $(awk -v m="$meta_d" -v u="$user_d" 'BEGIN{printf "%.1f%%", m*100/u}')"
	fi
	note "checkpoint      : ${ck_d} 轮，写 ${ckb_d} 块，平均 $(ratio "$ckb_d" "$ck_d") 块/轮"
	note "fr 快照         : ${snapw_d} 次，${snapb_d} 块$( [ "$snapw_d" -eq 0 ] && echo '（空闲面无变化 → 惰性生效）' )"
	note ""
	note "== 归因闭合（对照 io_write_bytes）=="
	rows=$(( ${CUR[md_node_wb]:-0} - ${BASE[md_node_wb]:-0} +
		${CUR[md_flush_wb]:-0} - ${BASE[md_flush_wb]:-0} ))
	rows_b=$(( rows * 8192 ))
	ckb_b=$(( (${CUR[al_checkpoint_blocks]:-0} - ${BASE[al_checkpoint_blocks]:-0}) * 4096 ))
	cp_b=$(( (${CUR[al_idp_compact_pieces]:-0} - ${BASE[al_idp_compact_pieces]:-0}) * 8192 ))
	xa_b=$(( (${CUR[xa_block_store]:-0} - ${BASE[xa_block_store]:-0}) * 4096 ))
	att_b=$(( rows_b + ckb_b + cp_b + xa_b ))
	note "io_write_bytes Δ              : $(fmt_size "$io_d")"
	note "  mdata 行写回 (≤8K/行)       : $(fmt_size "$rows_b")  ($rows 行)"
	note "  位图 checkpoint (4K/块)     : $(fmt_size "$ckb_b")"
	note "  数据面压实 (8K/片)          : $(fmt_size "$cp_b")"
	note "  xattr 块 (4K/次)            : $(fmt_size "$xa_b")"
	note "  归因合计                    : $(fmt_size "$att_b")"
	note "  未归因                      : $(fmt_size $(( io_d > att_b ? io_d - att_b : 0 )))  (SB/dentry 直写 / 未细分路径)"
	note "    说明：v0.2.7 起零填已单列 io_zero_*，不再混入本项；0.2.6 及以前会混入"
	note "fr 快照（未计入 io_write_bytes）: $(fmt_size $(( snapb_d * 4096 )))"
	exit 0
fi

# ── 基线 / 头 ────────────────────────────────────────────────────────
IFS=',' read -r -a KEY_ARR <<< "${KEYS:-$DEFAULT_KEYS}"
if [ "$ALL" -eq 1 ]; then
	KEY_ARR=()
	TMPK=$(mktemp) || die "mktemp 失败"
	snapshot "$TMPK"
	while IFS=$'\t' read -r k _; do
		case "$k" in state.*|dev.sectors) continue ;; esac
		KEY_ARR+=("$k")
	done < "$TMPK"
	rm -f "$TMPK"
fi

TMPD=$(mktemp -d) || die "mktemp 失败"
trap 'rm -rf "$TMPD"' EXIT
snapshot "$TMPD/start"
add_dev_sectors "$TMPD/start"
snapread START "$TMPD/start"
PREV=()
for k in "${!START[@]}"; do PREV["$k"]=${START[$k]}; done

BASE_T=$(date +%s%N)
BASE_EPOCH=$(date +%s)
if [ -n "$SAVE" ]; then
	{
		echo "#rfs_meta_sample v1"
		echo "#epoch=$BASE_EPOCH"
		echo "#stats=$STATS"
		echo "#mount=$MNT"
		echo "#version=$KO_VER"
		echo "#params=$PARAMS"
		cat "$TMPD/start"
	} > "$SAVE"
	note "基线快照: $SAVE"
fi

note "== RavenFS 元数据分量取样（0.2.7 三分账；兼容 0.2.6）=="
note "挂载点 : $MNT"
note "stats  : $STATS"
note "模块   : $KO_VER   $PARAMS"
note "窗口   : ${WINDOW}s（0=全程）   采样: ${INTERVAL}s"
note ""

if [ "$CSV" -eq 1 ]; then
	hdr="epoch,time,label,elapsed,meta_delta,user_delta,data_delta,zero_delta,meta_bps,user_bps,dev_delta,blk_per_ckpt,snap_per_ckpt"
	for k in "${KEY_ARR[@]}"; do
		case "$k" in meta_bytes|user_bytes|data_bytes|zero_bytes|dev_bytes) continue ;; esac
		hdr="$hdr,$k"
	done
	echo "$hdr"
else
	printf '%-8s %9s %10s %9s %8s %11s %8s %7s %7s %6s %7s %8s %8s %6s %8s %7s\n' \
		"时间" "Δ元数据" "Δ用户载荷" "Δ数据块" "Δ零填" "元数据/s" "ckpt" "ckptBlk" "块/轮" "fr次" "fr块" "md写回" "mdFlush" "回收" "块IOps" "flush"
fi

# ── 主循环 ──────────────────────────────────────────────────────────
SNAP_FILES=(); SNAP_TIMES=()
LAST_STATS_INO=$(stat -c %i "$STATS" 2>/dev/null || echo 0)

while :; do
	sleep "$INTERVAL"
	now_ns=$(date +%s%N)
	now_s=$(( now_ns / 1000000000 ))
	TMPN="$TMPD/s$now_s.$RANDOM"
	snapshot "$TMPN"
	add_dev_sectors "$TMPN"

	# 重挂/卸载：stats inode 变化或关键计数回退 → 重置基线
	ino=$(stat -c %i "$STATS" 2>/dev/null || echo 0)
	rewound=0
	if [ "$ino" != "$LAST_STATS_INO" ]; then
		rewound=1
	else
		while IFS=$'\t' read -r k v; do
			case "$k" in state.*) continue ;; esac  # gauge 会回落，不算回绕
			[ "${PREV[$k]:-0}" -gt "$v" ] && { rewound=1; break; }
		done < "$TMPN"
	fi
	if [ "$rewound" -eq 1 ]; then
		note "note: 检测到计数器重置（重挂/卸载），窗口重新开始"
		snapread PREV "$TMPN"
		SNAP_FILES=(); SNAP_TIMES=()
		BASE_T=$now_ns
	fi
	LAST_STATS_INO=$ino

	snapread CUR "$TMPN"
	SNAP_FILES+=("$TMPN"); SNAP_TIMES+=("$now_s")

	# 速率窗口：保留略早于 cutoff 的最后一个点
	if [ "$WINDOW" -gt 0 ]; then
		cutoff=$(( now_s - WINDOW ))
		while [ ${#SNAP_TIMES[@]} -ge 2 ] && [ "${SNAP_TIMES[1]}" -le "$cutoff" ]; do
			rm -f "${SNAP_FILES[0]}"
			SNAP_FILES=("${SNAP_FILES[@]:1}"); SNAP_TIMES=("${SNAP_TIMES[@]:1}")
		done
	fi

	meta_d=$(meta_delta); user_d=$(user_delta)
	ck_d=$(( $(val al_checkpoint) - ${PREV[al_checkpoint]:-0} ))
	ckb_d=$(( $(val al_checkpoint_blocks) - ${PREV[al_checkpoint_blocks]:-0} ))
	snapw_d=$(( $(val al_idp_snap_write) - ${PREV[al_idp_snap_write]:-0} ))
	snapb_d=$(( $(val al_idp_snap_blocks) - ${PREV[al_idp_snap_blocks]:-0} ))

	# 窗口速率
	span=$(( now_s - SNAP_TIMES[0] ))
	[ "$span" -le 0 ] && span=1
	meta_w=$(( $(val io_write_bytes) - $(awk -F'\t' -v k=io_write_bytes '$1==k{print $2; exit}' "${SNAP_FILES[0]}" 2>/dev/null || echo 0) ))
	snapb_w=$(( $(val al_idp_snap_blocks) - $(awk -F'\t' -v k=al_idp_snap_blocks '$1==k{print $2; exit}' "${SNAP_FILES[0]}" 2>/dev/null || echo 0) ))
	meta_bps=$(( (meta_w + snapb_w * 4096) / span ))
	user_w=$(( $(val op_write_bytes) - $(awk -F'\t' -v k=op_write_bytes '$1==k{print $2; exit}' "${SNAP_FILES[0]}" 2>/dev/null || echo 0) ))
	user_bps=$(( user_w / span ))
	dev_d=0
	if [ -n "$DEV" ] && [ -r /proc/diskstats ]; then
		cur_sec=$(awk -v d="$DEV" '$3 == d { print $10; f = 1 } END { if (!f) print "NA" }' /proc/diskstats)
		base_sec=$(awk -F'\t' -v k="dev.sectors" '$1==k{print $2; exit}' "${SNAP_FILES[0]}" 2>/dev/null || echo "")
		if [ -n "$cur_sec" ] && [ "$cur_sec" != "NA" ] && [ -n "$base_sec" ]; then
			dev_d=$(( (cur_sec - base_sec) * 512 ))
		fi
	fi

	if [ "$CSV" -eq 1 ]; then
		line="$now_s,$(date -d "@$now_s" +%H:%M:%S),$LABEL,$(( (now_ns - BASE_T) / 1000000000 )),$meta_d,$user_d,$(data_delta),$(zero_delta),$meta_bps,$user_bps,$dev_d"
		line="$line,$(awk -v b="$ckb_d" -v c="$ck_d" 'BEGIN{printf "%.2f", (c>0 ? b/c : 0)}')"
		line="$line,$(awk -v b="$snapb_d" -v c="$ck_d" 'BEGIN{printf "%.2f", (c>0 ? b/c : 0)}')"
		for k in "${KEY_ARR[@]}"; do
			case "$k" in
			meta_bytes) line="$line,$meta_d" ;;
			user_bytes) line="$line,$user_d" ;;
			data_bytes) line="$line,$(data_delta)" ;;
			zero_bytes) line="$line,$(zero_delta)" ;;
			dev_bytes)  line="$line,$dev_d" ;;
			*)          line="$line,$(dval "$k")" ;;
			esac
		done
		echo "$line"
	else
		printf '%-8s %9s %10s %9s %8s %11s %8d %7d %7s %6d %7d %8d %8d %6d %8d %7d\n' \
			"$(date -d "@$now_s" +%H:%M:%S)" \
			"$(fmt_size "$meta_d")" "$(fmt_size "$user_d")" \
			"$(fmt_size "$(data_delta)")" "$(fmt_size "$(zero_delta)")" \
			"$(fmt_rate "$meta_bps")" \
			"$ck_d" "$ckb_d" \
			"$(ratio "$ckb_d" "$ck_d")" \
			"$snapw_d" "$snapb_d" \
			"$(dval md_node_wb)" "$(dval md_flush_wb)" "$(dval md_reap)" \
			"$(dval io_write_ops)" "$(dval io_flush_ops)"
	fi

	PREV=()
	for k in "${!CUR[@]}"; do PREV["$k"]=${CUR[$k]}; done

	if [ "$DURATION" -gt 0 ] && [ $(( (now_ns - BASE_T) / 1000000000 )) -ge "$DURATION" ]; then
		break
	fi
done

# ── 退出汇总 ────────────────────────────────────────────────────────
snapshot "$TMPD/end"
add_dev_sectors "$TMPD/end"
snapread CUR "$TMPD/end"
END_META=$(( ${CUR[io_write_bytes]:-0} - ${START[io_write_bytes]:-0} \
	+ ( ${CUR[al_idp_snap_blocks]:-0} - ${START[al_idp_snap_blocks]:-0} ) * 4096 ))
END_USER=$(( ${CUR[op_write_bytes]:-0} - ${START[op_write_bytes]:-0} ))
END_CK=$(( ${CUR[al_checkpoint]:-0} - ${START[al_checkpoint]:-0} ))
END_CKB=$(( ${CUR[al_checkpoint_blocks]:-0} - ${START[al_checkpoint_blocks]:-0} ))
END_SNAPW=$(( ${CUR[al_idp_snap_write]:-0} - ${START[al_idp_snap_write]:-0} ))
END_SNAPB=$(( ${CUR[al_idp_snap_blocks]:-0} - ${START[al_idp_snap_blocks]:-0} ))
note ""
note "== 本次运行累计 Δ =="
note "元数据: $(fmt_size "$END_META")  (= io_write_bytes + fr 快照)"
note "数据块: $(fmt_size "$(( ${CUR[io_data_write_bytes]:-0} - ${START[io_data_write_bytes]:-0} ))")  (io_data_write_bytes)"
note "零填  : $(fmt_size "$(( ${CUR[io_zero_write_bytes]:-0} - ${START[io_zero_write_bytes]:-0} ))")  (io_zero_write_bytes)"
note "载荷  : $(fmt_size "$END_USER")  (op_write_bytes，syscall 口径)"
note "ckpt  : ${END_CK} 轮 / ${END_CKB} 块，平均 $(awk -v b="$END_CKB" -v c="$END_CK" 'BEGIN{printf "%.2f", (c>0 ? b/c : 0)}') 块/轮"
note "fr    : ${END_SNAPW} 次 / ${END_SNAPB} 块"

if [ -n "$SAVE" ]; then
	{
		echo "#rfs_meta_sample v1"
		echo "#epoch=$(date +%s)"
		echo "#stats=$STATS"
		echo "#mount=$MNT"
		echo "#version=$KO_VER"
		echo "#params=$PARAMS"
		cat "$TMPD/end"
	} > "$SAVE.end"
	note "结束快照: $SAVE.end（可 --diff 比较）"
fi
