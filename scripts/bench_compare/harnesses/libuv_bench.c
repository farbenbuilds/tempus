#include "libuv_common.h"

#include <errno.h>
#include <limits.h>

static const char *const k_library = "libuv";
static const char *const k_backend = "epoll";
static const char *const k_revision = "3d2c5a560f3a20c56a88efdcac93be21fe740596";

uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

uint64_t elapsed_ns(uint64_t start_ns, uint64_t end_ns) {
    return end_ns >= start_ns ? end_ns - start_ns : 0;
}

static int read_proc_status_kib(const char *marker, uint64_t *out) {
    FILE *file = fopen("/proc/self/status", "r");
    if (file == NULL) return -1;
    char line[256];
    size_t marker_len = strlen(marker);
    int status = -1;
    while (fgets(line, sizeof(line), file) != NULL) {
        if (strncmp(line, marker, marker_len) != 0) continue;
        const char *cursor = line + marker_len;
        while (*cursor == ' ' || *cursor == '\t') ++cursor;
        if (*cursor < '0' || *cursor > '9') continue;
        char *end = NULL;
        unsigned long long value = strtoull(cursor, &end, 10);
        if (end == cursor || value == 0) continue;
        if (value > UINT64_MAX / UINT64_C(1024)) {
            *out = UINT64_MAX;
        } else {
            *out = (uint64_t)value * UINT64_C(1024);
        }
        status = 0;
        break;
    }
    fclose(file);
    return status;
}

uint64_t peak_rss_bytes(void) {
    uint64_t vmhwm = 0;
    if (read_proc_status_kib("VmHWM:", &vmhwm) == 0 && vmhwm > 0) return vmhwm;
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0) return 0;
    if (usage.ru_maxrss <= 0) return 0;
    return (uint64_t)usage.ru_maxrss * UINT64_C(1024);
}

void fill_payload(uint8_t *dst, size_t len, uint64_t seed) {
    uint64_t state = seed;
    for (size_t i = 0; i < len; ++i) {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        dst[i] = (uint8_t)('a' + ((state * UINT64_C(0x2545f4914f6cdd1d)) % 25));
    }
}

uint32_t active_count(uint32_t handles, uint32_t iterations, uint32_t limit) {
    uint32_t wanted = handles < iterations ? handles : iterations;
    return wanted < limit ? wanted : limit;
}

uint32_t quota_for(uint32_t index, uint32_t active, uint32_t iterations) {
    uint32_t base = iterations / active;
    uint32_t remainder = iterations % active;
    return base + (index < remainder ? 1U : 0U);
}

void record_sample(uint64_t *samples, size_t *count, uint64_t value) {
    if (samples == NULL || count == NULL) return;
    if (*count >= COMMON_MAX_SAMPLES) return;
    samples[*count] = value;
    (*count)++;
}

static int compare_u64(const void *left, const void *right) {
    uint64_t a = *(const uint64_t *)left;
    uint64_t b = *(const uint64_t *)right;
    return (a > b) - (a < b);
}

static uint64_t sorted_value(const uint64_t *samples, size_t count, unsigned pct) {
    if (count == 0) return 0;
    if (pct == 0) return samples[0];
    uint64_t rank = ((uint64_t)pct * (uint64_t)count + 99U) / 100U;
    size_t index = (size_t)(rank > 0 ? rank - 1 : 0);
    if (index >= count) index = count - 1;
    return samples[index];
}

void compute_percentiles(uint64_t *samples, size_t count, uint64_t *p50, uint64_t *p99) {
    if (count == 0) {
        *p50 = 0;
        *p99 = 0;
        return;
    }
    qsort(samples, count, sizeof(uint64_t), compare_u64);
    *p50 = sorted_value(samples, count, 50);
    *p99 = sorted_value(samples, count, 99);
}

uint64_t throughput_ops_per_sec(uint64_t completed, uint64_t elapsed) {
    if (elapsed == 0) return 0;
    unsigned __int128 raw = ((unsigned __int128)completed * UINT64_C(1000000000)) / elapsed;
    if (raw > (unsigned __int128)UINT64_MAX) return UINT64_MAX;
    return (uint64_t)raw;
}

const char *workload_name(WorkloadKind workload) {
    switch (workload) {
        case WORKLOAD_TIMER_CHURN: return "timer_churn";
        case WORKLOAD_ASYNC_WAKE: return "async_wake";
        case WORKLOAD_TCP_ECHO: return "tcp_echo";
        case WORKLOAD_UDP_EXCHANGE: return "udp_exchange";
        case WORKLOAD_CANCELLATION: return "cancellation";
        case WORKLOAD_CLOSE_DRAIN: return "close_drain";
    }
    return "unknown";
}

uint64_t expected_bytes(WorkloadKind workload, const Spec *spec) {
    if (workload == WORKLOAD_TCP_ECHO || workload == WORKLOAD_UDP_EXCHANGE) {
        return UINT64_C(2) * (uint64_t)spec->iterations * (uint64_t)spec->payload_len;
    }
    return 0;
}

