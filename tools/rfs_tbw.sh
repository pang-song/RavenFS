#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# rfs_tbw.sh —— 审计 RavenFS 挂载点所属块设备的写入构成（TBW），
#              把「数据块 / 零填 / 元数据 / swap / 未归属」分开记账，全程不要 root。
#
# 口径基线：ravenfs-dkms 0.2.7（TBW 计数三分账）。0.2.6 及以前无
# io_data_/io_zero_，脚本会自动提示并按旧口径退化显示。
#
# 为什么需要拆账：
#   · op_write_bytes 只统计 write_iter（buffered + O_DIRECT），是 **syscall 载荷**
#     口径；mmap 不经过它。0.2.7 起用 io_data_write_bytes（写回提交层）作为数据桶。
#   · 零填（direct 增长段 / 占位洞 / 尾块 / DIO 回滚）是 **数据放大**，0.2.7 起
#     单列 io_zero_write_bytes，不再混进元数据。
#   · 挂在 ravenfs 上的 swapfile 激活后，swap I/O 直接走块层（swap_activate
#     已把文件 extents 交给 swap 子系统），**完全绕过 ravenfs 的写路径**，
#     op/io 两个计数器都看不到它，只有 /proc/diskstats 能看到。
#     pswpout 只在 zswap 未命中、真正提交给 swap 设备时计数；被 zswap 压缩
#     驻留在内存里的页不落盘也不计数，所以 swap 桶不会虚高。
#   · ravenfs 元数据写另有一条 fr 快照路径（al_idp_snap_blocks）**没有**
#     计入 io_write_bytes，本脚本按 4 KiB/块补回。
#
# 数据源（均为 0444，普通用户可读）：
#   /proc/diskstats                 设备层累计写入扇区（TBW 主口径）
#   /proc/fs/ravenfs/<s_id>/stats   op_write_bytes / io_write_bytes / io_data_write_bytes /
#                                   io_zero_write_bytes / io_flush_ops / al_idp_snap_blocks
#   /proc/vmstat                    pswpout（换出页数 → swap 写入字节）
#   /proc/swaps                     识别 swapfile 是否落在本挂载点
#
# 记账模型（窗口 Δ，0.2.7 三分账）：
#   设备层 = 数据块(io_data) + 零填(io_zero) + 元数据(io_write + fr快照)
#          + swap写出 + 未归属(其他写入者 / 块层开销)
#   op_write_bytes 单独作为「载荷」参考列，用于算 syscall→设备 的放大比。
#
# 用法：
#   ./rfs_tbw.sh [选项] [挂载点]
#
#   -w, --window SEC     滑动窗口秒数（默认 600 = 10 分钟）
#   -i, --interval SEC   采样间隔秒（默认 1，可写 0.5）
#   -d, --duration SEC   运行多少秒后退出并汇总（默认 0 = 一直跑）
#       --audit          汇总时额外打印元数据写入来源明细（计数与推算字节）
#       --stats PATH     手动指定 stats 文件（默认按挂载点自动定位）
#       --dev NAME       手动指定块设备名（默认由挂载点 SOURCE 推断）
#       --no-dev         不显示设备层（只观测 ravenfs + swap 自身口径）
#       --csv            纯 CSV 输出到 stdout（提示/汇总走 stderr）
#   -h, --help
#
# 示例：
#   ./rfs_tbw.sh /mnt/huge_data                       # 连续监视
#   ./rfs_tbw.sh -d 600 --audit /mnt/huge_data        # 跑 10 分钟出审计报告
#   ./rfs_tbw.sh -w 60 -i 0.5 --csv /mnt/huge_data > tbw.csv
#
# 单位：显示用 1024 进制（KiB/MiB/GiB）；汇总里 TBW 用十进制 TB。
#       设备层计数是「本次开机以来」，不是 SSD 寿命 TBW（后者需 root 读
#       NVMe SMART Data Units Written）。

set -euo pipefail

PROG=$(basename "$0")
WINDOW=600
INTERVAL=1
DURATION=0
STATS="${STATS:-}"
DEV="${DEV:-}"
CSV=0
SHOW_DEV=1
AUDIT=0
MNT=""

