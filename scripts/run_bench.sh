#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# run_bench.sh - 조건을 돌면서 측정하고 결과를 CSV 한 파일로 모은다
#
# 쓰는 법 (저장소 루트에서 make로 bench_*.ko를 만든 뒤):
#   sudo bash scripts/run_bench.sh              전체 측정
#   sudo bash scripts/run_bench.sh -q           연결 확인용 짧은 측정
#   sudo bash scripts/run_bench.sh -m "rb sl1" -t "1 2 4" -r 3
#   bash scripts/run_bench.sh -h                옵션 설명
#
# 측정 한 번:
#   sync -> dmesg -C -> insmod bench_xx.ko <조건> -> dmesg에서 RESULT 한 줄
#   -> rmmod -> CSV에 한 줄 추가
#
# 측정 틀이 남기는 줄 (harness/harness.c):
#   RESULT,ds,threads,nkeys,search,insert,remove,scan_len,ops,scan_ops,elapsed_ns
# 처리량은 ops / elapsed_ns * 1e9 로 구한다. 실제 경과 시간이 duration_ms보다
# 조금 길게 나오므로 duration_ms로 나누면 안 된다.
#
# 반복(rep)을 가장 바깥에서 돈다. 한 바퀴가 모든 조건과 구현을 한 번씩
# 재므로, 시간에 따라 VM 상태가 변해도 모든 구현에 고르게 섞인다.
#
# 문제가 생기면 바로 멈추고 커널 로그를 CSV 옆의 .fail.log에 남긴다:
#   - insmod 또는 rmmod 실패
#   - 커널 로그에 Oops, BUG, WARNING 같은 줄이 있음
#   - RESULT 줄이 없거나 요청한 조건과 다름
#   - 구현이 ds_ops 규칙에 없는 값을 돌려줌 (errors가 0이 아님)
#
# 범위 탐색 실험(scan_threads, scan_len)은 측정 틀 5단계가 들어오면 추가한다.
# scan_len, scan_ops 칸은 지금도 CSV에 그대로 옮긴다.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

# 기본 조건 (docs/index.html의 실험 설계)
DEF_NKEYS="10000 100000 1000000"
DEF_THREADS="1 2 4 6 8"              # 주된 비교는 6까지, 8은 참고 값
DEF_MIXES="100:0 90:5 50:25 0:50"   # 탐색:삽입. 나머지가 삭제
DEF_REPS=5
DEF_DURATION_MS=3000

# -q 일 때의 조건
QUICK_NKEYS="10000"
QUICK_THREADS="1 2"
QUICK_MIXES="100:0 50:25"
QUICK_REPS=1
QUICK_DURATION_MS=1000

# 커널 로그에 이런 줄이 있으면 측정을 믿을 수 없다
BAD_RE='Oops|BUG:|WARNING:|Call [Tt]race|Unable to handle kernel|Kernel panic'
BAD_RE="$BAD_RE|soft lockup|self-detected stall|detected stalls|unknown parameter"

CSV_HEADER="ds,threads,nkeys,search,insert,remove,scan_len,ops,scan_ops,elapsed_ns,rep,ops_per_sec"

MODULES=""
NKEYS=""
THREADS=""
MIXES=""
REPS=""
DURATION_MS=""
OUT=""
QUICK=0

CUR=""      # insmod를 시도한 모듈. 비어 있지 않으면 끝날 때 내린다
KEEP=0      # 1이면 커널 상태가 이상하므로 rmmod를 시도하지 않는다
DONE=0
TOTAL=0
INFO_FILE=""
FAIL_LOG=""

usage() {
    cat <<EOF
Usage: sudo bash $0 [options]

  -m LIST  implementations to run, e.g. "dummy rb rbw sl1"
           (default: every bench_*.ko in $ROOT)
  -n LIST  nkeys values            (default: "$DEF_NKEYS")
  -t LIST  thread counts           (default: "$DEF_THREADS")
  -x LIST  mixes as search:insert  (default: "$DEF_MIXES")
           the rest is remove: 90:5 means 90% search, 5% insert, 5% remove
  -r N     repetitions             (default: $DEF_REPS)
  -d MS    duration_ms per run     (default: $DEF_DURATION_MS)
  -o FILE  output CSV              (default: results/bench_<date>_<time>.csv)
  -q       quick smoke test: nkeys "$QUICK_NKEYS", threads "$QUICK_THREADS",
           mixes "$QUICK_MIXES", $QUICK_REPS repetition, $QUICK_DURATION_MS ms,
           output under /tmp. Other options still override these.
  -h       show this help

Thread counts above the number of online CPUs are skipped.
Build the modules first with: make
EOF
}

