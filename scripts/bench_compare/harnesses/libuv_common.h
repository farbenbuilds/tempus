#ifndef TEMPUS_BENCH_LIBUV_COMMON_H
#define TEMPUS_BENCH_LIBUV_COMMON_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>
#include <sched.h>
#include <uv.h>

#define COMMON_MAX_HANDLES 256U
#define COMMON_MAX_PAIRS 32U
#define COMMON_MAX_PAYLOAD 1024U
#define COMMON_MAX_SAMPLES 16384U
#define COMMON_DEFAULT_SEED UINT64_C(0x9e3779b97f4a7c15)
#define COMMON_TIMEOUT_NS (UINT64_C(10) * UINT64_C(1000000000))

typedef enum {
    WORKLOAD_TIMER_CHURN = 0,
    WORKLOAD_ASYNC_WAKE = 1,
    WORKLOAD_TCP_ECHO = 2,
    WORKLOAD_UDP_EXCHANGE = 3,
    WORKLOAD_CANCELLATION = 4,
    WORKLOAD_CLOSE_DRAIN = 5
} WorkloadKind;

typedef struct {
    uint32_t handles;
    uint32_t iterations;
    size_t payload_len;
    uint64_t seed;
} Spec;

typedef struct {
    uint64_t completed;
    uint64_t bytes;
    uint64_t failures;
} Outcome;

typedef struct {
    WorkloadKind workload;
    const char *workload_name;
    Spec spec;
    Outcome outcome;
    uint64_t elapsed_ns;
    uint64_t throughput_ops_per_sec;
    uint64_t p50_ns;
    uint64_t p99_ns;
    uint64_t peak_rss_bytes;
    int skipped;
    const char *reason;
    uint64_t *samples;
    size_t *sample_count;
} Result;

uint64_t now_ns(void);
uint64_t elapsed_ns(uint64_t start_ns, uint64_t end_ns);
uint64_t peak_rss_bytes(void);
void fill_payload(uint8_t *dst, size_t len, uint64_t seed);
uint32_t active_count(uint32_t handles, uint32_t iterations, uint32_t limit);
uint32_t quota_for(uint32_t index, uint32_t active, uint32_t iterations);
void record_sample(uint64_t *samples, size_t *count, uint64_t value);
void compute_percentiles(uint64_t *samples, size_t count, uint64_t *p50, uint64_t *p99);
uint64_t throughput_ops_per_sec(uint64_t completed, uint64_t elapsed);
const char *workload_name(WorkloadKind workload);
uint64_t expected_bytes(WorkloadKind workload, const Spec *spec);
int validate_outcome(WorkloadKind workload, const Spec *spec, const Outcome *outcome);
int run_loop_bounded(uv_loop_t *loop);

int run_timer_churn(const Spec *spec, Result *result);
int run_async_wake(const Spec *spec, Result *result);
int run_close_drain(const Spec *spec, Result *result);
int run_tcp_echo(const Spec *spec, Result *result);
int run_udp_exchange(const Spec *spec, Result *result);

#endif