usage() {
	awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
	exit "${1:-0}"
}

die() { echo "$PROG: $*" >&2; exit 1; }
note() { if [ "$CSV" -eq 1 ]; then echo "$*" >&2; else echo "$*"; fi; }

is_pos_num() { awk -v x="${1:-}" 'BEGIN { exit !(x ~ /^[0-9]+(\.[0-9]+)?$/ && x + 0 > 0) }'; }

while [ $# -gt 0 ]; do
	case "$1" in
	-w|--window)   WINDOW="${2:-}"; shift 2 ;;
	-i|--interval) INTERVAL="${2:-}"; shift 2 ;;
	-d|--duration) DURATION="${2:-}"; shift 2 ;;
	--stats)       STATS="${2:-}"; shift 2 ;;
	--dev)         DEV="${2:-}"; shift 2 ;;
	--audit)       AUDIT=1; shift ;;
	--no-dev)      SHOW_DEV=0; shift ;;
	--csv)         CSV=1; shift ;;
	-h|--help)     usage 0 ;;
	-*)            die "未知选项 '$1'（-h 看用法）" ;;
	*)
		[ -z "$MNT" ] || die "只能指定一个挂载点"
		MNT="$1"; shift ;;
	esac
done

[ -z "$MNT" ] && MNT=$(findmnt -t ravenfs -n -o TARGET 2>/dev/null | head -1 || true)
[ -n "$MNT" ] || die "未指定挂载点，且系统里没有 ravenfs 挂载"
[ -d "$MNT" ] || die "不是目录: $MNT"
MNT=$(realpath "$MNT")

case "$WINDOW" in *[!0-9]*|"") die "--window 必须是正整数" ;; esac
is_pos_num "$INTERVAL" || die "--interval 必须是正数"
case "$DURATION" in *[!0-9]*|"") die "--duration 必须是非负整数" ;; esac

# ── 定位 /proc/fs/ravenfs/<s_id>/stats 与块设备名 ─────────────────
resolve() {
	local src base mm s_id

	if [ -n "$STATS" ]; then
		[ -r "$STATS" ] || die "stats 不可读: $STATS"
		if [ -z "$DEV" ] && command -v findmnt >/dev/null 2>&1; then
			src=$(findmnt -n -o SOURCE --target "$MNT" 2>/dev/null | head -1 || true)
			[ -n "$src" ] && DEV=$(lsblk -no KNAME "$src" 2>/dev/null | head -1 || basename "$src")
		fi
		return 0
	fi

	if command -v findmnt >/dev/null 2>&1; then
		src=$(findmnt -n -o SOURCE --target "$MNT" 2>/dev/null | head -1 || true)
		if [ -n "$src" ]; then
			base=$(basename "$src")
			if [ -r "/proc/fs/ravenfs/$base/stats" ]; then
				STATS="/proc/fs/ravenfs/$base/stats"
				[ -n "$DEV" ] || DEV=$(lsblk -no KNAME "$src" 2>/dev/null | head -1 || echo "$base")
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
			[ -n "$DEV" ] || DEV=$(lsblk -no KNAME "/dev/block/$mm" 2>/dev/null | head -1 || echo "$s_id")
			return 0
		fi
	fi

	local entries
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
if [ "$SHOW_DEV" -eq 1 ] && { [ -z "$DEV" ] || ! awk -v d="$DEV" '$3 == d { f = 1 } END { exit !f }' /proc/diskstats; }; then
	SHOW_DEV=0
	note "warn: 无法在 /proc/diskstats 找到设备 '${DEV:-?}'，设备层列已关闭"
fi

# ── swap / 页大小 ─────────────────────────────────────────────────
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || echo 4096)
case "$PAGE_SIZE" in *[!0-9]*|"") PAGE_SIZE=4096 ;; esac

