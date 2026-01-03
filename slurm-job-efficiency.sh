#!/bin/bash

LOG_MODE=0

# ==============================
# 参数解析
# ==============================
for arg in "$@"; do
  case "$arg" in
    -h|--help)
      cat <<'EOF'
用法：
  slurm-job-efficiency [选项]

选项：
  -h, --help    显示此帮助信息并退出
  -log          将统计结果写入带时间戳的 log 文件

说明：
  - 默认进入交互模式，询问统计时间范围
  - 仅统计 State = COMPLETED 的作业
  - 内存使用基于 MaxRSS（峰值），用于评估申请合理性

示例：
  slurm-job-efficiency
  slurm-job-efficiency -log
EOF
      exit 0
      ;;
    -log)
      LOG_MODE=1
      ;;
    *)
      echo "未知参数: $arg"
      echo "使用 -h 查看帮助"
      exit 1
      ;;
  esac
done

# ==============================
# 说明
# ==============================
cat <<'EOF'
=====================================================================
 Slurm 作业资源使用统计脚本
---------------------------------------------------------------------
 本脚本用于统计指定时间范围内【已完成（COMPLETED）】作业的
 CPU 与内存资源使用情况。

 指标说明：
   - ReqMem : 作业申请的内存总量
   - MaxRSS : 作业运行期间的内存使用峰值（非平均值）
   - Mem%   : MaxRSS / ReqMem
   - CPU%   : TotalCPU / (Elapsed × AllocCPUS)

 注意：
   * MaxRSS 为峰值，不代表平均内存占用
   * CPU% > 100% 在多线程/统计抖动下是可能的
=====================================================================

EOF

# ==============================
# 选择时间范围
# ==============================
echo "请选择统计时间范围（直接回车使用默认）："
echo "  1) 当天（默认）"
echo "  2) 最近 7 天"
echo "  3) 最近 30 天"
echo "  4) 自定义时间范围"
read -p "请输入选项 [1-4]：" choice

case "$choice" in
  ""|1)
    START=$(date -d "today 00:00:00" "+%Y-%m-%dT%H:%M:%S")
    END=$(date -d "today 23:59:59" "+%Y-%m-%dT%H:%M:%S")
    ;;
  2)
    START=$(date -d "7 days ago 00:00:00" "+%Y-%m-%dT%H:%M:%S")
    END=$(date "+%Y-%m-%dT%H:%M:%S")
    ;;
  3)
    START=$(date -d "30 days ago 00:00:00" "+%Y-%m-%dT%H:%M:%S")
    END=$(date "+%Y-%m-%dT%H:%M:%S")
    ;;
  4)
    read -p "请输入开始日期 (YYYY-MM-DD): " SD
    read -p "请输入结束日期 (YYYY-MM-DD): " ED
    START="${SD}T00:00:00"
    END="${ED}T23:59:59"
    ;;
  *)
    echo "无效选项，退出。"
    exit 1
    ;;
esac

echo
echo "统计时间范围："
echo "  从：$START"
echo "  到：$END"
echo

# ==============================
# log 文件准备
# ==============================
if [[ $LOG_MODE -eq 1 ]]; then
  TS=$(date "+%Y-%m-%d_%H-%M-%S")
  LOG_FILE="slurm_job_usage_${TS}.log"
  echo "日志模式开启，结果将写入：$LOG_FILE"
  echo
fi

# ==============================
# 核心统计（你的 awk 原样保留）
# ==============================
CMD="sacct -S \"$START\" -E \"$END\" \
  -o JobID,User,AllocCPUS,ReqMem,MaxRSS,Elapsed,TotalCPU,State -P | awk -F'|' '$(sed "s/'/'\\\\''/g" <<'AWK'
BEGIN {
    printf "%-14s %-10s %5s %10s %10s %7s %7s\n",
           "JobID","User","CPU","ReqMem","MaxRSS","Mem%","CPU%"
    printf "%-14s %-10s %5s %10s %10s %7s %7s\n",
           "--------------","----------","-----","----------","----------","-------","-------"
}
NR==1 {next}
$8 != "COMPLETED" {next}

function toGB(val,   n,u) {
    if (val=="") return 0
    n = val+0
    u = substr(val, length(val))
    if (u=="K") return n/1024/1024
    if (u=="M") return n/1024
    if (u=="G") return n
    if (u=="T") return n*1024
    return n
}

function toSec(t, a,n) {
    if (t=="") return 0
    n = split(t,a,":")
    if (n==3) return a[1]*3600 + a[2]*60 + a[3]
    if (n==2) return a[1]*60 + a[2]
    return a[1]
}

$1 !~ /\.batch$/ {
    job=$1
    user[job]=$2
    cpu[job]=$3
    req[job]=$4
    next
}

$1 ~ /\.batch$/ {
    job=$1
    sub(/\.batch$/, "", job)

    alloc = cpu[job]
    if (alloc == 0) next

    reqmem = req[job]
    if (reqmem ~ /Mc$/) {
        sub(/Mc$/, "", reqmem)
        req_gb = reqmem * alloc / 1024
    } else if (reqmem ~ /Mn$/) {
        sub(/Mn$/, "", reqmem)
        req_gb = reqmem / 1024
    } else if (reqmem ~ /Gn$/) {
        sub(/Gn$/, "", reqmem)
        req_gb = reqmem
    } else {
        req_gb = toGB(reqmem)
    }

    rss_gb = toGB($5)
    elapsed = toSec($6)
    totalcpu = toSec($7)
    cpu_util = (elapsed > 0) ? totalcpu / (elapsed * alloc) * 100 : 0

    printf "%-14s %-10s %5d %10.2fGB %10.2fGB %6.1f%% %6.1f%%\n",
           job, user[job], alloc,
           req_gb, rss_gb,
           rss_gb/req_gb*100,
           cpu_util
}

END {
    print ""
    print "字段说明："
    print "  CPU    : 申请的 CPU 线程数"
    print "  ReqMem : 申请内存"
    print "  MaxRSS : 实际使用的最大内存（峰值）"
    print "  Mem%   : MaxRSS / ReqMem"
    print "  CPU%   : TotalCPU / (Elapsed × CPU)"
    print "解读建议："
    print "  - Mem% < 20% 且 CPU% < 50% ：明显 over-request"
    print "  - Mem% > 90%               ：接近内存上限，注意 OOM 风险"
    print "  - CPU% > 90%               ：计算密集型作业"
    print "  - Mem% 高而 CPU% 低        ：内存型 / I-O 型作业"
    print "  - CPU% 高而 Mem% 低        ：计算型作业"
}
AWK
)'"

if [[ $LOG_MODE -eq 1 ]]; then
  eval "$CMD" | tee "$LOG_FILE"
else
  eval "$CMD"
fi