die() {
    echo "[STOP] $*" >&2
    exit 1
}

note() {
    echo "[info] $*"
}

is_uint() {
    [[ $1 =~ ^[0-9]+$ ]]
}

is_loaded() {
    lsmod | awk -v m="$1" 'NR > 1 && $1 == m { found = 1 } END { exit !found }'
}

# sudo로 돌려도 결과 파일은 원래 사용자의 것으로 남긴다
give_back() {
    if [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
        chown "$SUDO_UID:$SUDO_GID" "$@" 2>/dev/null || true
    fi
}

git_commit() {
    local c=""

    if command -v git >/dev/null 2>&1; then
        if [ -n "${SUDO_USER:-}" ] && command -v sudo >/dev/null 2>&1; then
            c=$(sudo -u "$SUDO_USER" git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) || c=""
        else
            c=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) || c=""
        fi
    fi
    echo "${c:-unknown}"
}

cleanup() {
    local rc=$?

    trap - EXIT
    if [ -n "$CUR" ] && [ "$KEEP" -eq 0 ] && is_loaded "$CUR"; then
        rmmod "$CUR" || echo "[STOP] could not rmmod $CUR; reboot before the next run" >&2
    fi
    if [ -n "$OUT" ]; then
        for f in "$OUT" "$INFO_FILE" "$FAIL_LOG"; do
            if [ -n "$f" ] && [ -e "$f" ]; then
                give_back "$f"
            fi
        done
    fi
    exit "$rc"
}

# 커널 로그를 남기고 멈춘다. 인자 하나가 설명 한 줄이다
stop_with_log() {
    local msg

    dmesg >"$FAIL_LOG" 2>/dev/null || true
    for msg in "$@"; do
        echo "[STOP] $msg" >&2
    done
    echo "[STOP] kernel log saved to $FAIL_LOG" >&2
    exit 1
}

# 측정 한 번. $1 구현  $2 nkeys  $3 threads  $4 search_pct  $5 insert_pct  $6 rep
run_one() {
    local ds=$1 nk=$2 th=$3 se=$4 ins=$5 rep=$6
    local rem=$((100 - se - ins))
    local mod="bench_$ds"
    local cond="nkeys=$nk threads=$th mix=$se/$ins/$rem"
    local log line nlines errs tput v
    local f_tag f_ds f_th f_nk f_se f_ins f_rem f_sl f_ops f_sops f_el f_extra

    sync
    dmesg -C
    CUR=$mod
    if ! insmod "$ROOT/$mod.ko" nthreads="$th" nkeys="$nk" \
            duration_ms="$DURATION_MS" search_pct="$se" insert_pct="$ins"; then
        stop_with_log "insmod $mod failed ($cond)"
    fi

    log=$(dmesg)
    if grep -Eq "$BAD_RE" <<<"$log"; then
        KEEP=1
        stop_with_log "kernel reported a problem while $mod ran ($cond)" \
            "$mod is left loaded: reboot before measuring again"
    fi

    nlines=$(grep -c 'RESULT,' <<<"$log" || true)
    if [ "$nlines" -ne 1 ]; then
        stop_with_log "expected 1 RESULT line from $mod, found $nlines ($cond)"
    fi
    line=$(grep -o 'RESULT,.*' <<<"$log")
    IFS=, read -r f_tag f_ds f_th f_nk f_se f_ins f_rem f_sl f_ops f_sops f_el f_extra <<<"$line"

    if [ "$f_tag" != "RESULT" ] || [ -z "$f_ds" ] || [ -n "$f_extra" ]; then
        stop_with_log "malformed RESULT line: $line"
    fi
    for v in "$f_th" "$f_nk" "$f_se" "$f_ins" "$f_rem" "$f_sl" "$f_ops" "$f_sops" "$f_el"; do
        if ! is_uint "$v"; then
            stop_with_log "malformed RESULT line: $line"
        fi
    done
    if [ "$f_el" -eq 0 ]; then
        stop_with_log "elapsed_ns is 0: $line"
    fi
    if [ "$f_th" -ne "$th" ] || [ "$f_nk" -ne "$nk" ] || [ "$f_se" -ne "$se" ] ||
            [ "$f_ins" -ne "$ins" ] || [ "$f_rem" -ne "$rem" ]; then
        stop_with_log "RESULT does not match the request ($cond): $line"
    fi

    # 측정 틀의 확인용 줄: "bench: <ds>: insert_ok=.. remove_ok=.. errors=.. size=.."
    errs=$(awk 'match($0, /errors=[0-9]+/) {
        print substr($0, RSTART + 7, RLENGTH - 7); exit }' <<<"$log")
    if [ -n "$errs" ] && [ "$errs" -ne 0 ]; then
        stop_with_log "$mod returned values outside the ds_ops rules $errs times ($cond)"
    fi

    if ! rmmod "$mod"; then
        KEEP=1
        stop_with_log "rmmod $mod failed ($cond): reboot before measuring again"
    fi
    CUR=""

    log=$(dmesg)
    if grep -Eq "$BAD_RE" <<<"$log"; then
        stop_with_log "kernel reported a problem while unloading $mod ($cond)" \
            "reboot before measuring again"
    fi

    tput=$(awk -v o="$f_ops" -v e="$f_el" 'BEGIN { printf "%.0f", o / e * 1e9 }')
    echo "$f_ds,$f_th,$f_nk,$f_se,$f_ins,$f_rem,$f_sl,$f_ops,$f_sops,$f_el,$rep,$tput" >>"$OUT"

    DONE=$((DONE + 1))
    printf '[%d/%d] %-6s nkeys=%-8s threads=%-2s mix=%s/%s/%s rep=%s  %s ops/s\n' \
        "$DONE" "$TOTAL" "$f_ds" "$nk" "$th" "$se" "$ins" "$rem" "$rep" "$tput"
}

