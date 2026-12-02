#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# sl2_stats.sh - v2 재시도 카운터를 조건별로 모아 CSV로 남긴다
#
# 쓰는 법 (저장소 루트에서):
#   make SL2_STATS=1                 카운터를 켠 빌드
#   sudo bash scripts/sl2_stats.sh   수집
#   make                             끝나면 카운터 없는 빌드로 되돌린다
#   bash scripts/sl2_stats.sh -h     옵션 설명
#   bash scripts/sl2_stats.sh -S results/sl2_stats_....csv
#                                    측정 없이 원본 CSV에서 요약만 다시 만든다
#
# 측정 한 번:
#   sync -> dmesg -C -> insmod bench_sl2.ko <조건> -> rmmod
#   -> dmesg에서 RESULT, bench:, STAT 세 줄을 읽어 CSV에 한 줄 추가
#
# 읽는 줄:
#   RESULT,ds,threads,nkeys,search,insert,remove,scan_len,ops,scan_ops,elapsed_ns
#   bench: sl2: insert_ok=.. remove_ok=.. errors=.. size=.. scan_keys=..
#   STAT,sl2,insert_retry=..,remove_retry=..,insert_wait_link=..,insert_wait_unlink=..
# STAT 줄은 destroy 가 남기므로 rmmod 뒤에 읽는다.
#
# 남기는 파일 (results/sl2_stats_<날짜>_<시각>):
#   .csv          측정마다 한 줄 (원본)
#   _summary.csv  조건마다 한 줄. "시도 100만 번당 횟수"의 중앙값·최댓값·합산값
#   .info         측정 환경
#   .warn.log     CPU 멈춤 경고가 나온 측정의 커널 로그 (있을 때만)
#
# 시도 횟수는 ops x 비율로 어림한다 (측정 틀이 연산 종류를 난수로 고른다).
#   삽입 시도 = ops x insert / 100, 삭제 시도 = ops x remove / 100
#
# 카운터는 "다시 한 횟수"를 센다. 다시 한 연산의 수가 아니다. 락을 쥔 스레드가
# 잠깐 멈추면(VM에서 vCPU가 밀려날 때) 기다리는 스레드 하나가 수십만 번을
# 돌 수 있어서 측정 한 번의 값이 크게 튄다. 그래서 요약은 반복의 중앙값을
# 앞에 두고 최댓값을 같이 남긴다.
#
# 커널이 "soft lockup"이나 RCU stall 을 알려도 멈추지 않고 그 측정에 표시만
# 한다 (CSV의 stall 칸, .warn.log). 정지 신호가 늦게 도착해 측정이 길어진
# 것이고, 횟수를 시도 수로 나누는 이 분석에는 영향이 없다. 처리량을 재는
# run_bench.sh 는 같은 경고에서 멈춘다. Oops 같은 다른 문제에서는 여기서도 멈춘다.
#
# 카운터를 켠 빌드는 세는 비용이 붙으므로 이 결과의 ops 를 처리량 비교에
# 쓰지 않는다. 처리량은 scripts/run_bench.sh 로 따로 잰다.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

MOD="bench_sl2"

# 기본 조건. nkeys=32는 키가 64개뿐이라 일부러 심하게 부딪치게 한 조건이다
DEF_NKEYS="32 1000 100000"
DEF_THREADS="1 2 4 6 8"
DEF_MIXES="90:5 50:25 0:50"         # 탐색:삽입. 나머지가 삭제
DEF_REPS=3
DEF_DURATION_MS=3000

# CPU 하나가 오래 쉬지 못했다는 경고. 측정은 끝까지 돌았으므로 표시만 한다
STALL_RE='soft lockup|self-detected stall|detected stalls'
# 이런 줄이 있으면 측정을 믿을 수 없다. 위의 경고 줄은 빼고 본다
# ("watchdog: BUG: soft lockup"에도 "BUG:"가 들어 있다)
FATAL_RE='Oops|BUG:|WARNING:|Unable to handle kernel|Kernel panic|unknown parameter'

