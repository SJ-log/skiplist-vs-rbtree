# 구현 하나 + harness = 모듈 하나
# 구현 파일이 생기면 해당 두 줄의 주석을 푼다.

obj-m += bench_dummy.o
bench_dummy-objs := harness/harness.o ds/dummy.o


obj-m += bench_rb.o
bench_rb-objs := harness/harness.o ds/rbtree_lock.o

obj-m += bench_rbw.o
bench_rbw-objs := harness/harness.o ds/rbtree_rw.o

obj-m += bench_sl1.o
bench_sl1-objs := harness/harness.o ds/skiplist_v1.o

obj-m += bench_sl2.o
bench_sl2-objs := harness/harness.o ds/skiplist_v2.o

obj-m += bench_xa.o
bench_xa-objs := harness/harness.o ds/xarray.o

# obj-m += bench_rcu.o
# bench_rcu-objs := harness/harness.o ds/skiplist_rcu.o

ccflags-y := -I$(src)/include

# v2 재시도 카운터를 켜려면: make SL2_STATS=1
# destroy 가 STAT 한 줄을 남긴다. 세는 것 자체가 비용이므로 분석할 때만 켜고,
# 처리량을 재기 전에는 옵션 없이 다시 make 한다.
ifeq ($(SL2_STATS),1)
ccflags-y += -DSL2_STATS
endif

KDIR ?= /lib/modules/$(shell uname -r)/build

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean

# Build the rbtree variant that defers frees (comparison only) with: make RBT_DEFER=1
ifeq ($(RBT_DEFER),1)
obj-m += bench_rbd.o
bench_rbd-objs := harness/harness.o ds/rbtree_defer.o
endif

# Build validator tests with: make SL_VALIDATE_TEST=1
ifeq ($(SL_VALIDATE_TEST),1)
obj-m += test_sl_validate.o
test_sl_validate-objs := tests/skiplist_validate.o tests/skiplist_validate_test.o
endif

# Build V1 operation tests with: make SL_V1_TEST=1
ifeq ($(SL_V1_TEST),1)
obj-m += test_sl1.o
test_sl1-objs := tests/skiplist_v1_test.o tests/skiplist_validate.o
endif

# Build concurrent V1 tests with: make SL_V1_CONCURRENT_TEST=1
ifeq ($(SL_V1_CONCURRENT_TEST),1)
obj-m += test_sl1_concurrent.o
test_sl1_concurrent-objs := tests/skiplist_v1_concurrent_test.o tests/skiplist_validate.o
endif

# Build V2 operation tests with: make SL_V2_TEST=1
ifeq ($(SL_V2_TEST),1)
obj-m += test_sl2.o
test_sl2-objs := tests/skiplist_v2_test.o tests/skiplist_validate.o
endif

# Build concurrent V2 tests with: make SL_V2_CONCURRENT_TEST=1
ifeq ($(SL_V2_CONCURRENT_TEST),1)
obj-m += test_sl2_concurrent.o
test_sl2_concurrent-objs := tests/skiplist_v2_concurrent_test.o tests/skiplist_validate.o
endif


# Build common mixed-operation tests with: make DS_MIXED_STRESS=1
ifeq ($(DS_MIXED_STRESS),1)
obj-m += test_mixed_rb.o
test_mixed_rb-objs := tests/ds_mixed_stress.o ds/rbtree_lock.o

obj-m += test_mixed_rbw.o
test_mixed_rbw-objs := tests/ds_mixed_stress.o ds/rbtree_rw.o

obj-m += test_mixed_sl1.o
test_mixed_sl1-objs := tests/ds_mixed_stress.o ds/skiplist_v1.o

obj-m += test_mixed_sl2.o
test_mixed_sl2-objs := tests/ds_mixed_stress.o ds/skiplist_v2.o


obj-m += test_mixed_xa.o
test_mixed_xa-objs := tests/ds_mixed_stress.o ds/xarray.o

endif

# Diagnostic search-path counters. Do not use these modules for throughput.
# DS_PATH_STATS 를 ccflags-y 로 켜지 않는다. 전역 플래그라 bench_* 까지
# 카운터가 박힌 채 빌드되고, 그 모듈은 STAT 줄을 남기지 않아 run_bench.sh 가
# 걸러내지 못한다. 카운터는 tests/path_*.c 가 스스로 #define 한다.
ifeq ($(DS_PATH_STATS),1)
obj-m += test_path_rb.o
test_path_rb-objs := tests/path_rb.o

obj-m += test_path_sl1.o
test_path_sl1-objs := tests/path_sl1.o

obj-m += test_path_sl2.o
test_path_sl2-objs := tests/path_sl2.o
endif
