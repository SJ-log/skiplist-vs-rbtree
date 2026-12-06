#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""
plot.py - run_bench.sh가 만든 CSV로 그래프를 그린다

쓰는 법:
    python3 scripts/plot.py results/bench_20261129_163000.csv
    python3 scripts/plot.py results/bench_....csv -o figures --with-dummy
    python3 scripts/plot.py results/bench_....csv --log

원소 수(nkeys)마다 그림 두 장을, 전체에 대해 요약 표 하나를 만든다.
    <이름>_nkeys<N>_throughput.png   스레드 수별 처리량
    <이름>_nkeys<N>_speedup.png      1스레드의 몇 배인지 (확장성)
    <이름>_summary.csv               조건별 평균, 중앙값, 표준편차, 배수

--log를 주면 처리량 그림을 세로축만 로그로 바꿔 한 장 더 그린다. 한 구현이
나머지보다 수십 배 빨라서(탐색 전용의 xa) 다른 선이 바닥에 붙을 때 쓴다.
    <이름>_nkeys<N>_throughput_log.png
로그 축에서는 같은 간격이 같은 배수다. 선의 기울기는 처리량의 차이가 아니라
배수를 보여 주므로 값은 눈금으로 읽는다. 다른 그림과 요약 표는 --log를
주든 안 주든 똑같다.

범위 탐색 실험의 CSV(run_bench.sh -R. scan_len이 0보다 큰 줄이 있다)면
그림이 두 장 더 나온다.
    <이름>_nkeys<N>_scan_cost.png    스캔 스레드가 없을 때의 몇 배인지
    <이름>_nkeys<N>_scans.png        초당 범위 탐색 횟수

그림 한 장에는 작업 비율(탐색·삽입·삭제)마다 칸이 하나씩 있다. 범위 탐색
실험이면 스캔 길이마다 칸을 나눈다. 길이 0은 스캔 스레드 없이 잰 기준이다.
이때 가로축은 스캔 스레드를 뺀 워커 수다. 워커가 쓰기만 하는 CSV면
"writer threads", 탐색이 섞여 있으면 "worker threads"라고 적는다.
선 하나가 구현 하나이고, 점은 반복 측정의 평균, 세로 막대는 표준편차다.
처리량은 CSV의 ops와 elapsed_ns로 다시 계산한다 (ops / elapsed_ns * 1e9).

dummy는 자료구조 없이 측정 틀만 도는 값이라 처리량 그림에서는 뺀다
(--with-dummy로 넣을 수 있다). 확장성 그림에는 회색 점선으로 넣는다.
이 VM에서 가능한 최대 확장을 보여 주는 기준선이기 때문이다.
CSV에 dummy만 있으면 처리량 그림에도 dummy를 그린다.

주된 비교는 6스레드까지다. 그보다 큰 스레드 수는 참고 값이라서 따로
표시한다. 회색 바탕 위에 속이 빈 표식으로 그리고 점선으로 잇는다.
기준은 --ref-above로 바꾼다. 0을 주면 모든 스레드 수를 똑같이 그린다.
요약 표에는 reference_only 칸으로 남긴다.

CSV 여러 개를 이어 붙인 파일도 받는다. 중간에 다시 나오는 머리줄은
건너뛴다. 조건과 rep이 같은 줄이 또 나오면 반복 측정이 더 있는 것으로
센다. 다만 같은 조건에서 ops와 elapsed_ns가 둘 다 같은 줄은 서로 다른
측정일 수 없으므로(같은 파일을 두 번 붙인 경우) 뺀다. 어느 쪽이든 경고
한 줄로 알린다.

Ubuntu 20.04의 python3(3.8)와 python3-matplotlib(3.1)에서 돌게 썼다.
    sudo apt install python3-matplotlib