SWAP_N=0
SWAP_ON_MNT=0
while read -r f _rest; do
	[ "$f" = "Filename" ] && continue
	[ -z "$f" ] && continue
	SWAP_N=$((SWAP_N + 1))
	f=${f//\\040/ }
	rp=$(realpath -m "$f" 2>/dev/null || printf '%s' "$f")
	case "$rp" in
	"$MNT"|"$MNT"/*) SWAP_ON_MNT=$((SWAP_ON_MNT + 1)) ;;
	esac
done < /proc/swaps

# ── 快照读取 ──────────────────────────────────────────────────────
# 输出：io_write_bytes op_write_bytes io_write_ops op_write_iter io_flush_ops
#       al_idp_snap_blocks io_data_write_bytes io_zero_write_bytes
# 0.2.7 起三分账：io_write_*=纯元数据，io_data_*=数据块提交，io_zero_*=零填。
# 0.2.6 及以前无后两列 → awk 读到 0，元数据桶会含零填（脚本会提示版本）。
read_stats() {
	awk '
		/^[a-z]/ { v[$1] = $2 }
		END {
			printf "%.0f %.0f %.0f %.0f %.0f %.0f %.0f %.0f\n",
				v["io_write_bytes"], v["op_write_bytes"],
				v["io_write_ops"], v["op_write_iter"], v["io_flush_ops"],
				v["al_idp_snap_blocks"],
				v["io_data_write_bytes"], v["io_zero_write_bytes"]
		}' "$STATS"
}

# 审计用来源计数：md_node_wb md_flush_wb nd_write xa_block_store
#                  al_checkpoint_blocks al_idp_compact_pieces al_idp_snap_write al_idp_snap_blocks
read_aux() {
	awk '
		/^[a-z]/ { v[$1] = $2 }
		END {
			printf "%.0f %.0f %.0f %.0f %.0f %.0f %.0f %.0f\n",
				v["md_node_wb"], v["md_flush_wb"], v["nd_write"],
				v["xa_block_store"], v["al_checkpoint_blocks"],
				v["al_idp_compact_pieces"], v["al_idp_snap_write"],
				v["al_idp_snap_blocks"]
		}' "$STATS"
}

read_disk_sectors() {
	if [ "$SHOW_DEV" -eq 0 ]; then echo 0; return; fi
	awk -v d="$DEV" '$3 == d { print $10; f = 1 } END { if (!f) print "NA" }' /proc/diskstats
}

read_pswpout() {
	awk '/^pswpout / { print $2; f = 1 } END { if (!f) print 0 }' /proc/vmstat
}

# ── 格式化 ────────────────────────────────────────────────────────
fmt_size() {
	awk -v b="${1:-0}" 'BEGIN {
		split("B KiB MiB GiB TiB PiB", u, " "); i = 1
		while ((b >= 1024 || b <= -1024) && i < 6) { b /= 1024; i++ }
		printf (i == 1 ? "%.0f %s" : "%.2f %s"), b, u[i]
	}'
}
fmt_rate() { printf '%s/s' "$(fmt_size "${1:-0}")"; }
fmt_tb()   { awk -v b="${1:-0}" 'BEGIN { printf "%.6f TB", b / 1e12 }'; }
hm()       { date -d "@$(( ${1:-0} / 1000000000 ))" +%H:%M:%S; }
now_ns()   { date +%s%N; }
pct()      { awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { if (b <= 0) printf "  -  "; else printf "%5.1f%%", a * 100 / b }'; }

# ── 基线 ──────────────────────────────────────────────────────────
read -r BASE_B BASE_P BASE_IOPS BASE_OPS BASE_FLUSH BASE_SNAPBLK BASE_DB BASE_ZB < <(read_stats)
read -r A_NODEWB A_FLUSHWB A_NDWRITE A_XASTORE A_CKPTBLK A_COMPACT A_SNAPWRITE A_SNAPBLK < <(read_aux)
BASE_T=$(now_ns)
BASE_D=$(read_disk_sectors)
[ "$BASE_D" = "NA" ] && BASE_D=0
BASE_PO=$(read_pswpout)

# 滑动窗口：T=时刻 ns, D=设备扇区, B=元数据字节, P=用户载荷字节,
#           O=元数据 ops, F=flush 次数, PO=pswpout 页, S=fr 快照块,
#           DB=数据块提交字节, ZB=零填字节
T=("$BASE_T"); D=("$BASE_D"); B=("$BASE_B"); P=("$BASE_P")
O=("$BASE_IOPS"); F=("$BASE_FLUSH"); PO=("$BASE_PO"); S=("$BASE_SNAPBLK")
DB=("$BASE_DB"); ZB=("$BASE_ZB")

note "== RavenFS 写入审计（TBW）=="
note "挂载点 : $MNT"
note "stats  : $STATS"
if [ "$SHOW_DEV" -eq 1 ]; then
	note "设备   : /dev/$DEV（设备层=TBW 主口径，计数自本次开机）"
else
	note "设备   : 未使用设备层，仅观测 ravenfs/swap 自身计数"
fi
if [ "$SWAP_ON_MNT" -gt 0 ]; then
	note "swap   : 检测到 $SWAP_ON_MNT 个 swap 落在本挂载点；swap 写绕过 ravenfs，"
	note "         由 /proc/vmstat pswpout 单独记账（系统级，多 swap 设备时为上界）"
elif [ "$SWAP_N" -gt 0 ]; then
	note "swap   : 系统有 $SWAP_N 个 swap，但都不在本挂载点；pswpout 不参与本设备分解"
fi
note "窗口   : ${WINDOW}s    采样间隔: ${INTERVAL}s"
note "基线   : 设备=$( [ "$SHOW_DEV" -eq 1 ] && fmt_size $(( BASE_D * 512 )) || echo '(未用)' )  载荷=$(fmt_size "$BASE_P")  元数据=$(fmt_size "$BASE_B")  fr快照块=$BASE_SNAPBLK"
if [ "$BASE_DB" -eq 0 ] && [ "$BASE_ZB" -eq 0 ]; then
	note "注意   : 本模块无 io_data_/io_zero_（< 0.2.7）→ 数据块/零填两列恒 0，元数据桶含零填"
fi
note ""

if [ "$CSV" -eq 1 ]; then
	echo "epoch,time,inst_bytes_per_s,win_dev_bytes,win_secs,win_dev_bps,win_user_bytes,win_swap_bytes,win_meta_bytes,win_resid_bytes,win_meta_ops,win_flush_ops,win_data_bytes,win_zero_bytes"
elif [ "$SHOW_DEV" -eq 1 ]; then
	printf '%-8s  %13s  %13s  %13s  %13s  %13s  %13s  %13s  %13s\n' \
		"时间" "设备瞬时" "近${WINDOW}s TBW" "数据块" "零填" "元数据" "swap出" "未归属" "TBW均值"
else
	printf '%-8s  %13s  %13s  %13s  %13s  %13s  %13s\n' \
		"时间" "数据块瞬时" "零填瞬时" "近${WINDOW}s写入" "元数据" "元数据ops" "均值"
fi

# ── 退出汇总 ──────────────────────────────────────────────────────
SUMMARY_DONE=0
summary() {
	[ "$SUMMARY_DONE" -eq 1 ] && return 0
	SUMMARY_DONE=1
	local b p ops o fl sb db zb now dur span
	local d_raw dev user sd sw meta data zero resid win_s pct_user pct_meta pct_swap pct_resid pct_data pct_zero
	local n f nd xa ck cp sw2 sb2
	read -r b p ops o fl sb db zb < <(read_stats) || true
	read -r n f nd xa ck cp sw2 sb2 < <(read_aux) || true
	now=$(now_ns)
	dur=$(( (now - BASE_T) / 1000000000 ))
	span=$(( (now - T[0]) / 1000000000 ))
	user=$(( p - BASE_P ))
	meta=$(( (b - BASE_B) + (sb - BASE_SNAPBLK) * 4096 ))
	data=$(( db - BASE_DB ))
	zero=$(( zb - BASE_ZB ))
	sw=0
	if [ "$SWAP_ON_MNT" -gt 0 ]; then
		sw=$(( ($(read_pswpout) - BASE_PO) * PAGE_SIZE ))
	fi
	if [ "$SHOW_DEV" -eq 1 ]; then
		d_raw=$(read_disk_sectors); [ "$d_raw" = "NA" ] && d_raw=$BASE_D
		dev=$(( (d_raw - BASE_D) * 512 ))
	else
		dev=$(( user + meta + sw + data + zero ))
	fi
	resid=$(( dev - data - zero - sw - meta ))
	win_s=0
	if [ "$SHOW_DEV" -eq 1 ] && [ "$span" -gt 0 ]; then
		win_s=$(( (d_raw - D[0]) * 512 / span ))
	fi
	pct_user=$(pct "$user" "$dev"); pct_meta=$(pct "$meta" "$dev")
	pct_swap=$(pct "$sw" "$dev"); pct_resid=$(pct "$resid" "$dev")
	pct_data=$(pct "$data" "$dev"); pct_zero=$(pct "$zero" "$dev")

	echo
	note "== 汇总（运行 ${dur}s）=="
	if [ "$SHOW_DEV" -eq 1 ]; then
		note "设备层累计写入    : $(fmt_size "$dev")  ($(fmt_tb "$dev") 十进制)"
		note "近${WINDOW}s TBW      : $(fmt_size $(( (d_raw - D[0]) * 512 )))（跨度 ${span}s，均值 $(fmt_rate "$win_s")）"
		note ""
		note "== 写入构成（本次运行累计）=="
		note "  设备层          : $(fmt_size "$dev")   100.0%"
		note "  数据块提交      : $(fmt_size "$data")   ${pct_data}   (io_data_write_bytes：写回+DIO)"
		note "  零填            : $(fmt_size "$zero")   ${pct_zero}   (io_zero_write_bytes)"
		note "  ravenfs 元数据  : $(fmt_size "$meta")   ${pct_meta}   (io_write_bytes + fr 快照 ×4K)"
		note "  swap 写出       : $(fmt_size "$sw")   ${pct_swap}   (pswpout × ${PAGE_SIZE})"
		note "  未归属          : $(fmt_size "$resid")   ${pct_resid}   (其他写入者 / 块层开销 / mmap 分流差)"
		note "  用户载荷(参考)  : $(fmt_size "$user")   ${pct_user}   (op_write_bytes，syscall 口径)"
		if [ "$data" -gt 0 ]; then
			note "  元数据 / 数据块 : $(awk -v m="$meta" -v d="$data" 'BEGIN { printf "%.2f%%", m * 100 / d }')   （元数据优化盯这个）"
			note "  零填 / 数据块   : $(awk -v z="$zero" -v d="$data" 'BEGIN { printf "%.2f%%", z * 100 / d }')"
		fi
		if [ "$user" -gt 0 ]; then
			note "  数据块 / 载荷   : $(awk -v d="$data" -v u="$user" 'BEGIN { printf "%.2f%%", d * 100 / u }')   （<100% = 缓存合并/截断）"
		fi
	else
		note "数据块提交累计    : $(fmt_size "$data")  (io_data_write_bytes)"
		note "零填累计          : $(fmt_size "$zero")  (io_zero_write_bytes)"
		note "元数据写入累计    : $(fmt_size "$meta")  (io_write_bytes + fr 快照)"
		note "swap 写出累计     : $(fmt_size "$sw")"
		note "用户载荷(参考)    : $(fmt_size "$user")  (op_write_bytes)"
		if [ "$user" -gt 0 ]; then
			note "元数据 / 用户写   : $(awk -v m="$meta" -v u="$user" 'BEGIN { printf "%.1f%%", m * 100 / u }')"
		fi
	fi
	note "元数据写 ops      : +$(( ops - BASE_IOPS ))"
	note "用户写调用        : +$(( o - BASE_OPS ))"
	note "io_flush_ops      : +$(( fl - BASE_FLUSH ))"

	if [ "$AUDIT" -eq 1 ]; then
		local io_d=$(( ops - BASE_IOPS ))
		local node_d=$(( n - A_NODEWB )) flush_d=$(( f - A_FLUSHWB ))
		local nd_d=$(( nd - A_NDWRITE )) xa_d=$(( xa - A_XASTORE ))
		local ck_d=$(( ck - A_CKPTBLK )) cp_d=$(( cp - A_COMPACT ))
		local snapw_d=$(( sw2 - A_SNAPWRITE )) snapb_d=$(( sb2 - A_SNAPBLK ))
		local attributed=$(( 2 * (node_d + flush_d) + ck_d + 2 * cp_d + xa_d ))
		local unattributed=$(( io_d - attributed ))
		[ "$unattributed" -lt 0 ] && unattributed=0
		echo
		note "== 元数据写入来源（本次运行；字节为按块大小推算）=="
		printf '%-22s %10s  %12s  %s\n' "计数" "Δ" "推算字节" "说明"
		printf '%-22s %10d  %12s  %s\n' "io_write_bytes" $(( b - BASE_B )) "$(fmt_size $(( b - BASE_B )))" "已记账元数据总量(4K/块)"
		printf '%-22s %10d  %12s  %s\n' "  md_node_wb" "$node_d" "$(fmt_size $(( node_d * 8192 )))" "mdata 节点回写行(8K/行)"
		printf '%-22s %10d  %12s  %s\n' "  md_flush_wb" "$flush_d" "$(fmt_size $(( flush_d * 8192 )))" "flush 定向回写行(8K/行)"
		printf '%-22s %10d  %12s  %s\n' "  al_checkpoint_blocks" "$ck_d" "$(fmt_size $(( ck_d * 4096 )))" "分配器位图 checkpoint(4K/块)"
		printf '%-22s %10d  %12s  %s\n' "  al_idp_compact_pieces" "$cp_d" "$(fmt_size $(( cp_d * 8192 )))" "数据面压实片(8K/片, 仅挂载期)"
		printf '%-22s %10d  %12s  %s\n' "  xa_block_store" "$xa_d" "$(fmt_size $(( xa_d * 4096 )))" "xattr 块(4K/次)"
		printf '%-22s %10d  %12s  %s\n' "  nd_write" "$nd_d" "-" "名字数据面写调用(落盘汇入 mdata)"
		printf '%-22s %10d  %12s  %s\n' "  未归因 ops" "$unattributed" "$(fmt_size $(( unattributed * 4096 )))" "SB 写 / dentry 直写 / iomap 零填等"
		printf '%-22s %10d  %12s  %s\n' "al_idp_snap_blocks" "$snapb_d" "$(fmt_size $(( snapb_d * 4096 )))" "fr 快照块(4K/块, 未计入 io_write_bytes)"
		printf '%-22s %10d  %12s  %s\n' "al_idp_snap_write" "$snapw_d" "-" "fr 快照次数"
		printf '%-22s %10d  %12s  %s\n' "io_flush_ops" $(( fl - BASE_FLUSH )) "-" "设备 flush 屏障次数"
	fi
}

trap 'summary; exit 0' INT TERM

# ── 主循环 ────────────────────────────────────────────────────────
PREV_T=$BASE_T
PREV_D=$BASE_D
PREV_META=$BASE_B
PREV_USER=$BASE_P
PREV_PO=$BASE_PO
PREV_DB=$BASE_DB
PREV_ZB=$BASE_ZB

while :; do
	sleep "$INTERVAL"
	now=$(now_ns)
	read -r b p ops o fl sb db zb < <(read_stats)
	d=$(read_disk_sectors); [ "$d" = "NA" ] && d=0
	po=$(read_pswpout)

	# 计数器回绕（remount / 设备重建）→ 重置窗口
	if [ "$b" -lt "$PREV_META" ] || [ "$p" -lt "$PREV_USER" ] || [ "$po" -lt "$PREV_PO" ] || \
	   { [ "$SHOW_DEV" -eq 1 ] && [ "$d" -gt 0 ] && [ "$d" -lt "${D[${#D[@]}-1]}" ]; }; then
		note "note: 检测到计数器回绕，重置窗口"
		T=("$now"); D=("$d"); B=("$b"); P=("$p"); O=("$ops"); F=("$fl"); PO=("$po"); S=("$sb")
		DB=("$db"); ZB=("$zb")
		PREV_T=$now; PREV_D=$d; PREV_META=$b; PREV_USER=$p; PREV_PO=$po
	PREV_DB=$db; PREV_ZB=$zb
		PREV_DB=$db; PREV_ZB=$zb
	fi

	T+=("$now"); D+=("$d"); B+=("$b"); P+=("$p"); O+=("$ops"); F+=("$fl"); PO+=("$po"); S+=("$sb")
	DB+=("$db"); ZB+=("$zb")

	cutoff=$(( now - WINDOW * 1000000000 ))
	while [ ${#T[@]} -ge 2 ] && [ "${T[1]}" -le "$cutoff" ]; do
		T=("${T[@]:1}"); D=("${D[@]:1}"); B=("${B[@]:1}"); P=("${P[@]:1}")
		O=("${O[@]:1}"); F=("${F[@]:1}"); PO=("${PO[@]:1}"); S=("${S[@]:1}")
		DB=("${DB[@]:1}"); ZB=("${ZB[@]:1}")
	done

	dt=$(( now - PREV_T )); [ "$dt" -le 0 ] && dt=1
	span_ns=$(( now - T[0] ))
	win_dev=$(( (d - D[0]) * 512 ))
	win_user=$(( p - P[0] ))
	win_swap=0
	[ "$SWAP_ON_MNT" -gt 0 ] && win_swap=$(( (po - PO[0]) * PAGE_SIZE ))
	win_meta=$(( (b - B[0]) + (sb - S[0]) * 4096 ))
	win_data=$(( db - DB[0] ))
	win_zero=$(( zb - ZB[0] ))
	win_resid=$(( win_dev - win_data - win_zero - win_swap - win_meta ))
	win_ops=$(( ops - O[0] ))
	win_flush=$(( fl - F[0] ))
	if [ "$SHOW_DEV" -eq 1 ]; then
		inst=$(( (d - PREV_D) * 512 * 1000000000 / dt ))
		win_rate=0; [ "$span_ns" -gt 0 ] && win_rate=$(( win_dev * 1000000000 / span_ns ))
	else
		inst=$(( (db - PREV_DB) * 1000000000 / dt ))
		inst_zero=$(( (zb - PREV_ZB) * 1000000000 / dt ))
		win_rate=0; [ "$span_ns" -gt 0 ] && win_rate=$(( win_data * 1000000000 / span_ns ))
	fi
	warm=""; [ $(( span_ns / 1000000000 )) -lt "$WINDOW" ] && warm="*"

	if [ "$CSV" -eq 1 ]; then
		echo "$(( now / 1000000000 )),$(hm "$now"),$inst,$win_dev,$(( span_ns / 1000000000 )),$win_rate,$win_user,$win_swap,$win_meta,$win_resid,$win_ops,$win_flush,$win_data,$win_zero"
	elif [ "$SHOW_DEV" -eq 1 ]; then
		printf '%-8s  %13s  %13s  %13s  %13s  %13s  %13s  %13s  %13s\n' \
			"$(hm "$now")" "$(fmt_rate "$inst")" "$(fmt_size "$win_dev")${warm}" \
			"$(fmt_size "$win_data")" "$(fmt_size "$win_zero")" \
			"$(fmt_size "$win_meta")" "$(fmt_size "$win_swap")" \
			"$(fmt_size "$win_resid")" "$(fmt_rate "$win_rate")"
	else
		printf '%-8s  %13s  %13s  %13s  %13s  %13s  %13s\n' \
			"$(hm "$now")" "$(fmt_rate "$inst")" "$(fmt_rate "$inst_zero")" \
			"$(fmt_size "$win_data")${warm}" "$(fmt_size "$win_meta")" \
			"$win_ops" "$(fmt_rate "$win_rate")"
	fi

	PREV_T=$now; PREV_D=$d; PREV_META=$b; PREV_USER=$p; PREV_PO=$po
	PREV_DB=$db; PREV_ZB=$zb

	if [ "$DURATION" -gt 0 ] && [ $(( (now - BASE_T) / 1000000000 )) -ge "$DURATION" ]; then
		summary
		exit 0
	fi
done