CSV_HEADER="threads,nkeys,search,insert,remove,rep,ops,elapsed_ns,insert_ok,remove_ok"
CSV_HEADER="$CSV_HEADER,insert_retry,remove_retry,insert_wait_link,insert_wait_unlink,stall"

NKEYS=""
THREADS=""
MIXES=""
REPS=""
DURATION_MS=""
OUT=""
SUM_ONLY=""

LOADED=0    # 1이면 모듈이 올라가 있다. 끝날 때 내린다
KEEP=0      # 1이면 커널 상태가 이상하므로 rmmod를 시도하지 않는다
DONE=0
TOTAL=0
STALLS=0    # CPU 멈춤 경고가 나온 측정 수
SUMMARIZED=0
SUMMARY=""
INFO_FILE=""
FAIL_LOG=""
WARN_LOG=""

usage() {
    cat <<EOF
Usage: sudo bash $0 [options]

  -n LIST  nkeys values            (default: "$DEF_NKEYS")
  -t LIST  thread counts           (default: "$DEF_THREADS")
  -x LIST  mixes as search:insert  (default: "$DEF_MIXES")
           the rest is remove: 90:5 means 90% search, 5% insert, 5% remove
  -r N     repetitions             (default: $DEF_REPS)
  -d MS    duration_ms per run     (default: $DEF_DURATION_MS)
  -o FILE  output CSV              (default: results/sl2_stats_<date>_<time>.csv)
  -S FILE  do not measure: rebuild FILE's _summary.csv from the raw CSV
           (no sudo needed; also works on a run that stopped early)
  -h       show this help

Thread counts above the number of online CPUs are skipped.
A run that triggers a soft lockup or RCU stall warning is kept and marked
(stall column); any other kernel problem stops the script.
Build first with: make SL2_STATS=1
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
    local rc=$? f

    trap - EXIT
    if [ "$LOADED" -eq 1 ] && [ "$KEEP" -eq 0 ] && is_loaded "$MOD"; then
        rmmod "$MOD" || echo "[STOP] could not rmmod $MOD; reboot before the next run" >&2
    fi
    # 도중에 멈췄어도 그때까지 모은 것으로 요약을 남긴다
    if [ "$DONE" -gt 0 ] && [ "$SUMMARIZED" -eq 0 ]; then
        if write_summary; then
            print_summary || true
            echo "[info] stopped early: summary covers the $DONE runs that finished" >&2
        fi
    fi
    for f in "$OUT" "$SUMMARY" "$INFO_FILE" "$FAIL_LOG" "$WARN_LOG"; do
        if [ -n "$f" ] && [ -e "$f" ]; then
            give_back "$f"
        fi
    done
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

# 로그에 믿을 수 없게 만드는 줄이 있나. CPU 멈춤 경고 줄은 빼고 본다. $1 로그
has_fatal() {
    awk -v s="$STALL_RE" -v f="$FATAL_RE" '
        $0 !~ s && $0 ~ f { found = 1 }
        END { exit !found }' <<<"$1"
}

# 로그에서 "이름=숫자"의 숫자를 꺼낸다. 없으면 빈 줄. $1 이름  $2 로그
field() {
    awk -v k="$1" '{
        if (match($0, "(^|[ ,])" k "=[0-9]+")) {
            s = substr($0, RSTART, RLENGTH)
            sub(/^.*=/, "", s)
            print s
            exit
        }
    }' <<<"$2"
}