while getopts ":m:n:t:x:r:d:o:qh" opt; do
    case $opt in
    m) MODULES=$OPTARG ;;
    n) NKEYS=$OPTARG ;;
    t) THREADS=$OPTARG ;;
    x) MIXES=$OPTARG ;;
    r) REPS=$OPTARG ;;
    d) DURATION_MS=$OPTARG ;;
    o) OUT=$OPTARG ;;
    q) QUICK=1 ;;
    h)
        usage
        exit 0
        ;;
    :) die "option -$OPTARG needs a value (see -h)" ;;
    *) die "unknown option -$OPTARG (see -h)" ;;
    esac
done
shift $((OPTIND - 1))
if [ $# -ne 0 ]; then
    die "unexpected argument: $1 (see -h)"
fi

if [ "$QUICK" -eq 1 ]; then
    : "${NKEYS:=$QUICK_NKEYS}" "${THREADS:=$QUICK_THREADS}" "${MIXES:=$QUICK_MIXES}"
    : "${REPS:=$QUICK_REPS}" "${DURATION_MS:=$QUICK_DURATION_MS}"
else
    : "${NKEYS:=$DEF_NKEYS}" "${THREADS:=$DEF_THREADS}" "${MIXES:=$DEF_MIXES}"
    : "${REPS:=$DEF_REPS}" "${DURATION_MS:=$DEF_DURATION_MS}"
fi

# ---- 입력 확인 ----

for v in $NKEYS; do
    if ! is_uint "$v" || [ "$v" -lt 1 ]; then
        die "bad nkeys value: $v"
    fi
done
for v in $THREADS; do
    if ! is_uint "$v" || [ "$v" -lt 1 ]; then
        die "bad thread count: $v"
    fi
done
for v in $MIXES; do
    if ! [[ $v =~ ^([0-9]+):([0-9]+)$ ]] ||
            [ $((BASH_REMATCH[1] + BASH_REMATCH[2])) -gt 100 ]; then
        die "bad mix '$v': use search:insert with a sum of at most 100"
    fi
done
if ! is_uint "$REPS" || [ "$REPS" -lt 1 ]; then
    die "bad repetition count: $REPS"
fi
if ! is_uint "$DURATION_MS" || [ "$DURATION_MS" -lt 1 ]; then
    die "bad duration_ms: $DURATION_MS"
fi

if [ "$(id -u)" -ne 0 ]; then
    die "needs root for insmod, rmmod and dmesg -C: run with sudo"
fi
for c in insmod rmmod lsmod modinfo dmesg awk getconf sync; do
    if ! command -v "$c" >/dev/null 2>&1; then
        die "missing command: $c"
    fi
done

# ---- 돌릴 구현 ----

mods=()
if [ -z "$MODULES" ]; then
    for f in "$ROOT"/bench_*.ko; do
        if [ -e "$f" ]; then
            b=${f##*/}
            b=${b%.ko}
            mods+=("${b#bench_}")
        fi
    done
    if [ ${#mods[@]} -eq 0 ]; then
        die "no bench_*.ko in $ROOT: run make first"
    fi
else
    for m in $MODULES; do
        m=${m##*/}
        m=${m%.ko}
        m=${m#bench_}
        if [ ! -f "$ROOT/bench_$m.ko" ]; then
            die "bench_$m.ko not found in $ROOT: run make first"
        fi
        mods+=("$m")
    done
fi

for m in "${mods[@]}"; do
    params=$(modinfo -p "$ROOT/bench_$m.ko" | sed 's/:.*//')
    for p in nthreads nkeys duration_ms search_pct insert_pct; do
        if ! grep -qx "$p" <<<"$params"; then
            die "bench_$m.ko has no '$p' parameter (old build?): git pull, then make"
        fi
    done
    if is_loaded "bench_$m"; then
        die "bench_$m is already loaded: sudo rmmod bench_$m, or reboot"
    fi
done

# ---- 스레드 수: 온라인 CPU 수를 넘으면 건너뛴다 ----

NCPU=$(getconf _NPROCESSORS_ONLN)
run_threads=()
for t in $THREADS; do
    if [ "$t" -gt "$NCPU" ]; then
        note "skipping threads=$t (only $NCPU online CPUs)"
    else
        run_threads+=("$t")
    fi
done
if [ ${#run_threads[@]} -eq 0 ]; then
    die "no thread count fits $NCPU online CPUs"
fi

# ---- 결과 파일 ----

if [ -z "$OUT" ]; then
    stamp=$(date +%Y%m%d_%H%M%S)
    if [ "$QUICK" -eq 1 ]; then
        OUT="/tmp/bench_quick_$stamp.csv"
    else
        mkdir -p "$ROOT/results"
        give_back "$ROOT/results"
        OUT="$ROOT/results/bench_$stamp.csv"
    fi
fi
case $OUT in
*.csv) ;;
*) die "output file must end in .csv: $OUT" ;;
esac
if [ -e "$OUT" ]; then
    die "$OUT already exists: choose another name with -o"
fi
INFO_FILE="${OUT%.csv}.info"
FAIL_LOG="${OUT%.csv}.fail.log"

n_nkeys=0
for v in $NKEYS; do
    n_nkeys=$((n_nkeys + 1))
done
n_mixes=0
for v in $MIXES; do
    n_mixes=$((n_mixes + 1))
done
TOTAL=$((REPS * n_nkeys * n_mixes * ${#run_threads[@]} * ${#mods[@]}))
est=$((TOTAL * (DURATION_MS + 500) / 1000))

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 그래프에 적을 측정 환경
{
    echo "date=$(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "kernel=$(uname -r)"
    echo "arch=$(uname -m)"
    echo "online_cpus=$NCPU"
    echo "commit=$(git_commit)"
    echo "modules=${mods[*]}"
    echo "nkeys=$NKEYS"
    echo "threads=${run_threads[*]}"
    echo "mixes=$MIXES"
    echo "reps=$REPS"
    echo "duration_ms=$DURATION_MS"
} >"$INFO_FILE"
echo "$CSV_HEADER" >"$OUT"

echo "run_bench: implementations: ${mods[*]}"
echo "run_bench: nkeys=[$NKEYS] threads=[${run_threads[*]}] mixes=[$MIXES]"
echo "run_bench: reps=$REPS duration_ms=$DURATION_MS online_cpus=$NCPU"
echo "run_bench: $TOTAL runs, at least $((est / 60)) min $((est % 60)) s"
echo "run_bench: writing $OUT"

# ---- 측정 ----

for ((rep = 1; rep <= REPS; rep++)); do
    for nk in $NKEYS; do
        for mix in $MIXES; do
            se=${mix%%:*}
            ins=${mix##*:}
            for th in "${run_threads[@]}"; do
                for ds in "${mods[@]}"; do
                    run_one "$ds" "$nk" "$th" "$se" "$ins" "$rep"
                done
            done
        done
    done
done

echo "DONE: $DONE runs -> $OUT"
