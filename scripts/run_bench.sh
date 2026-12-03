#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# run_bench.sh - 조건을 돌면서 측정하고 결과를 CSV 한 파일로 모은다
#
# 쓰는 법 (저장소 루트에서 make로 bench_*.ko를 만든 뒤):
#   sudo bash scripts/run_bench.sh              전체 측정
#   sudo bash scripts/run_bench.sh -q           연결 확인용 짧은 측정
#   sudo bash scripts/run_bench.sh -m "rb sl1" -t "1 2 4" -r 3
#   sudo bash scripts/run_bench.sh -R           범위 탐색 실험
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
#   - 끝난 횟수가 계획한 횟수와 다름
#
# 분석용 카운터를 켠 빌드(예: v2의 make SL2_STATS=1)는 destroy에서
# "STAT,<ds>,키=값,..." 줄을 남긴다. 세는 데 시간이 들어서 그 처리량은 보통
# 빌드와 견줄 수 없다. 그래서 그런 모듈이 있으면 재기 전에 멈춘다. 카운터의
# 비용을 재려고 일부러 돌릴 때는 -c를 주고, 그때는 .info에 counters= 줄이 남는다.
# 카운터 값을 모으는 일은 이 스크립트가 하지 않는다.
#
# 모듈이 지금의 소스로 빌드된 것인지도 본다. 돌릴 모듈이 쓰는 소스 가운데 그
# 모듈보다 나중에 바뀐 파일이 있으면 재기 전에 멈춘다 (소스를 받고 make를 잊은
# 경우). 옛 빌드를 일부러 잴 때는 -f를 주고, 그때는 .info에
# changed_since_build= 줄이 남는다.
#
# 범위 탐색 실험: -s 로 스캔 길이를 주면 그 조건에서는 스캔 스레드 하나가
# 워커와 함께 돈다 (scan_threads=1 scan_len=<길이>). 스캔 스레드는 워커 수에
# 들어가지 않으므로 CPU가 하나 더 필요하다. 길이 0은 스캔 스레드 없이 재는
# 기준 조건이다. 스캔이 쓰기를 얼마나 늦추는지 보려면 0을 같이 넣어서 같은
# 바퀴 안에서 잰다. -R 은 범위 탐색 실험의 조건을 한 번에 고른다.
# 스캔 횟수는 RESULT의 scan_ops 칸으로 나오고 CSV에 그대로 옮긴다.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

# 기본 조건 (docs/index.html의 실험 설계)
DEF_NKEYS="10000 100000 1000000"
DEF_THREADS="1 2 4 6 8"              # 주된 비교는 6까지, 8은 참고 값
DEF_MIXES="100:0 90:5 50:25 0:50"   # 탐색:삽입. 나머지가 삭제
DEF_REPS=5
DEF_DURATION_MS=3000
DEF_SCANS="0"                       # 스캔 길이. 0은 스캔 스레드 없음

# -R 일 때의 조건: 쓰기만 하는 워커 + 스캔 스레드 1개 (docs/part-A-harness.md)
RANGE_THREADS="1 2 4"               # 쓰기 스레드 수
RANGE_MIXES="0:50"
RANGE_SCANS="0 100 1000"            # 0은 스캔 없이 잰 기준

# -q 일 때의 조건
QUICK_NKEYS="10000"
QUICK_THREADS="1 2"
QUICK_MIXES="100:0 50:25"
QUICK_REPS=1
QUICK_DURATION_MS=1000
QUICK_RANGE_SCANS="0 100"           # -q -R

# 커널 로그에 이런 줄이 있으면 측정을 믿을 수 없다
BAD_RE='Oops|BUG:|WARNING:|Call [Tt]race|Unable to handle kernel|Kernel panic'
BAD_RE="$BAD_RE|soft lockup|self-detected stall|detected stalls|unknown parameter"

