/* SPDX-License-Identifier: GPL-2.0 */
/*
 * path_sl2.c - Skip List V2 검색 경로 카운터 모듈
 *
 * 카운터는 이 모듈에서만 켠다. Makefile 의 ccflags-y 로 켜면 bench_* 까지
 * 카운터가 박힌 채 빌드되어 처리량 측정이 달라진다.
 */
#define DS_PATH_STATS

#include "../ds/skiplist_v2.c"
#include "path_probe.h"