# 측정 한 번. $1 nkeys  $2 threads  $3 search_pct  $4 insert_pct  $5 rep
run_one() {
    local nk=$1 th=$2 se=$3 ins=$4 rep=$5
    local rem=$((100 - se - ins))
    local cond="nkeys=$nk threads=$th mix=$se/$ins/$rem"
    local log line nlines v name
    local f_tag f_ds f_th f_nk f_se f_ins f_rem f_sl f_ops f_sops f_el f_extra
    local ins_ok rem_ok errs s_ir s_rr s_wl s_wu
    local stall=0 tail=""

    sync
    dmesg -C
    LOADED=1
    if ! insmod "$ROOT/$MOD.ko" nthreads="$th" nkeys="$nk" \
            duration_ms="$DURATION_MS" search_pct="$se" insert_pct="$ins"; then
        stop_with_log "insmod $MOD failed ($cond)"
    fi

    log=$(dmesg)
    if has_fatal "$log"; then
        KEEP=1
        stop_with_log "kernel reported a problem while $MOD ran ($cond)" \
            "$MOD is left loaded: reboot before measuring again"
    fi

    if ! rmmod "$MOD"; then
        KEEP=1
        stop_with_log "rmmod $MOD failed ($cond): reboot before measuring again"
    fi
    LOADED=0

    # RESULT, bench:, STAT 가 모두 들어 있다 (insmod 뒤로 로그를 비우지 않았다)
    log=$(dmesg)
    if has_fatal "$log"; then
        stop_with_log "kernel reported a problem while unloading $MOD ($cond)" \
            "reboot before measuring again"
    fi
    if grep -Eq "$STALL_RE" <<<"$log"; then
        stall=1
        STALLS=$((STALLS + 1))
        {
            echo "==== $cond rep=$rep"
            echo "$log"
        } >>"$WARN_LOG"
    fi

    nlines=$(grep -c 'RESULT,' <<<"$log" || true)
    if [ "$nlines" -ne 1 ]; then
        stop_with_log "expected 1 RESULT line from $MOD, found $nlines ($cond)"
    fi
    line=$(grep -o 'RESULT,.*' <<<"$log")
    IFS=, read -r f_tag f_ds f_th f_nk f_se f_ins f_rem f_sl f_ops f_sops f_el f_extra <<<"$line"

    if [ "$f_tag" != "RESULT" ] || [ "$f_ds" != "sl2" ] || [ -n "$f_extra" ]; then
        stop_with_log "malformed RESULT line: $line"
    fi
    for v in "$f_th" "$f_nk" "$f_se" "$f_ins" "$f_rem" "$f_sl" "$f_ops" "$f_sops" "$f_el"; do
        if ! is_uint "$v"; then
            stop_with_log "malformed RESULT line: $line"
        fi
    done
    if [ "$f_th" -ne "$th" ] || [ "$f_nk" -ne "$nk" ] || [ "$f_se" -ne "$se" ] ||
            [ "$f_ins" -ne "$ins" ] || [ "$f_rem" -ne "$rem" ]; then
        stop_with_log "RESULT does not match the request ($cond): $line"
    fi

    ins_ok=$(field insert_ok "$log")
    rem_ok=$(field remove_ok "$log")
    errs=$(field errors "$log")
    for name in ins_ok rem_ok errs; do
        if ! is_uint "${!name}"; then
            stop_with_log "no usable 'bench:' line from $MOD ($cond)"
        fi
    done
    if [ "$errs" -ne 0 ]; then
        stop_with_log "$MOD returned values outside the ds_ops rules $errs times ($cond)"
    fi

    nlines=$(grep -c 'STAT,sl2,' <<<"$log" || true)
    if [ "$nlines" -eq 0 ]; then
        stop_with_log "no STAT line: $MOD.ko was built without the counters" \
            "rebuild with: make SL2_STATS=1"
    fi
    if [ "$nlines" -ne 1 ]; then
        stop_with_log "expected 1 STAT line from $MOD, found $nlines ($cond)"
    fi
    s_ir=$(field insert_retry "$log")
    s_rr=$(field remove_retry "$log")
    s_wl=$(field insert_wait_link "$log")
    s_wu=$(field insert_wait_unlink "$log")
    for name in s_ir s_rr s_wl s_wu; do
        if ! is_uint "${!name}"; then
            stop_with_log "malformed STAT line: $(grep -o 'STAT,.*' <<<"$log")"
        fi
    done

    echo "$f_th,$f_nk,$f_se,$f_ins,$f_rem,$rep,$f_ops,$f_el,$ins_ok,$rem_ok,$s_ir,$s_rr,$s_wl,$s_wu,$stall" >>"$OUT"

    if [ "$stall" -eq 1 ]; then
        tail=$(awk -v e="$f_el" 'BEGIN { printf "  [stall: ran %.1f s]", e / 1e9 }')
    fi
    DONE=$((DONE + 1))
    printf '[%d/%d] nkeys=%-7s threads=%-2s mix=%s/%s/%s rep=%s  retry ins=%s rem=%s  wait link=%s unlink=%s%s\n' \
        "$DONE" "$TOTAL" "$nk" "$th" "$se" "$ins" "$rem" "$rep" "$s_ir" "$s_rr" "$s_wl" "$s_wu" "$tail"
}

