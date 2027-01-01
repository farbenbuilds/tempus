#include "libuv_common.h"

typedef struct TimerChurnState TimerChurnState;

typedef struct {
    TimerChurnState *state;
    uv_timer_t timer;
    uint32_t quota;
    uint32_t fired;
    uint64_t armed_ns;
} TimerSlot;

struct TimerChurnState {
    uv_loop_t loop;
    TimerSlot *slots;
    Result *result;
};

static void on_timer_close(uv_handle_t *handle) {
    (void)handle;
}

static void on_timer(uv_timer_t *handle) {
    TimerSlot *slot = (TimerSlot *)uv_handle_get_data((uv_handle_t *)handle);
    TimerChurnState *state = slot->state;
    uint64_t now = now_ns();
    record_sample(state->result->samples, state->result->sample_count,
                  elapsed_ns(slot->armed_ns, now));
    state->result->outcome.completed++;
    slot->fired++;
    if (slot->fired < slot->quota) {
        slot->armed_ns = now;
        if (uv_timer_start(&slot->timer, on_timer, 0, 0) != 0) {
            state->result->outcome.failures++;
            uv_close((uv_handle_t *)&slot->timer, on_timer_close);
        }
        return;
    }
    uv_close((uv_handle_t *)&slot->timer, on_timer_close);
}

int run_timer_churn(const Spec *spec, Result *result) {
    uint32_t active = active_count(spec->handles, spec->iterations, COMMON_MAX_HANDLES);
    if (active == 0) return 0;
    TimerChurnState state;
    memset(&state, 0, sizeof(state));
    state.result = result;
    if (uv_loop_init(&state.loop) != 0) return 1;
    TimerSlot *slots = (TimerSlot *)calloc(active, sizeof(TimerSlot));
    if (slots == NULL) {
        uv_loop_close(&state.loop);
        return 1;
    }
    state.slots = slots;
    for (uint32_t i = 0; i < active; ++i) {
        TimerSlot *slot = &slots[i];
        slot->state = &state;
        slot->quota = quota_for(i, active, spec->iterations);
        if (uv_timer_init(&state.loop, &slot->timer) != 0) {
            result->outcome.failures++;
            continue;
        }
        uv_handle_set_data((uv_handle_t *)&slot->timer, slot);
        slot->armed_ns = now_ns();
        if (uv_timer_start(&slot->timer, on_timer, 0, 0) != 0) {
            result->outcome.failures++;
            uv_close((uv_handle_t *)&slot->timer, on_timer_close);
        }
    }
    if (run_loop_bounded(&state.loop) != 0) {
        uv_loop_close(&state.loop);
        free(slots);
        return 1;
    }
    uv_loop_close(&state.loop);
    free(slots);
    return 0;
}

typedef struct AsyncWakeState AsyncWakeState;

typedef struct {
    AsyncWakeState *state;
    uv_async_t handle;
    uint32_t quota;
    uint32_t received;
} AsyncSlot;

struct AsyncWakeState {
    uv_loop_t loop;
    AsyncSlot *slots;
    uint32_t active;
    uint64_t total;
    uint64_t completed;
    uint64_t failures;
    uint64_t *samples;
    size_t *sample_count;
    _Atomic uint64_t sent_ns;
    _Atomic int helper_failed;
    _Atomic int abort_flag;
    uv_sem_t sem;
    uv_thread_t thread;
};

static void on_async_close(uv_handle_t *handle) {
    (void)handle;
}

static void on_async(uv_async_t *handle) {
    AsyncSlot *slot = (AsyncSlot *)uv_handle_get_data((uv_handle_t *)handle);
    AsyncWakeState *state = slot->state;
    if (atomic_load_explicit(&state->abort_flag, memory_order_acquire)) return;
    if (atomic_load_explicit(&state->helper_failed, memory_order_acquire)) {
        state->failures++;
        uv_stop(&state->loop);
        return;
    }
    uint64_t now = now_ns();
    uint64_t sent = atomic_load_explicit(&state->sent_ns, memory_order_acquire);
    record_sample(state->samples, state->sample_count, elapsed_ns(sent, now));
    state->completed++;
    slot->received++;
    uv_sem_post(&state->sem);
    if (state->completed >= state->total) uv_stop(&state->loop);
}