int validate_outcome(WorkloadKind workload, const Spec *spec, const Outcome *outcome) {
    if (outcome->failures != 0) return -1;
    if (outcome->completed != (uint64_t)spec->iterations) return -1;
    if (outcome->bytes != expected_bytes(workload, spec)) return -1;
    return 0;
}

int run_loop_bounded(uv_loop_t *loop) {
    uint64_t start_ns = now_ns();
    size_t steps = 0;
    for (;;) {
        if (uv_run(loop, UV_RUN_NOWAIT) == 0) return 0;
        steps++;
        if (steps % 64 == 0 && elapsed_ns(start_ns, now_ns()) >= COMMON_TIMEOUT_NS) {
            return -1;
        }
        if (steps % 64 == 0) sched_yield();
    }
}

static int workload_from_name(const char *name, WorkloadKind *out) {
    static const struct {
        const char *name;
        WorkloadKind kind;
    } table[] = {
        {"timer_churn", WORKLOAD_TIMER_CHURN},
        {"async_wake", WORKLOAD_ASYNC_WAKE},
        {"tcp_echo", WORKLOAD_TCP_ECHO},
        {"udp_exchange", WORKLOAD_UDP_EXCHANGE},
        {"cancellation", WORKLOAD_CANCELLATION},
        {"close_drain", WORKLOAD_CLOSE_DRAIN},
    };
    for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); ++i) {
        if (strcmp(name, table[i].name) == 0) {
            *out = table[i].kind;
            return 0;
        }
    }
    return -1;
}

static Spec default_spec(WorkloadKind workload) {
    Spec spec = {0, 0, 0, COMMON_DEFAULT_SEED};
    switch (workload) {
        case WORKLOAD_TIMER_CHURN: spec.handles = 256; spec.iterations = 10000; break;
        case WORKLOAD_ASYNC_WAKE: spec.handles = 32; spec.iterations = 5000; break;
        case WORKLOAD_TCP_ECHO:
            spec.handles = 16; spec.iterations = 2000; spec.payload_len = 1024; break;
        case WORKLOAD_UDP_EXCHANGE:
            spec.handles = 16; spec.iterations = 5000; spec.payload_len = 512; break;
        case WORKLOAD_CANCELLATION: spec.handles = 64; spec.iterations = 2000; break;
        case WORKLOAD_CLOSE_DRAIN: spec.handles = 64; spec.iterations = 1000; break;
    }
    return spec;
}

static int parse_u64_value(const char *text, uint64_t *out) {
    if (text == NULL || text[0] == '\0') return -1;
    int base = 10;
    const char *digits = text;
    if (text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
        base = 16;
        digits = text + 2;
        if (*digits == '\0') return -1;
    }
    errno = 0;
    char *end = NULL;
    unsigned long long value = strtoull(digits, &end, base);
    if (errno != 0 || end == digits || *end != '\0') return -1;
    *out = (uint64_t)value;
    return 0;
}

static int validate_spec(WorkloadKind workload, const Spec *spec) {
    if (spec->handles == 0) return -1;
    switch (workload) {
        case WORKLOAD_TIMER_CHURN:
        case WORKLOAD_ASYNC_WAKE:
        case WORKLOAD_CANCELLATION:
        case WORKLOAD_CLOSE_DRAIN:
            return spec->handles <= COMMON_MAX_HANDLES ? 0 : -1;
        case WORKLOAD_TCP_ECHO:
        case WORKLOAD_UDP_EXCHANGE:
            if (spec->handles > COMMON_MAX_PAIRS) return -1;
            if (spec->payload_len == 0 || spec->payload_len > COMMON_MAX_PAYLOAD) return -1;
            return 0;
    }
    return -1;
}

static int parse_options(int argc, char **argv, WorkloadKind *workload_out, Spec *spec_out) {
    int have_workload = 0;
    WorkloadKind workload = WORKLOAD_TIMER_CHURN;
    for (int i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        if (strncmp(arg, "--workload=", 11) == 0) {
            if (workload_from_name(arg + 11, &workload) != 0) return -1;
            have_workload = 1;
            continue;
        }
        if (strncmp(arg, "--handles=", 10) == 0 || strncmp(arg, "--iterations=", 13) == 0 ||
            strncmp(arg, "--payload-len=", 14) == 0 || strncmp(arg, "--seed=", 7) == 0) {
            continue;
        }
        return -1;
    }
    if (!have_workload) return -1;
    Spec spec = default_spec(workload);
    for (int i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        uint64_t value = 0;
        if (strncmp(arg, "--handles=", 10) == 0) {
            if (parse_u64_value(arg + 10, &value) != 0 || value > UINT32_MAX) return -1;
            spec.handles = (uint32_t)value;
            continue;
        }
        if (strncmp(arg, "--iterations=", 13) == 0) {
            if (parse_u64_value(arg + 13, &value) != 0 || value > UINT32_MAX) return -1;
            spec.iterations = (uint32_t)value;
            continue;
        }
        if (strncmp(arg, "--payload-len=", 14) == 0) {
            if (parse_u64_value(arg + 14, &value) != 0 || value > SIZE_MAX) return -1;
            spec.payload_len = (size_t)value;
            continue;
        }
        if (strncmp(arg, "--seed=", 7) == 0) {
            if (parse_u64_value(arg + 7, &value) != 0) return -1;
            spec.seed = value;
        }
    }
    if (validate_spec(workload, &spec) != 0) return -1;
    *workload_out = workload;
    *spec_out = spec;
    return 0;
}