# 원본 CSV를 조건별로 묶어 요약 CSV를 만든다.
# 측정마다 "시도 100만 번당 횟수"를 구하고 반복의 중앙값(_med)과 최댓값(_max)을
# 낸다. _per_m 은 반복의 횟수를 모두 더한 뒤 나눈 값이라 튄 측정에 끌려간다.
write_summary() {
    awk -F, '
    function per_m(x, d) { return d > 0 ? x / d * 1000000 : 0 }
    # a[k, 1..m]의 중앙값을 MED에, 최댓값을 MAX에 둔다 (mawk에는 asort가 없다)
    function spread(a, k, m,    i, j, t) {
        for (i = 1; i <= m; i++)
            tmp[i] = a[k, i]
        for (i = 2; i <= m; i++) {
            t = tmp[i]
            for (j = i - 1; j >= 1 && tmp[j] > t; j--)
                tmp[j + 1] = tmp[j]
            tmp[j + 1] = t
        }
        MED = (m % 2) ? tmp[(m + 1) / 2] : (tmp[m / 2] + tmp[m / 2 + 1]) / 2
        MAX = tmp[m]
    }
    NR == 1 { next }
    {
        k = $2 "," $3 "," $4 "," $5 "," $1
        if (!(k in runs))
            order[++n] = k
        r = ++runs[k]
        ai = $7 * $4 / 100
        ar = $7 * $5 / 100
        ia[k] += ai
        ra[k] += ar
        io[k] += $9
        ro[k] += $10
        ir[k] += $11
        rr[k] += $12
        wl[k] += $13
        wu[k] += $14
        st[k] += $15
        pir[k, r] = per_m($11, ai)
        prr[k, r] = per_m($12, ar)
        pwl[k, r] = per_m($13, ai)
        pwu[k, r] = per_m($14, ai)
    }
    END {
        printf "nkeys,search,insert,remove,threads,runs,stalls,"
        printf "insert_attempts,remove_attempts,insert_ok,remove_ok,"
        printf "insert_retry,remove_retry,insert_wait_link,insert_wait_unlink,"
        printf "insert_retry_per_m,remove_retry_per_m,insert_wait_link_per_m,insert_wait_unlink_per_m,"
        printf "insert_retry_med,remove_retry_med,insert_wait_link_med,insert_wait_unlink_med,"
        printf "insert_retry_max,remove_retry_max,insert_wait_link_max,insert_wait_unlink_max\n"
        for (i = 1; i <= n; i++) {
            k = order[i]
            m = runs[k]
            printf "%s,%d,%d,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.1f,%.1f,%.1f,%.1f",
                k, m, st[k], ia[k], ra[k], io[k], ro[k],
                ir[k], rr[k], wl[k], wu[k],
                per_m(ir[k], ia[k]), per_m(rr[k], ra[k]),
                per_m(wl[k], ia[k]), per_m(wu[k], ia[k])
            spread(pir, k, m); m1 = MED; x1 = MAX
            spread(prr, k, m); m2 = MED; x2 = MAX
            spread(pwl, k, m); m3 = MED; x3 = MAX
            spread(pwu, k, m); m4 = MED; x4 = MAX
            printf ",%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f\n",
                m1, m2, m3, m4, x1, x2, x3, x4
        }
    }' "$OUT" >"$SUMMARY"
    SUMMARIZED=1
}