CSV_HEADER="ds,threads,nkeys,search,insert,remove,scan_len,ops,scan_ops,elapsed_ns,rep,ops_per_sec"
# 카운터를 켠 빌드가 남기는 줄. 다른 낱말의 끝부분(예: XSTAT,)은 고르지 않는다
STAT_RE='\bSTAT,'

MODULES=""
NKEYS=""
THREADS=""
MIXES=""
REPS=""
DURATION_MS=""
SCANS=""
OUT=""
QUICK=0
RANGE=0
SCAN_MODE=0     # 1이면 스캔 스레드를 쓰는 조건이 하나라도 있다

CUR=""      # insmod를 시도한 모듈. 비어 있지 않으면 끝날 때 내린다
KEEP=0      # 1이면 커널 상태가 이상하므로 rmmod를 시도하지 않는다
DONE=0
TOTAL=0
INFO_FILE=""
FAIL_LOG=""
ALLOW_COUNTERS=0    # -c: 카운터를 켠 빌드도 잰다
ALLOW_STALE=0       # -f: 빌드한 뒤에 소스가 바뀐 모듈도 잰다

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
  -s LIST  scan lengths            (default: "$DEF_SCANS")
           a length above 0 adds one range-scan thread next to the workers
           (scan_threads=1 scan_len=N); 0 runs without it, as the baseline
  -R       range-scan experiment: threads "$RANGE_THREADS", mixes "$RANGE_MIXES",
           scan lengths "$RANGE_SCANS", output results/scan_<date>_<time>.csv.
           Other options still override these.
  -o FILE  output CSV              (default: results/bench_<date>_<time>.csv)
  -q       quick smoke test: nkeys "$QUICK_NKEYS", threads "$QUICK_THREADS",
           mixes "$QUICK_MIXES", $QUICK_REPS repetition, $QUICK_DURATION_MS ms,
           output under /tmp. Other options still override these.
           With -R: mixes "$RANGE_MIXES", scan lengths "$QUICK_RANGE_SCANS".
  -c       also run modules built with counters on (see below)
  -f       also run modules that are older than their sources (see below)
  -h       show this help

Thread counts above the number of online CPUs are skipped. The scan thread
needs a CPU of its own, so a scan run with N workers needs N + 1 online CPUs.
A module built with counters on (it logs a STAT line) is refused: counting
costs time, so its throughput cannot be compared with a normal build.
Pass -c to measure such a build on purpose; .info then gets a counters= line.
A module that is older than one of its sources is refused too: it is not the
code in this tree, so the commit in .info would be wrong. Run make, or pass -f
to measure the old build on purpose; .info then gets a changed_since_build= line.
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

# 옵션으로 받은 수. 아홉 자리까지만 받아서 산술이 넘치지 않게 한다
is_num() {
    [[ $1 =~ ^[0-9]{1,9}$ ]]
}