static void async_wake_helper(void *arg) {
    AsyncWakeState *state = (AsyncWakeState *)arg;
    for (uint32_t i = 0; i < state->active; ++i) {
        AsyncSlot *slot = &state->slots[i];
        uint32_t remaining = slot->quota;
        while (remaining > 0) {
            remaining--;
            if (atomic_load_explicit(&state->abort_flag, memory_order_acquire)) return;
            uint64_t now = now_ns();
            atomic_store_explicit(&state->sent_ns, now, memory_order_release);
            if (uv_async_send(&slot->handle) != 0) {
                atomic_store_explicit(&state->helper_failed, 1, memory_order_release);
                if (state->active > 0) (void)uv_async_send(&state->slots[0].handle);
                return;
            }
            uv_sem_wait(&state->sem);
            if (atomic_load_explicit(&state->abort_flag, memory_order_acquire)) return;
        }
    }
}

int run_async_wake(const Spec *spec, Result *result) {
    uint32_t active = active_count(spec->handles, spec->iterations, COMMON_MAX_HANDLES);
    if (active == 0) return 0;
    AsyncWakeState state;
    memset(&state, 0, sizeof(state));
    state.active = active;
    state.total = spec->iterations;
    state.samples = result->samples;
    state.sample_count = result->sample_count;
    atomic_init(&state.sent_ns, 0);
    atomic_init(&state.helper_failed, 0);
    atomic_init(&state.abort_flag, 0);
    if (uv_loop_init(&state.loop) != 0) return 1;
    if (uv_sem_init(&state.sem, 0) != 0) {
        uv_loop_close(&state.loop);
        return 1;
    }
    AsyncSlot *slots = (AsyncSlot *)calloc(active, sizeof(AsyncSlot));
    if (slots == NULL) {
        uv_sem_destroy(&state.sem);
        uv_loop_close(&state.loop);
        return 1;
    }
    state.slots = slots;
    uint32_t initialized = 0;
    for (uint32_t i = 0; i < active; ++i) {
        AsyncSlot *slot = &slots[i];
        slot->state = &state;
        slot->quota = quota_for(i, active, spec->iterations);
        if (uv_async_init(&state.loop, &slot->handle, on_async) != 0) {
            for (uint32_t j = 0; j < initialized; ++j) {
                uv_close((uv_handle_t *)&slots[j].handle, on_async_close);
            }
            (void)run_loop_bounded(&state.loop);
            uv_loop_close(&state.loop);
            uv_sem_destroy(&state.sem);
            free(slots);
            return 1;
        }
        uv_handle_set_data((uv_handle_t *)&slot->handle, slot);
        initialized++;
    }
    if (uv_thread_create(&state.thread, async_wake_helper, &state) != 0) {
        for (uint32_t i = 0; i < initialized; ++i) {
            uv_close((uv_handle_t *)&slots[i].handle, on_async_close);
        }
        (void)run_loop_bounded(&state.loop);
        uv_loop_close(&state.loop);
        uv_sem_destroy(&state.sem);
        free(slots);
        return 1;
    }
    uint64_t start_ns = now_ns();
    size_t steps = 0;
    int timed_out = 0;
    while (state.completed < state.total && state.failures == 0 &&
           !atomic_load_explicit(&state.helper_failed, memory_order_acquire)) {
        uv_run(&state.loop, UV_RUN_NOWAIT);
        steps++;
        if (steps % 64 == 0 && elapsed_ns(start_ns, now_ns()) >= COMMON_TIMEOUT_NS) {
            timed_out = 1;
            break;
        }
        if (steps % 64 == 0) sched_yield();
    }
    atomic_store_explicit(&state.abort_flag, 1, memory_order_release);
    uv_sem_post(&state.sem);
    uv_thread_join(&state.thread);
    result->outcome.completed = state.completed;
    result->outcome.failures += state.failures;
    for (uint32_t i = 0; i < active; ++i) {
        uv_close((uv_handle_t *)&slots[i].handle, on_async_close);
    }
    (void)run_loop_bounded(&state.loop);
    uv_loop_close(&state.loop);
    uv_sem_destroy(&state.sem);
    free(slots);
    return timed_out ? 1 : 0;
}

typedef struct CloseDrainState CloseDrainState;