"""

import argparse
import csv
import math
import os
import sys
from collections import defaultdict
from statistics import median

try:
    import matplotlib

    matplotlib.use("Agg")  # 화면 없이 파일로만 그린다
    import matplotlib.pyplot as plt
    from matplotlib.lines import Line2D
    from matplotlib.ticker import (FixedLocator, FuncFormatter, MaxNLocator,
                                   NullFormatter, NullLocator)
except ImportError:
    sys.exit("plot.py: matplotlib is not installed: sudo apt install python3-matplotlib")

# 글자와 선의 색. 글자는 구현의 색을 입지 않는다
INK = "#191919"
INK2 = "#666666"
GRID = "#e7e7e7"
AXIS = "#c2c2c2"
SURFACE = "#ffffff"
BAND = "#f4f4f4"    # 참고 값 뒤에 까는 바탕

# 주된 비교에 넣는 가장 큰 스레드 수. 이보다 크면 참고 값으로 그린다.
# 측정 VM의 vCPU는 8개지만 호스트(M2 Pro)의 성능 코어는 6개다
REF_ABOVE = 6
REF_DASH = (0, (3, 2.2))    # 참고 값으로 잇는 선
REF_DOTS = (0, (1, 2.2))    # 원래 점선인 dummy는 더 잘게 끊는다

# 로그 축의 눈금 후보. 성긴 것부터 보고 눈금이 네 개 이상 나오는 첫 줄을 쓴다
LOG_STEPS = [
    (1,),
    (1, 2, 5),
    (1, 1.5, 2, 3, 5, 7),
    (1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8),
]

# 색은 구현을 따라간다. 조건이 바뀌어도 같은 구현은 늘 같은 색이다.
# 다섯 색은 색각 이상 시뮬레이션에서도 어느 둘이든 구분되는 조합으로
# 골랐고, 모양이 다른 표식을 함께 써서 색만으로 구분하지 않게 했다.
#   (ds 이름, 범례에 쓸 설명, 색, 표식)
SERIES = [
    ("rb", "rb: rbtree + spinlock", "#ec4647", "s"),
    ("rbw", "rbw: rbtree + rwlock", "#f2a600", "D"),
    ("sl1", "sl1: skip list, one lock", "#00b894", "^"),
    ("xa", "xa: xarray", "#008a17", "v"),
    ("sl2", "sl2: skip list, per-node locks", "#257de0", "o"),
]
# 위 목록에 없는 이름이 나오면 차례로 쓴다
EXTRA_STYLES = [("#6a4ce2", "P"), ("#ee7fac", "X"), ("#f47230", "h")]

DUMMY = "dummy"
DUMMY_LABEL = "dummy: harness only (scaling ceiling)"

NEED_COLUMNS = ["ds", "threads", "nkeys", "search", "insert", "remove", "ops", "elapsed_ns"]


def die(msg):
    sys.exit("plot.py: " + msg)


def warn(msg):
    sys.stderr.write("plot.py: warning: " + msg + "\n")


def load_rows(path):
    """CSV를 읽어 측정 한 번을 dict 하나로 만든다."""
    rows = []
    seen = defaultdict(int)     # (조건, rep) -> 지금까지 나온 횟수
    measured = set()            # (조건, ops, elapsed_ns)
    headers = 0                 # 중간에 다시 나온 머리줄
    repeats = 0
    first_repeat = 0
    copies = 0                  # 앞의 줄과 측정값까지 같은 줄
    first_copy = 0
    with open(path, newline="") as f:
        reader = csv.DictReader(f)
        fields = reader.fieldnames or []
        if "mean_ops_per_sec" in fields:
            die("%s is a summary written by plot.py: "
                "pass the CSV from run_bench.sh instead" % path)
        missing = [c for c in NEED_COLUMNS if c not in fields]
        if missing:
            die("%s: missing column(s): %s" % (path, ", ".join(missing)))
        for r in reader:
            lineno = reader.line_num
            # CSV 여러 개를 이어 붙이면 머리줄이 중간에 또 나온다
            if all((r.get(c) or "").strip() == c for c in NEED_COLUMNS):
                headers += 1
                continue
            try:
                ops = int(r["ops"])
                elapsed = int(r["elapsed_ns"])
                row = {
                    "ds": r["ds"].strip(),
                    "threads": int(r["threads"]),
                    "nkeys": int(r["nkeys"]),
                    "mix": (int(r["search"]), int(r["insert"]), int(r["remove"])),
                    # 스캔 길이. 0이면 스캔 스레드 없이 잰 줄이다 (열이 없어도 0으로 본다)
                    "scan": int(r["scan_len"]) if r.get("scan_len") else 0,
                    # rep 열이 없으면 줄마다 다른 값을 줘서 짝을 짓지 않게 한다
                    "rep": int(r["rep"]) if r.get("rep") else -lineno,
                    "tput": ops / elapsed * 1e9,
                    "stput": (int(r["scan_ops"]) if r.get("scan_ops") else 0) / elapsed * 1e9,
                }
            except (ValueError, ZeroDivisionError, TypeError, AttributeError):
                die("%s line %d: cannot read this row" % (path, lineno))
            cond = (row["ds"], row["threads"], row["nkeys"], row["mix"], row["scan"])
            # elapsed_ns는 나노초라서 서로 다른 측정이 ops까지 같을 수는 없다.
            # 둘 다 같은 줄은 같은 파일을 두 번 붙인 것이므로 한 번만 센다
            if (cond, ops, elapsed) in measured:
                copies += 1
                first_copy = first_copy or lineno
                continue
            measured.add((cond, ops, elapsed))
            # 조건과 rep이 같은 줄이 또 나오면 몇 번째인지를 붙여서 따로 센다.
            # 이어 붙인 파일에서는 번째가 같은 줄끼리 같은 측정에서 나왔다
            key = cond + (row["rep"],)
            if seen[key]:
                repeats += 1
                first_repeat = first_repeat or lineno
            row["run"] = (seen[key], row["rep"])
            seen[key] += 1
            rows.append(row)
    if not rows:
        die("%s: no measurements in the file" % path)
    if headers:
        warn("%s: the header line appears %d more time(s), skipped "
             "(CSV files joined together?)" % (path, headers))
    if copies:
        warn("%s: %d row(s) have the same ops and elapsed_ns as an earlier row of the "
             "same condition (first at line %d): dropped (the same file joined twice?)"
             % (path, copies, first_copy))
    if repeats:
        warn("%s: %d row(s) repeat a condition and rep seen earlier (first at line %d): "
             "counted as extra runs" % (path, repeats, first_repeat))
    return rows


def load_info(csv_path):
    """run_bench.sh가 CSV 옆에 남긴 .info(측정 환경)를 읽는다. 없으면 빈 dict."""
    info = {}
    path = os.path.splitext(csv_path)[0] + ".info"
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                key, sep, value = line.strip().partition("=")
                if sep:
                    info[key] = value
    return info


def env_line(info):
    """그림 아래에 적을 측정 환경 한 줄."""
    parts = []
    if info.get("kernel"):
        parts.append("kernel " + info["kernel"])
    if info.get("arch"):
        parts.append(info["arch"])
    if info.get("online_cpus"):
        parts.append(info["online_cpus"] + " online CPUs")
    if info.get("duration_ms"):
        parts.append(info["duration_ms"] + " ms per run")
    if info.get("commit") and info["commit"] != "unknown":
        parts.append("commit " + info["commit"])
    if info.get("date"):
        parts.append("measured " + info["date"].split(" ")[0])
    return "   |   ".join(parts)


def mean_std(values):
    """평균과 표준편차. 값이 하나뿐이면 표준편차는 None."""
    n = len(values)
    m = sum(values) / n
    if n < 2:
        return m, None
    return m, math.sqrt(sum((v - m) ** 2 for v in values) / (n - 1))


def series_order(names):
    """그릴 순서: 정해 둔 구현 순서, 그다음 모르는 이름, dummy는 맨 뒤."""
    known = [s[0] for s in SERIES]
    ordered = [n for n in known if n in names]
    ordered += sorted(n for n in names if n not in known and n != DUMMY)
    if DUMMY in names:
        ordered.append(DUMMY)
    return ordered


def make_styles(all_names):
    """구현 이름 -> (범례 설명, 선과 표식의 모양). 파일 전체에서 한 번만 정한다."""
    styles = {}
    for name, label, color, marker in SERIES:
        styles[name] = (label, dict(color=color, marker=marker, linestyle="-",
                                    linewidth=2.0, markersize=7.5))
    styles[DUMMY] = (DUMMY_LABEL, dict(color=INK2, marker="", linestyle=(0, (4, 3)),
                                       linewidth=1.6, markersize=0))
    extra = iter(EXTRA_STYLES)
    for name in sorted(all_names):
        if name not in styles:
            color, marker = next(extra, (INK2, "x"))
            styles[name] = (name, dict(color=color, marker=marker, linestyle="-",
                                       linewidth=2.0, markersize=7.5))
    return styles


def panel_title(mix, scan, with_scan):
    """칸 제목. 범위 탐색 실험의 그림에서는 스캔 길이를 붙인다."""
    title = "search %d / insert %d / remove %d (%%)" % mix
    if not with_scan:
        return title
    return title + (", scan_len %d" % scan if scan else ", no scan thread")


def ratio(runs, base):
    """
    runs의 처리량이 base의 몇 배인지를 (평균, 표준편차 또는 None)으로 돌려준다.

    둘 다 {(몇 번째로 나온 줄인지, rep): (처리량, 초당 스캔 횟수)}다. 같은 측정에서
    나온 줄끼리 나누고, 짝이 없으면 평균끼리 나눈다. 견줄 값이 없으면 None이다.
    """
    shared = sorted(k for k in set(runs) & set(base) if base[k][0] > 0)
    if shared:
        return mean_std([runs[k][0] / base[k][0] for k in shared])
    base_mean = mean_std([v[0] for v in base.values()])[0] if base else 0.0
    if base_mean > 0:
        return (mean_std([v[0] for v in runs.values()])[0] / base_mean, None)
    return None


def log_range(series, threads):
    """
    로그 축의 아래 끝과 위 끝. 그릴 점이 없으면 None이다.

    점과 오차 막대가 모두 들어가게 잡고 위아래로 조금 띄운다. 오차 막대가
    0 아래로 내려가는 점은 평균까지만 넣는다 (로그 축에는 0이 없다).
    """
    lows, highs = [], []
    for _name, points in series:
        for t in threads:
            if t in points:
                m, s = points[t][0], points[t][1] or 0.0
                lows.append(m - s if m - s > 0 else m)
                highs.append(m + s)
    if not lows:
        return None
    pad = 10 ** max(0.07 * math.log10(max(highs) / min(lows)), 0.04)
    return min(lows) / pad, max(highs) * pad


def log_ticks(lo, hi):
    """
    로그 축 lo-hi에 놓을 눈금 값.

    10의 거듭제곱만으로 네 개가 안 되면 1·2·5를, 그래도 모자라면 더 촘촘한
    값을 쓴다. 범위가 아주 좁아서 끝내 네 개가 안 나오면 빈 목록을 돌려준다.
    """
    first = int(math.floor(math.log10(lo)))
    last = int(math.ceil(math.log10(hi)))
    for subs in LOG_STEPS:
        ticks = [s * 10.0 ** e for e in range(first, last + 1) for s in subs]
        ticks = [v for v in ticks if lo <= v <= hi]
        if len(ticks) >= 4:
            return ticks
    return []


def draw_points(ax, xpos, points, tlist, zorder, style, floor=None):
    """
    한 구현의 점 가운데 tlist에 있는 것을 선, 표식, 오차 막대로 그린다.

    floor: 로그 축의 아래 끝. 오차 막대가 그보다 내려가면 거기서 자른다
    """
    errs = [points[t][1] or 0.0 for t in tlist]
    has_err = any(points[t][1] is not None for t in tlist)
    if floor is not None:
        errs = [[min(e, points[t][0] - floor) for t, e in zip(tlist, errs)], errs]
    ax.errorbar([xpos[t] for t in tlist], [points[t][0] for t in tlist],
                yerr=errs if has_err else None,
                ecolor=style["color"], elinewidth=1.2, capsize=3, capthick=1.2,
                solid_capstyle="round", solid_joinstyle="round", zorder=zorder, **style)


def draw(outfile, title, subtitle, footer, panels, threads, styles, ylabel, yfmt,
         sharey, baseline, dpi, ref=(), dummy_label=None, xlabel="threads", log=False):
    """
    칸 여러 개짜리 그림 한 장을 그려 저장한다.

    panels: [(칸 제목, [(구현 이름, {스레드 수: (평균, 표준편차 또는 None)})])]
    threads: 가로축에 놓을 스레드 수 목록
    ref: 그중 참고 값으로 그릴 스레드 수. 가로축의 오른쪽 끝에 모여 있어야 한다
    dummy_label: 이 그림에서 dummy의 범례 설명을 바꿀 때
    xlabel: 가로축 이름
    log: 세로축을 로그로 그린다. 값은 모두 0보다 커야 하고, 칸마다 축을 따로
         잡는 그림(sharey=False)에만 쓴다
    """
    n = len(panels)
    ncols = 1 if n == 1 else 2
    nrows = int(math.ceil(n / float(ncols)))
    xpos = {t: i for i, t in enumerate(threads)}
    ref = [t for t in threads if t in ref]

    # 범례가 몇 줄인지 먼저 알아야 위쪽 여백을 정할 수 있다
    used = series_order(set(name for _, series in panels for name, points in series
                            if any(t in points for t in threads)))
    entries = [(Line2D([], [], markeredgecolor=SURFACE, markeredgewidth=1.5,
                       **styles[name][1]),
                dummy_label if name == DUMMY and dummy_label else styles[name][0])
               for name in used]
    if ref and used:
        # 참고 값을 어떻게 그렸는지도 범례에 한 칸으로 넣는다
        entries.append((Line2D([], [], color=INK2, linewidth=1.4, linestyle=REF_DASH,
                               marker="o", markersize=6.0, markerfacecolor=SURFACE,
                               markeredgecolor=INK2, markeredgewidth=1.5),
                        "%s threads: reference only" % ", ".join(str(t) for t in ref)))
    # 칸이 하나뿐이어도 그림 폭은 그대로 둔다. 좁히면 제목과 부제가 잘린다
    legend_cols = 3
    legend_rows = int(math.ceil(len(entries) / float(legend_cols)))
    top_in = 0.84 + 0.26 * legend_rows + 0.52   # 제목, 부제, 범례, 칸 제목
    bottom_in = 0.85                            # 가로축 이름과 측정 환경
    width = 10.0
    height = top_in + (3.4 if ncols == 1 else 3.0) * nrows + 0.1 + bottom_in

    fig, axes = plt.subplots(nrows, ncols, figsize=(width, height), squeeze=False,
                             sharey=sharey)
    fig.patch.set_facecolor(SURFACE)
    left = 0.09
    fig.subplots_adjust(left=left, right=0.975, top=1 - top_in / height,
                        bottom=bottom_in / height, hspace=0.45, wspace=0.17)

    top_value = 0.0
    for idx in range(nrows * ncols):
        ax = axes[idx // ncols][idx % ncols]
        if idx >= n:
            ax.axis("off")
            continue
        panel_title, series = panels[idx]
        panel_top = 0.0
        yrange = log_range(series, threads) if log else None
        floor = yrange[0] if yrange else None
        if ref:
            ax.axvspan(xpos[ref[0]] - 0.5, len(threads) - 1 + 0.35, facecolor=BAND,
                       edgecolor="none", linewidth=0, zorder=0)
        for name, points in series:
            ts = [t for t in threads if t in points]
            if not ts:
                continue
            style = styles[name][1]
            zorder = 2 if name == DUMMY else 3
            main_ts = [t for t in ts if t not in ref]
            ref_ts = [t for t in ts if t in ref]
            if main_ts:
                draw_points(ax, xpos, points, main_ts, zorder,
                            dict(style, markeredgecolor=SURFACE, markeredgewidth=1.5),
                            floor)
            if ref_ts:
                # 참고 값: 마지막 주 비교 점에서 점선으로 잇고 표식은 속을 비운다
                link = main_ts[-1:] + ref_ts
                ax.plot([xpos[t] for t in link], [points[t][0] for t in link],
                        color=style["color"], linewidth=1.4, marker="",
                        linestyle=REF_DOTS if name == DUMMY else REF_DASH, zorder=zorder)
                draw_points(ax, xpos, points, ref_ts, zorder,
                            dict(style, linestyle="none",
                                 markersize=style["markersize"] * 0.8,
                                 markerfacecolor=SURFACE, markeredgecolor=style["color"],
                                 markeredgewidth=1.5),
                            floor)
            panel_top = max(panel_top, max(points[t][0] + (points[t][1] or 0.0)
                                           for t in ts))
        top_value = max(top_value, panel_top)

        ax.set_facecolor(SURFACE)
        ax.set_title(panel_title, loc="left", fontsize=10.5, color=INK, pad=8)
        ax.set_xlim(-0.35, len(threads) - 1 + 0.35)
        ax.set_xticks(list(range(len(threads))))
        ax.set_xticklabels([str(t) for t in threads])
        if yrange:
            # 축을 바꾸면 눈금도 로그용으로 돌아가므로 눈금은 그 뒤에 정한다
            ax.set_yscale("log")
            ax.set_ylim(*yrange)
            ticks = log_ticks(*yrange)
            ax.yaxis.set_major_locator(FixedLocator(ticks) if ticks
                                       else MaxNLocator(nbins=5, min_n_ticks=3))
            ax.yaxis.set_minor_locator(NullLocator())
            ax.yaxis.set_minor_formatter(NullFormatter())
        else:
            if not sharey:
                ax.set_ylim(0, panel_top * 1.1 if panel_top > 0 else 1)
            ax.yaxis.set_major_locator(MaxNLocator(nbins=5, min_n_ticks=3))
        ax.yaxis.set_major_formatter(FuncFormatter(yfmt))
        ax.grid(axis="y", color=GRID, linewidth=1, linestyle="-")
        ax.set_axisbelow(True)
        if baseline is not None:
            ax.axhline(baseline, color=AXIS, linewidth=1, zorder=1)
        for side in ("top", "right", "left"):
            ax.spines[side].set_visible(False)
        ax.spines["bottom"].set_color(AXIS)
        ax.tick_params(axis="both", colors=INK2, labelsize=9.5, length=0)
        # sharey일 때도 칸마다 눈금 숫자를 보이게 한다
        ax.tick_params(axis="y", labelleft=True)
        if idx // ncols == nrows - 1 or idx + ncols >= n:
            ax.set_xlabel(xlabel, color=INK2, fontsize=10)
        if idx % ncols == 0:
            ax.set_ylabel(ylabel, color=INK2, fontsize=10)

    if sharey:
        axes[0][0].set_ylim(0, top_value * 1.1 if top_value > 0 else 1)

    fig.text(left, 1 - 0.36 / height, title, fontsize=14, fontweight="bold",
             color=INK, ha="left", va="center")
    fig.text(left, 1 - 0.66 / height, subtitle, fontsize=10, color=INK2,
             ha="left", va="center")
    # matplotlib은 범례를 세로로 채운다. 가로로 읽히도록 순서를 바꿔 넣는다
    order = [entry for i in range(legend_cols) for entry in entries[i::legend_cols]]
    handles = [handle for handle, _ in order]
    labels = [label for _, label in order]
    legend = fig.legend(handles, labels, loc="upper left", frameon=False,
                        bbox_to_anchor=(left - 0.012, 1 - 0.84 / height),
                        ncol=legend_cols, fontsize=9.5,
                        handlelength=2.6, columnspacing=2.0, borderaxespad=0)
    for text in legend.get_texts():
        text.set_color(INK)
    if footer:
        fig.text(left, 0.22 / height, footer, fontsize=8.5, color=INK2,
                 ha="left", va="center")

    fig.savefig(outfile, dpi=dpi, facecolor=SURFACE)
    plt.close(fig)
    print("wrote " + outfile)


def main():
    ap = argparse.ArgumentParser(
        description="Draw throughput and speedup charts from a run_bench.sh CSV.")
    ap.add_argument("csv", help="CSV written by scripts/run_bench.sh")
    ap.add_argument("-o", "--outdir", help="where to write the files "
                    "(default: next to the CSV)")
    ap.add_argument("--with-dummy", action="store_true",
                    help="also draw dummy in the throughput charts")
    ap.add_argument("--log", action="store_true",
                    help="also draw the throughput chart with a log y-axis "
                    "(<name>_nkeys<N>_throughput_log.png): use it when one implementation "
                    "is so much faster that the other lines sit on the floor")
    ap.add_argument("--ref-above", type=int, default=REF_ABOVE, metavar="N",
                    help="thread counts above N are reference values, drawn apart from "
                    "the main comparison (default: %(default)s; 0 draws every count "
                    "the same)")
    ap.add_argument("--dpi", type=int, default=150, help="image resolution (default: 150)")
    args = ap.parse_args()

    if args.ref_above < 0:
        die("--ref-above must be 0 or more")
    if not os.path.isfile(args.csv):
        die("no such file: " + args.csv)
    rows = load_rows(args.csv)
    info = load_info(args.csv)
    footer = env_line(info)
    outdir = args.outdir or os.path.dirname(os.path.abspath(args.csv))
    if not os.path.isdir(outdir):
        os.makedirs(outdir)
    stem = os.path.join(outdir, os.path.splitext(os.path.basename(args.csv))[0])

    # runs[nkeys][(비율, 스캔 길이)][ds][threads]
    #     = {(몇 번째로 나온 줄인지, rep): (처리량, 초당 스캔 횟수)}
    runs = defaultdict(lambda: defaultdict(lambda: defaultdict(lambda: defaultdict(dict))))
    for r in rows:
        runs[r["nkeys"]][(r["mix"], r["scan"])][r["ds"]][r["threads"]][r["run"]] = (
            r["tput"], r["stput"])
    styles = make_styles(set(r["ds"] for r in rows))

    summary = []
    ref_seen = set()
    for nkeys in sorted(runs):
        # 칸의 순서: 탐색이 많은 비율부터, 같은 비율 안에서는 스캔 길이가 짧은 것부터
        conds = sorted(runs[nkeys], key=lambda c: (-c[0][0], -c[0][1], c[1]))
        with_scan = any(scan for _, scan in conds)
        # 범위 탐색 실험에서는 스캔 스레드가 따로 돈다. 가로축은 그것을 뺀 워커 수이고,
        # 워커가 쓰기만 하면(탐색 0%) writer threads라고 적는다
        if not with_scan:
            xlabel = "threads"
        elif all(mix[0] == 0 for mix, _ in conds):
            xlabel = "writer threads"
        else:
            xlabel = "worker threads"
        threads = sorted(set(t for cond in conds for ds in runs[nkeys][cond]
                             for t in runs[nkeys][cond][ds]))
        base_t = threads[0]
        tput_panels, speed_panels, cost_panels, scan_panels = [], [], [], []
        max_runs = 1
        any_std = False

        # 주된 비교에 들 스레드 수가 하나도 없으면 따로 표시할 것도 없다
        ref = [t for t in threads if args.ref_above and t > args.ref_above]
        if len(ref) == len(threads):
            ref = []
        ref_seen.update(ref)

        only_dummy = all(ds == DUMMY for cond in conds for ds in runs[nkeys][cond])
        if only_dummy and not args.with_dummy:
            print("note: nkeys=%d has only dummy, drawing it in the throughput chart"
                  % nkeys)
        show_dummy = args.with_dummy or only_dummy

        for cond in conds:
            mix, scan = cond
            by_ds = runs[nkeys][cond]
            # 같은 비율을 스캔 스레드 없이 잰 줄. 스캔이 처리량을 얼마나 깎는지의 기준이다
            no_scan = runs[nkeys].get((mix, 0), {}) if scan else {}
            tput_series, speed_series, cost_series, scan_series = [], [], [], []
            for ds in series_order(set(by_ds)):
                tput_points, speed_points, cost_points, scan_points = {}, {}, {}, {}
                base = by_ds[ds].get(base_t, {})
                for t in sorted(by_ds[ds]):
                    reps = by_ds[ds][t]
                    tputs = [v[0] for v in reps.values()]
                    m, s = mean_std(tputs)
                    tput_points[t] = (m, s)
                    max_runs = max(max_runs, len(reps))
                    any_std = any_std or s is not None

                    # 1스레드의 몇 배인지
                    speed = ratio(reps, base)
                    if speed is not None:
                        speed_points[t] = speed
                    # 스캔 스레드가 없을 때의 몇 배인지, 스캔은 초당 몇 번 했는지
                    cost = scans = None
                    if scan:
                        cost = ratio(reps, no_scan.get(ds, {}).get(t, {}))
                        if cost is not None:
                            cost_points[t] = cost
                        scans = mean_std([v[1] for v in reps.values()])
                        scan_points[t] = scans
                    summary.append([ds, nkeys, mix[0], mix[1], mix[2], scan, t, len(reps),
                                    "%.0f" % m, "%.0f" % median(tputs),
                                    "" if s is None else "%.0f" % s,
                                    "" if speed is None else "%.3f" % speed[0],
                                    "" if cost is None else "%.3f" % cost[0],
                                    "" if scans is None else "%.0f" % scans[0],
                                    1 if t in ref else 0])
                if ds != DUMMY or show_dummy:
                    tput_series.append((ds, tput_points))
                    if scan_points:
                        scan_series.append((ds, scan_points))
                if speed_points:
                    speed_series.append((ds, speed_points))
                if cost_points:
                    cost_series.append((ds, cost_points))
            title = panel_title(mix, scan, with_scan)
            tput_panels.append((title, tput_series))
            speed_panels.append((title, speed_series))
            if scan:
                cost_panels.append((title, cost_series))
                scan_panels.append((title, scan_series))

        if any_std:
            how = "mean of up to %d runs, bars = standard deviation" % max_runs
        else:
            how = "one run per point (no error bars)"
        peak = max((p[0] for _, series in tput_panels for _, pts in series
                    for p in pts.values()), default=0.0)
        if peak >= 1e6:
            unit, scale = "M ops/s", 1e6
        else:
            unit, scale = "K ops/s", 1e3

        draw(stem + "_nkeys%d_throughput.png" % nkeys,
             "Throughput by thread count, nkeys = {:,}".format(nkeys),
             how + "   |   higher is better", footer, tput_panels, threads, styles,
             "throughput (%s)" % unit, lambda v, _pos: "%g" % (v / scale),
             False, None, args.dpi, ref, xlabel=xlabel)

        if args.log:
            # 같은 점을 세로축만 로그로 바꿔 한 장 더 그린다. 로그 축에는 0을 놓을 수
            # 없으므로 처리량이 0인 점은 뺀다
            log_panels = []
            zeros = 0
            for ptitle, series in tput_panels:
                kept = []
                for name, pts in series:
                    positive = {t: p for t, p in pts.items() if p[0] > 0}
                    zeros += len(pts) - len(positive)
                    if positive:
                        kept.append((name, positive))
                log_panels.append((ptitle, kept))
            if zeros:
                warn("nkeys=%d: %d point(s) with zero throughput are left out of the "
                     "log-scale chart" % (nkeys, zeros))
            if any(series for _, series in log_panels):
                draw(stem + "_nkeys%d_throughput_log.png" % nkeys,
                     "Throughput by thread count, log scale, nkeys = {:,}".format(nkeys),
                     how + "   |   higher is better, equal distances are equal ratios",
                     footer, log_panels, threads, styles,
                     "throughput (%s, log scale)" % unit,
                     lambda v, _pos: "%g" % (v / scale),
                     False, None, args.dpi, ref, xlabel=xlabel, log=True)
            else:
                print("note: nkeys=%d has no throughput above zero, skipping the "
                      "log-scale chart" % nkeys)

        if base_t != 1:
            print("note: nkeys=%d has no 1-thread runs, skipping the speedup chart" % nkeys)
        elif len(threads) < 2:
            print("note: nkeys=%d has one thread count, skipping the speedup chart" % nkeys)
        else:
            draw(stem + "_nkeys%d_speedup.png" % nkeys,
                 "Scaling: throughput relative to 1 thread, nkeys = {:,}".format(nkeys),
                 how + "   |   higher is better, 1x = no gain from more threads",
                 footer, speed_panels, threads, styles,
                 "speedup vs 1 thread", lambda v, _pos: "%gx" % v,
                 True, 1.0, args.dpi, ref, xlabel=xlabel)

        # 범위 탐색 실험일 때만: 스캔이 워커를 얼마나 늦추는지, 스캔은 얼마나 빠른지
        if any(series for _, series in cost_panels):
            draw(stem + "_nkeys%d_scan_cost.png" % nkeys,
                 "Throughput with a scan thread, relative to none, "
                 "nkeys = {:,}".format(nkeys),
                 how + "   |   1x = the scan thread costs the workers nothing",
                 footer, cost_panels, threads, styles,
                 "throughput vs no scan thread", lambda v, _pos: "%gx" % v,
                 True, 1.0, args.dpi, ref, "dummy: harness only (no data structure)",
                 xlabel=xlabel)
        elif cost_panels:
            print("note: nkeys=%d has no runs without a scan thread (scan_len 0), "
                  "skipping the scan cost chart" % nkeys)
        if any(series for _, series in scan_panels):
            speak = max(p[0] for _, series in scan_panels for _, pts in series
                        for p in pts.values())
            if speak >= 1e6:
                sunit, sscale = "M scans/s", 1e6
            elif speak >= 1e3:
                sunit, sscale = "K scans/s", 1e3
            else:
                sunit, sscale = "scans/s", 1.0
            draw(stem + "_nkeys%d_scans.png" % nkeys,
                 "Range scans per second by thread count, nkeys = {:,}".format(nkeys),
                 how + "   |   higher is better", footer, scan_panels, threads, styles,
                 "range scans (%s)" % sunit, lambda v, _pos: "%g" % (v / sscale),
                 False, None, args.dpi, ref, xlabel=xlabel)

    # 그림의 모든 값을 표로도 남긴다
    summary_path = stem + "_summary.csv"
    with open(summary_path, "w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["ds", "nkeys", "search", "insert", "remove", "scan_len", "threads",
                    "runs", "mean_ops_per_sec", "median_ops_per_sec", "stdev_ops_per_sec",
                    "speedup_vs_1thread", "vs_no_scan", "mean_scans_per_sec",
                    "reference_only"])
        w.writerows(summary)
    print("wrote " + summary_path)
    if ref_seen:
        print("note: thread counts above %d are drawn as reference values (%s): "
              "see --ref-above" % (args.ref_above,
                                   ", ".join(str(t) for t in sorted(ref_seen))))


if __name__ == "__main__":
    main()