# 수의 목록을 확인하고 10진수로 고쳐서 돌려준다. $1 이름  $2 가장 작은 값  $3 목록
# bash의 산술은 08, 09처럼 0이 앞에 붙은 수를 잘못된 8진수로 보고, 오류를 내면서
# 그 자리의 반복문만 빠져나온다. 그래서 받은 수는 10#으로 읽어 고쳐 둔다
num_list() {
    local what=$1 min=$2 v out=""

    for v in $3; do
        if ! is_num "$v" || [ "$((10#$v))" -lt "$min" ]; then
            die "bad $what: $v"
        fi
        out+="${out:+ }$((10#$v))"
    done
    echo "$out"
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

# sudo로 돌렸으면 원래 사용자로 git을 부른다 (root는 남의 저장소라고 거부당한다)
repo_git() {
    if [ -n "${SUDO_USER:-}" ] && command -v sudo >/dev/null 2>&1; then
        sudo -u "$SUDO_USER" git -C "$ROOT" "$@"
    else
        git -C "$ROOT" "$@"
    fi
}

git_commit() {
    local c=""

    if command -v git >/dev/null 2>&1; then
        c=$(repo_git rev-parse --short HEAD 2>/dev/null) || c=""
    fi
    echo "${c:-unknown}"
}

# 빌드에 들어가는 파일에 커밋하지 않은 변경이 있는가: clean, modified, unknown
tree_state() {
    local s

    if ! command -v git >/dev/null 2>&1 ||
            ! s=$(repo_git status --porcelain -- Makefile harness include ds 2>/dev/null); then
        echo unknown
    elif [ -n "$s" ]; then
        echo modified
    else
        echo clean
    fi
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

# 워커 $1개와 스캔 길이 $2가 온라인 CPU에 들어가는가.
# 스캔 스레드는 워커와 따로 CPU 하나를 쓴다
scan_fits() {
    [ "$2" -eq 0 ] || [ $(($1 + 1)) -le "$NCPU" ]
}

# 측정 한 번. $1 구현  $2 nkeys  $3 threads  $4 search_pct  $5 insert_pct  $6 rep
# $7 스캔 길이 (0이면 스캔 스레드 없음)
run_one() {
    local ds=$1 nk=$2 th=$3 se=$4 ins=$5 rep=$6 sl=$7
    local rem=$((100 - se - ins))
    local mod="bench_$ds"
    local cond="nkeys=$nk threads=$th mix=$se/$ins/$rem"
    local log line nlines errs tput stput v
    local f_tag f_ds f_th f_nk f_se f_ins f_rem f_sl f_ops f_sops f_el f_extra
    local -a args

    args=(nthreads="$th" nkeys="$nk" duration_ms="$DURATION_MS"
          search_pct="$se" insert_pct="$ins")
    if [ "$sl" -gt 0 ]; then
        args+=(scan_threads=1 scan_len="$sl")
        cond="$cond scan_len=$sl"
    fi

    sync
    dmesg -C
    CUR=$mod
    if ! insmod "$ROOT/$mod.ko" "${args[@]}"; then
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
            [ "$f_ins" -ne "$ins" ] || [ "$f_rem" -ne "$rem" ] ||
            [ "$f_sl" -ne "$sl" ]; then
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

    # 카운터를 켠 빌드는 destroy에서 STAT 줄을 남긴다. 시작할 때 모듈 파일에서
    # 알아보지 못했어도 여기서 잡는다. 이 측정은 CSV에 넣지 않는다
    if [ "$ALLOW_COUNTERS" -eq 0 ] && grep -q "$STAT_RE" <<<"$log"; then
        stop_with_log "bench_$ds logged a STAT line: it was built with counters on ($cond)" \
            "its throughput cannot be compared with a normal build" \
            "rebuild with: make   (or pass -c to measure it anyway)"
    fi

    tput=$(awk -v o="$f_ops" -v e="$f_el" 'BEGIN { printf "%.0f", o / e * 1e9 }')
    echo "$f_ds,$f_th,$f_nk,$f_se,$f_ins,$f_rem,$f_sl,$f_ops,$f_sops,$f_el,$rep,$tput" >>"$OUT"

    DONE=$((DONE + 1))
    if [ "$SCAN_MODE" -eq 0 ]; then
        printf '[%d/%d] %-6s nkeys=%-8s threads=%-2s mix=%s/%s/%s rep=%s  %s ops/s\n' \
            "$DONE" "$TOTAL" "$f_ds" "$nk" "$th" "$se" "$ins" "$rem" "$rep" "$tput"
        return 0
    fi
    # 스캔 스레드가 있으면 초당 스캔 횟수도 같이 보여 준다
    stput="-"
    if [ "$sl" -gt 0 ]; then
        stput=$(awk -v o="$f_sops" -v e="$f_el" 'BEGIN { printf "%.0f", o / e * 1e9 }')
    fi
    printf '[%d/%d] %-6s nkeys=%-8s threads=%-2s mix=%s/%s/%s scan_len=%-5s rep=%s' \
        "$DONE" "$TOTAL" "$f_ds" "$nk" "$th" "$se" "$ins" "$rem" "$sl" "$rep"
    printf '  %s ops/s  %s scans/s\n' "$tput" "$stput"
}

while getopts ":m:n:t:x:r:d:s:o:qRcfh" opt; do
    case $opt in
    m) MODULES=$OPTARG ;;
    n) NKEYS=$OPTARG ;;
    t) THREADS=$OPTARG ;;
    x) MIXES=$OPTARG ;;
    r) REPS=$OPTARG ;;
    d) DURATION_MS=$OPTARG ;;
    s) SCANS=$OPTARG ;;
    o) OUT=$OPTARG ;;
    q) QUICK=1 ;;
    R) RANGE=1 ;;
    c) ALLOW_COUNTERS=1 ;;
    f) ALLOW_STALE=1 ;;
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