print_summary() {
    echo
    echo "시도 100만 번당 횟수. 앞의 네 칸은 반복의 중앙값, 뒤의 두 칸은 최댓값"
    echo "  ins_retry  삽입 검증 실패          / 삽입 시도"
    echo "  rem_retry  삭제 검증 실패          / 삭제 시도"
    echo "  wait_unl   지워지는 중인 같은 키   / 삽입 시도"
    echo "  wait_link  넣는 중인 같은 키       / 삽입 시도"
    echo
    awk -F, '
    NR == 1 {
        printf "%7s %-9s %3s %4s %11s %11s %11s %10s %12s %12s\n",
            "nkeys", "mix", "thr", "runs", "ins_retry", "rem_retry",
            "wait_unl", "wait_link", "ins_max", "unl_max"
        next
    }
    {
        printf "%7s %-9s %3s %4s %11s %11s %11s %10s %12s %12s\n",
            $1, $2 "/" $3 "/" $4, $5, $6, $20, $21, $23, $22, $24, $27
    }' "$SUMMARY"
}

while getopts ":n:t:x:r:d:o:S:h" opt; do
    case $opt in
    n) NKEYS=$OPTARG ;;
    t) THREADS=$OPTARG ;;
    x) MIXES=$OPTARG ;;
    r) REPS=$OPTARG ;;
    d) DURATION_MS=$OPTARG ;;
    o) OUT=$OPTARG ;;
    S) SUM_ONLY=$OPTARG ;;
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

# ---- -S: 측정 없이 요약만 ----

if [ -n "$SUM_ONLY" ]; then
    case $SUM_ONLY in
    *_summary.csv) die "give the raw CSV, not the summary: $SUM_ONLY" ;;
    *.csv) ;;
    *) die "-S needs a .csv file: $SUM_ONLY" ;;
    esac
    if [ ! -f "$SUM_ONLY" ]; then
        die "no such file: $SUM_ONLY"
    fi
    if [ "$(wc -l <"$SUM_ONLY")" -lt 2 ]; then
        die "$SUM_ONLY has no measurements"
    fi
    OUT=$SUM_ONLY
    SUMMARY="${OUT%.csv}_summary.csv"
    write_summary
    print_summary
    echo
    echo "summary -> $SUMMARY"
    exit 0
fi