typedef struct {
    CloseDrainState *state;
    uint32_t index;
    uint32_t quota;
    uint32_t remaining;
    bool active;
    bool use_async;
    uint64_t started_ns;
    uv_timer_t timer;
    uv_async_t async_handle;
} CloseSlot;

struct CloseDrainState {
    uv_loop_t loop;
    CloseSlot *slots;
    uint32_t active_count;
    uint64_t total;
    uint64_t completed;
    uint64_t failures;
    uint64_t progress;
    Result *result;
};

static void on_close_drain_close(uv_handle_t *handle) {
    CloseSlot *slot = (CloseSlot *)uv_handle_get_data(handle);
    CloseDrainState *state = slot->state;
    slot->active = false;
    state->completed++;
    state->progress++;
    uint64_t now = now_ns();
    record_sample(state->result->samples, state->result->sample_count,
                  elapsed_ns(slot->started_ns, now));
}

static void on_close_drain_timer(uv_timer_t *handle) {
    CloseSlot *slot = (CloseSlot *)uv_handle_get_data((uv_handle_t *)handle);
    slot->state->failures++;
}

static void on_close_drain_async(uv_async_t *handle) {
    CloseSlot *slot = (CloseSlot *)uv_handle_get_data((uv_handle_t *)handle);
    slot->state->failures++;
}

static void start_close_slot(CloseSlot *slot) {
    CloseDrainState *state = slot->state;
    slot->remaining--;
    slot->active = true;
    slot->started_ns = now_ns();
    if (slot->use_async) {
        if (uv_async_init(&state->loop, &slot->async_handle, on_close_drain_async) != 0) {
            state->failures++;
            slot->active = false;
            return;
        }
        uv_handle_set_data((uv_handle_t *)&slot->async_handle, slot);
        uv_close((uv_handle_t *)&slot->async_handle, on_close_drain_close);
        return;
    }
    if (uv_timer_init(&state->loop, &slot->timer) != 0) {
        state->failures++;
        slot->active = false;
        return;
    }
    uv_handle_set_data((uv_handle_t *)&slot->timer, slot);
    if (uv_timer_start(&slot->timer, on_close_drain_timer, UINT64_C(86400000), 0) != 0) {
        state->failures++;
    }
    uv_close((uv_handle_t *)&slot->timer, on_close_drain_close);
}

static void start_ready_close_slots(CloseDrainState *state) {
    for (uint32_t i = 0; i < state->active_count; ++i) {
        CloseSlot *slot = &state->slots[i];
        if (slot->active || slot->remaining == 0) continue;
        start_close_slot(slot);
    }
}

int run_close_drain(const Spec *spec, Result *result) {
    uint32_t active = active_count(spec->handles, spec->iterations, COMMON_MAX_HANDLES);
    if (active == 0) return 0;
    CloseDrainState state;
    memset(&state, 0, sizeof(state));
    state.active_count = active;
    state.total = spec->iterations;
    state.result = result;
    if (uv_loop_init(&state.loop) != 0) return 1;
    CloseSlot *slots = (CloseSlot *)calloc(active, sizeof(CloseSlot));
    if (slots == NULL) {
        uv_loop_close(&state.loop);
        return 1;
    }
    state.slots = slots;
    for (uint32_t i = 0; i < active; ++i) {
        CloseSlot *slot = &slots[i];
        slot->state = &state;
        slot->index = i;
        slot->quota = quota_for(i, active, spec->iterations);
        slot->remaining = slot->quota;
        slot->use_async = (i % 2U) == 1U;
    }
    start_ready_close_slots(&state);
    uint64_t start_ns = now_ns();
    size_t steps = 0;
    size_t idle_steps = 0;
    uint64_t last_progress = state.progress;
    while (state.completed < state.total) {
        uv_run(&state.loop, UV_RUN_NOWAIT);
        start_ready_close_slots(&state);
        steps++;
        if (state.completed >= state.total) break;
        if (steps % 64 == 0 && elapsed_ns(start_ns, now_ns()) >= COMMON_TIMEOUT_NS) {
            free(slots);
            return 1;
        }
        if (state.progress != last_progress) {
            last_progress = state.progress;
            idle_steps = 0;
            continue;
        }
        idle_steps++;
        if (idle_steps % 64 == 0) sched_yield();
    }
    uv_loop_close(&state.loop);
    result->outcome.completed = state.completed;
    result->outcome.failures += state.failures;
    free(slots);
    return 0;
}