# 직접 준 옵션이 가장 먼저고, 그다음 -R, 그다음 -q, 마지막이 기본 조건이다
if [ "$RANGE" -eq 1 ]; then
    : "${MIXES:=$RANGE_MIXES}"
    if [ "$QUICK" -eq 1 ]; then
        : "${SCANS:=$QUICK_RANGE_SCANS}"
    else
        : "${THREADS:=$RANGE_THREADS}" "${SCANS:=$RANGE_SCANS}"
    fi
fi
if [ "$QUICK" -eq 1 ]; then
    : "${NKEYS:=$QUICK_NKEYS}" "${THREADS:=$QUICK_THREADS}" "${MIXES:=$QUICK_MIXES}"
    : "${REPS:=$QUICK_REPS}" "${DURATION_MS:=$QUICK_DURATION_MS}"
else
    : "${NKEYS:=$DEF_NKEYS}" "${THREADS:=$DEF_THREADS}" "${MIXES:=$DEF_MIXES}"
    : "${REPS:=$DEF_REPS}" "${DURATION_MS:=$DEF_DURATION_MS}"
fi
: "${SCANS:=$DEF_SCANS}"

# ---- 입력 확인 ----

# 확인한 수는 10진수로 고쳐서 둔다 (08 -> 8). 아래에서는 고친 값만 쓴다
NKEYS=$(num_list "nkeys value" 1 "$NKEYS")
THREADS=$(num_list "thread count" 1 "$THREADS")
mixes=""
for v in $MIXES; do
    if ! [[ $v =~ ^([0-9]{1,9}):([0-9]{1,9})$ ]] ||
            [ $((10#${BASH_REMATCH[1]} + 10#${BASH_REMATCH[2]})) -gt 100 ]; then
        die "bad mix '$v': use search:insert with a sum of at most 100"
    fi
    mixes+="${mixes:+ }$((10#${BASH_REMATCH[1]})):$((10#${BASH_REMATCH[2]}))"
done
MIXES=$mixes
if ! is_num "$REPS" || [ "$((10#$REPS))" -lt 1 ]; then
    die "bad repetition count: $REPS"
fi
REPS=$((10#$REPS))
if ! is_num "$DURATION_MS" || [ "$((10#$DURATION_MS))" -lt 1 ]; then
    die "bad duration_ms: $DURATION_MS"
fi
DURATION_MS=$((10#$DURATION_MS))
if [ -z "${SCANS// /}" ]; then
    die "no scan length given: use -s \"0\" to run without a scan thread"
fi
SCANS=$(num_list "scan length" 0 "$SCANS")
for v in $SCANS; do
    if [ "$v" -gt 0 ]; then
        SCAN_MODE=1
    fi
done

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
    need="nthreads nkeys duration_ms search_pct insert_pct"
    if [ "$SCAN_MODE" -eq 1 ]; then
        need="$need scan_threads scan_len"
    fi
    for p in $need; do
        if ! grep -qx "$p" <<<"$params"; then
            die "bench_$m.ko has no '$p' parameter (old build?): git pull, then make"
        fi
    done
    if is_loaded "bench_$m"; then
        die "bench_$m is already loaded: sudo rmmod bench_$m, or reboot"
    fi
done

# ---- 카운터를 켠 빌드인가 ----
# 카운터를 켠 모듈에는 destroy가 찍는 "STAT,<ds>," 글자가 들어 있다

counters=()
for m in "${mods[@]}"; do
    if grep -aq "STAT,$m," "$ROOT/bench_$m.ko"; then
        counters+=("$m")
    fi
done
if [ ${#counters[@]} -gt 0 ]; then
    if [ "$ALLOW_COUNTERS" -eq 0 ]; then
        echo "[STOP] built with counters on: ${counters[*]} (the module logs a STAT line)" >&2
        echo "[STOP] counting costs time: its throughput cannot be compared with a normal one" >&2
        die "rebuild with: make   (or pass -c to measure it anyway)"
    fi
    note "counters are on in: ${counters[*]}"
    note "do not compare this throughput with a normal build"
fi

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

# 스캔 스레드까지 들어가는 (스레드 수, 스캔 길이) 짝의 개수
n_pairs=0
for t in "${run_threads[@]}"; do
    skipped=0
    for s in $SCANS; do
        if scan_fits "$t" "$s"; then
            n_pairs=$((n_pairs + 1))
        else
            skipped=1
        fi
    done
    if [ "$skipped" -eq 1 ]; then
        note "skipping threads=$t with a scan thread (needs $((t + 1)) CPUs, $NCPU online)"
    fi
done
if [ "$n_pairs" -eq 0 ]; then
    die "no thread count leaves a CPU for the scan thread ($NCPU online CPUs)"
fi

# ---- 결과 파일 ----

if [ -z "$OUT" ]; then
    stamp=$(date +%Y%m%d_%H%M%S)
    prefix=bench
    if [ "$RANGE" -eq 1 ]; then
        prefix=scan
    fi
    if [ "$QUICK" -eq 1 ]; then
        OUT="/tmp/${prefix}_quick_$stamp.csv"
    else
        mkdir -p "$ROOT/results"
        give_back "$ROOT/results"
        OUT="$ROOT/results/${prefix}_$stamp.csv"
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
TOTAL=$((REPS * n_nkeys * n_mixes * n_pairs * ${#mods[@]}))
if [ "$TOTAL" -eq 0 ]; then
    die "nothing to run: check the lists given with -m, -n, -t and -x"
fi
est=$((TOTAL * (DURATION_MS + 500) / 1000))

# ---- 모듈이 지금의 소스로 빌드됐는가 ----
# .info의 commit은 측정할 때의 HEAD다. 소스를 받거나 고친 뒤 make를 하지 않았으면
# 실제로 재는 코드는 그 커밋이 아니다. 그래서 돌릴 모듈마다, 그 모듈이 쓰는 소스
# 가운데 모듈 파일보다 나중에 바뀐 것이 있는지 본다. 있으면 재기 전에 멈춘다.
# -f를 주면 알리고 .info에 남긴 뒤 잰다.
# 모듈이 쓰는 소스는 Makefile의 "bench_<이름>-objs" 줄에 있는 .c에서 시작해서
# #include "..."를 따라가며 모은다 (같은 폴더, 그다음 include/). 테스트만 쓰는
# 헤더처럼 그 모듈과 상관없는 파일은 세지 않는다. 그런 파일은 바뀌어도 make가
# 모듈을 다시 만들지 않으므로, 세면 make를 해도 계속 멈추게 된다

# local_deps FILE...: 받은 파일과, 거기서 #include "..."로 닿는 저장소 안의 파일
local_deps() {
    local -a queue=("$@")
    local seen=$'\n' f d inc incs cand
    while [ ${#queue[@]} -gt 0 ]; do
        f=${queue[0]}
        queue=("${queue[@]:1}")
        case $seen in
        *$'\n'"$f"$'\n'*) continue ;;
        esac
        seen+="$f"$'\n'
        printf '%s\n' "$f"
        d=${f%/*}
        incs=$(sed -n 's/^[[:space:]]*#[[:space:]]*include[[:space:]]*"\([^"]*\)".*/\1/p' "$f" || true)
        for inc in $incs; do
            for cand in "$d/$inc" "$ROOT/include/$inc"; do
                if [ -f "$cand" ]; then
                    queue+=("$cand")
                    break
                fi
            done
        done
    done
}

changed=""
stale_mod=""
if [ -f "$ROOT/Makefile" ]; then
    for m in "${mods[@]}"; do
        first=()
        objs=$(awk -v want="bench_$m-objs" '$1 == want && $2 ~ /=$/ {
            for (i = 3; i <= NF; i++) print $i }' "$ROOT/Makefile")
        for o in $objs; do
            if [ -f "$ROOT/${o%.o}.c" ]; then
                first+=("$ROOT/${o%.o}.c")
            fi
        done
        if [ ${#first[@]} -eq 0 ]; then
            continue
        fi
        while IFS= read -r f; do
            if [ "$f" -nt "$ROOT/bench_$m.ko" ]; then
                changed=${f#"$ROOT"/}
                stale_mod=$m
                break 2
            fi
        done <<<"$(local_deps "${first[@]}")"
    done
fi
if [ -n "$changed" ]; then
    if [ "$ALLOW_STALE" -eq 0 ]; then
        echo "[STOP] $changed changed after bench_$stale_mod.ko was built" >&2
        echo "[STOP] the module is not the code in this tree: the commit in .info would be wrong" >&2
        die "rebuild with: make   (or pass -f to measure the old build anyway)"
    fi
    note "$changed changed after bench_$stale_mod.ko was built"
    note "measuring the old build anyway (-f): the commit in .info is not the code that runs"
fi
# 이번에 돌릴 모듈 가운데 가장 먼저 빌드된 것의 시각도 적어 둔다
oldest=""
for m in "${mods[@]}"; do
    if [ -z "$oldest" ] || [ "$ROOT/bench_$m.ko" -ot "$oldest" ]; then
        oldest="$ROOT/bench_$m.ko"
    fi
done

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
    echo "tree=$(tree_state)"
    echo "modules=${mods[*]}"
    echo "modules_built=$(date -r "$oldest" '+%Y-%m-%d %H:%M:%S %z')"
    if [ -n "$changed" ]; then
        echo "changed_since_build=$changed"
    fi
    if [ ${#counters[@]} -gt 0 ]; then
        echo "counters=${counters[*]}"
    fi
    echo "nkeys=$NKEYS"
    echo "threads=${run_threads[*]}"
    echo "mixes=$MIXES"
    echo "reps=$REPS"
    echo "duration_ms=$DURATION_MS"
    if [ "$SCAN_MODE" -eq 1 ]; then
        echo "scan_lens=$SCANS"
    fi
} >"$INFO_FILE"
echo "$CSV_HEADER" >"$OUT"

echo "run_bench: implementations: ${mods[*]}"
echo "run_bench: nkeys=[$NKEYS] threads=[${run_threads[*]}] mixes=[$MIXES]"
if [ "$SCAN_MODE" -eq 1 ]; then
    echo "run_bench: scan_lens=[$SCANS] (0 = no scan thread)"
fi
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
                for sl in $SCANS; do
                    if ! scan_fits "$th" "$sl"; then
                        continue
                    fi
                    for ds in "${mods[@]}"; do
                        run_one "$ds" "$nk" "$th" "$se" "$ins" "$rep" "$sl"
                    done
                done
            done
        done
    done
done

# 반복문이 중간에 빠져나와도 정상 종료로 보이지 않게 한다
if [ "$DONE" -ne "$TOTAL" ]; then
    die "only $DONE of $TOTAL runs finished: the results in $OUT are incomplete"
fi
echo "DONE: $DONE runs -> $OUT"