static void print_result(const Result *result) {
    printf(
        "{\"library\":\"%s\",\"backend\":\"%s\",\"revision\":\"%s\","
        "\"optimize_mode\":\"ReleaseFast\",\"workload\":\"%s\","
        "\"spec\":{\"handles\":%u,\"iterations\":%u,\"payload_len\":%llu,"
        "\"seed\":%llu},"
        "\"outcome\":{\"completed\":%llu,\"bytes\":%llu,\"failures\":%llu},"
        "\"stats\":{\"elapsed_ns\":%llu,\"throughput_ops_per_sec\":%llu,"
        "\"p50_ns\":%llu,\"p99_ns\":%llu,\"peak_rss_bytes\":%llu},"
        "\"skipped\":%s,\"reason\":\"%s\"}\n",
        k_library,
        k_backend,
        k_revision,
        result->workload_name,
        (unsigned)result->spec.handles,
        (unsigned)result->spec.iterations,
        (unsigned long long)result->spec.payload_len,
        (unsigned long long)result->spec.seed,
        (unsigned long long)result->outcome.completed,
        (unsigned long long)result->outcome.bytes,
        (unsigned long long)result->outcome.failures,
        (unsigned long long)result->elapsed_ns,
        (unsigned long long)result->throughput_ops_per_sec,
        (unsigned long long)result->p50_ns,
        (unsigned long long)result->p99_ns,
        (unsigned long long)result->peak_rss_bytes,
        result->skipped ? "true" : "false",
        result->reason != NULL ? result->reason : "");
}

int main(int argc, char **argv) {
    WorkloadKind workload = WORKLOAD_TIMER_CHURN;
    Spec spec = default_spec(workload);
    if (parse_options(argc, argv, &workload, &spec) != 0) {
        fprintf(stderr, "usage: libuv-bench --workload=<name> [--handles=N] "
                        "[--iterations=N] [--payload-len=N] [--seed=N]\n");
        return 1;
    }
    Result result;
    memset(&result, 0, sizeof(result));
    result.workload = workload;
    result.workload_name = workload_name(workload);
    result.spec = spec;
    uint64_t *samples = calloc(COMMON_MAX_SAMPLES, sizeof(uint64_t));
    if (samples == NULL) {
        fprintf(stderr, "error: sample allocation failed\n");
        return 1;
    }
    size_t sample_count = 0;
    result.samples = samples;
    result.sample_count = &sample_count;
    if (workload == WORKLOAD_CANCELLATION) {
        result.skipped = 1;
        result.reason = "no_async_udp_recv_cancel_callback";
        print_result(&result);
        free(samples);
        return 0;
    }
    uint64_t start_ns = now_ns();
    int status = 0;
    switch (workload) {
        case WORKLOAD_TIMER_CHURN: status = run_timer_churn(&spec, &result); break;
        case WORKLOAD_ASYNC_WAKE: status = run_async_wake(&spec, &result); break;
        case WORKLOAD_TCP_ECHO: status = run_tcp_echo(&spec, &result); break;
        case WORKLOAD_UDP_EXCHANGE: status = run_udp_exchange(&spec, &result); break;
        case WORKLOAD_CLOSE_DRAIN: status = run_close_drain(&spec, &result); break;
        case WORKLOAD_CANCELLATION: status = 1; break;
    }
    uint64_t end_ns = now_ns();
    if (status != 0) {
        fprintf(stderr, "error: %s workload failed\n", result.workload_name);
        free(samples);
        return 1;
    }
    result.elapsed_ns = elapsed_ns(start_ns, end_ns);
    result.throughput_ops_per_sec = throughput_ops_per_sec(result.outcome.completed, result.elapsed_ns);
    compute_percentiles(samples, sample_count, &result.p50_ns, &result.p99_ns);
    result.peak_rss_bytes = peak_rss_bytes();
    print_result(&result);
    if (validate_outcome(workload, &spec, &result.outcome) != 0) {
        fprintf(stderr,
                "error: invalid outcome for %s: completed=%llu bytes=%llu failures=%llu "
                "expected_completed=%u expected_bytes=%llu\n",
                result.workload_name,
                (unsigned long long)result.outcome.completed,
                (unsigned long long)result.outcome.bytes,
                (unsigned long long)result.outcome.failures,
                (unsigned)spec.iterations,
                (unsigned long long)expected_bytes(workload, &spec));
        free(samples);
        return 1;
    }
    free(samples);
    return 0;
}