: "${NKEYS:=$DEF_NKEYS}" "${THREADS:=$DEF_THREADS}" "${MIXES:=$DEF_MIXES}"
: "${REPS:=$DEF_REPS}" "${DURATION_MS:=$DEF_DURATION_MS}"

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
            [ $((10#${BASH_REMATCH[1]} + 10#${BASH_REMATCH[2]})) -gt 100 ]; then
        die "bad mix '$v': use search:insert with a sum of at most 100"
    fi
done
if ! is_uint "$REPS" || [ "$REPS" -lt 1 ]; then
    die "bad repetition count: $REPS"
fi
if ! is_uint "$DURATION_MS" || [ "$DURATION_MS" -lt 1 ]; then
    die "bad duration_ms: $DURATION_MS"
fi

# 앞에 0이 붙은 수(08 등)를 bash가 8진수로 읽지 않게 10진수로 바꿔 둔다.
# 위에서 숫자인지 확인한 뒤라 10#이 안전하다.
norm=""
for v in $NKEYS; do
    norm="$norm $((10#$v))"
done
NKEYS=${norm# }
norm=""
for v in $THREADS; do
    norm="$norm $((10#$v))"
done
THREADS=${norm# }
norm=""
for v in $MIXES; do
    norm="$norm $((10#${v%%:*})):$((10#${v##*:}))"
done
MIXES=${norm# }
REPS=$((10#$REPS))
DURATION_MS=$((10#$DURATION_MS))

if [ "$(id -u)" -ne 0 ]; then
    die "needs root for insmod, rmmod and dmesg -C: run with sudo"
fi
for c in insmod rmmod lsmod modinfo dmesg awk getconf sync; do
    if ! command -v "$c" >/dev/null 2>&1; then
        die "missing command: $c"
    fi
done

if [ ! -f "$ROOT/$MOD.ko" ]; then
    die "$MOD.ko not found in $ROOT: run make SL2_STATS=1 first"
fi
params=$(modinfo -p "$ROOT/$MOD.ko" | sed 's/:.*//')
for p in nthreads nkeys duration_ms search_pct insert_pct; do
    if ! grep -qx "$p" <<<"$params"; then
        die "$MOD.ko has no '$p' parameter (old build?): git pull, then make SL2_STATS=1"
    fi
done
if is_loaded "$MOD"; then
    die "$MOD is already loaded: sudo rmmod $MOD, or reboot"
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

# ---- 결과 파일 ----

if [ -z "$OUT" ]; then
    stamp=$(date +%Y%m%d_%H%M%S)
    mkdir -p "$ROOT/results"
    give_back "$ROOT/results"
    OUT="$ROOT/results/sl2_stats_$stamp.csv"
fi
case $OUT in
*.csv) ;;
*) die "output file must end in .csv: $OUT" ;;
esac
if [ -e "$OUT" ]; then
    die "$OUT already exists: choose another name with -o"
fi
SUMMARY="${OUT%.csv}_summary.csv"
INFO_FILE="${OUT%.csv}.info"
FAIL_LOG="${OUT%.csv}.fail.log"
WARN_LOG="${OUT%.csv}.warn.log"

n_nkeys=0
for v in $NKEYS; do
    n_nkeys=$((n_nkeys + 1))
done
n_mixes=0
for v in $MIXES; do
    n_mixes=$((n_mixes + 1))
done
TOTAL=$((REPS * n_nkeys * n_mixes * ${#run_threads[@]}))
est=$((TOTAL * (DURATION_MS + 500) / 1000))

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

{
    echo "date=$(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "kernel=$(uname -r)"
    echo "arch=$(uname -m)"
    echo "online_cpus=$NCPU"
    echo "commit=$(git_commit)"
    echo "module=$MOD (built with SL2_STATS=1)"
    echo "nkeys=$NKEYS"
    echo "threads=${run_threads[*]}"
    echo "mixes=$MIXES"
    echo "reps=$REPS"
    echo "duration_ms=$DURATION_MS"
} >"$INFO_FILE"
echo "$CSV_HEADER" >"$OUT"

echo "sl2_stats: nkeys=[$NKEYS] threads=[${run_threads[*]}] mixes=[$MIXES]"
echo "sl2_stats: reps=$REPS duration_ms=$DURATION_MS online_cpus=$NCPU"
echo "sl2_stats: $TOTAL runs, at least $((est / 60)) min $((est % 60)) s"
echo "sl2_stats: writing $OUT"

# ---- 측정 ----

# 반복을 가장 바깥에서 돈다. 시간에 따라 VM 상태가 변해도 조건에 고르게 섞인다
for ((rep = 1; rep <= REPS; rep++)); do
    for nk in $NKEYS; do
        for mix in $MIXES; do
            se=${mix%%:*}
            ins=${mix##*:}
            for th in "${run_threads[@]}"; do
                run_one "$nk" "$th" "$se" "$ins" "$rep"
            done
        done
    done
done

# 반복문이 조용히 건너뛰어도 정상 종료로 보이지 않게 한다
if [ "$DONE" -ne "$TOTAL" ]; then
    die "only $DONE of $TOTAL runs finished"
fi

write_summary
print_summary

echo
echo "DONE: $DONE runs -> $OUT"
echo "      summary -> $SUMMARY"
if [ "$STALLS" -gt 0 ]; then
    echo "      $STALLS runs had a CPU stall warning (kept, marked in the stall column)"
    echo "      kernel logs -> $WARN_LOG"
fi
