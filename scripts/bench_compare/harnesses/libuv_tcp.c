#include "libuv_common.h"

#include <netinet/in.h>

typedef struct TcpEchoState TcpEchoState;

typedef struct {
    TcpEchoState *state;
    uint32_t index;
    uint32_t quota;
    uint32_t rounds;
    uv_tcp_t listener;
    uv_tcp_t client;
    uv_tcp_t server;
    uv_connect_t connect_req;
    uv_write_t client_write_req;
    uv_write_t server_write_req;
    bool listener_ready;
    bool client_ready;
    bool server_ready;
    bool finishing;
    size_t client_read_len;
    size_t server_read_len;
    uint64_t round_started_ns;
    uint8_t client_buf[COMMON_MAX_PAYLOAD];
    uint8_t server_buf[COMMON_MAX_PAYLOAD];
} TcpSlot;

struct TcpEchoState {
    uv_loop_t loop;
    TcpSlot *slots;
    uint32_t active;
    size_t payload_len;
    uint8_t payload[COMMON_MAX_PAYLOAD];
    Result *result;
};

static void on_tcp_close(uv_handle_t *handle) {
    (void)handle;
}

static void on_tcp_alloc(uv_handle_t *handle, size_t suggested_size, uv_buf_t *buf) {
    (void)suggested_size;
    TcpSlot *slot = (TcpSlot *)uv_handle_get_data(handle);
    TcpEchoState *state = slot->state;
    if (slot->finishing) {
        buf->base = NULL;
        buf->len = 0;
        return;
    }
    if (handle == (uv_handle_t *)&slot->client) {
        buf->base = (char *)slot->client_buf + slot->client_read_len;
        buf->len = state->payload_len - slot->client_read_len;
        return;
    }
    buf->base = (char *)slot->server_buf + slot->server_read_len;
    buf->len = state->payload_len - slot->server_read_len;
}

static void fail_tcp_pair(TcpSlot *slot);
static void on_client_write(uv_write_t *req, int status);
static void on_server_write(uv_write_t *req, int status);
static void on_tcp_read(uv_stream_t *stream, ssize_t nread, const uv_buf_t *buf);

static void finish_tcp_pair(TcpSlot *slot) {
    if (slot->finishing) return;
    slot->finishing = true;
    if (slot->listener_ready) uv_close((uv_handle_t *)&slot->listener, on_tcp_close);
    if (slot->client_ready) uv_close((uv_handle_t *)&slot->client, on_tcp_close);
    if (slot->server_ready) uv_close((uv_handle_t *)&slot->server, on_tcp_close);
}

static void fail_tcp_pair(TcpSlot *slot) {
    if (slot->finishing) return;
    slot->state->result->outcome.failures++;
    finish_tcp_pair(slot);
}

static void start_server_read(TcpSlot *slot);

static void start_client_round(TcpSlot *slot) {
    if (slot->finishing) return;
    TcpEchoState *state = slot->state;
    slot->round_started_ns = now_ns();
    uv_buf_t buf = uv_buf_init((char *)state->payload, (unsigned int)state->payload_len);
    slot->client_write_req.data = slot;
    if (uv_write(&slot->client_write_req, (uv_stream_t *)&slot->client, &buf, 1,
                 on_client_write) != 0) {
        fail_tcp_pair(slot);
    }
}

static void start_client_read(TcpSlot *slot) {
    if (slot->finishing) return;
    slot->client_read_len = 0;
    if (uv_read_start((uv_stream_t *)&slot->client, on_tcp_alloc, on_tcp_read) != 0) {
        fail_tcp_pair(slot);
    }
}

static void start_server_read(TcpSlot *slot) {
    if (slot->finishing) return;
    slot->server_read_len = 0;
    if (uv_read_start((uv_stream_t *)&slot->server, on_tcp_alloc, on_tcp_read) != 0) {
        fail_tcp_pair(slot);
    }
}

static void start_server_write(TcpSlot *slot) {
    TcpEchoState *state = slot->state;
    uv_buf_t buf = uv_buf_init((char *)slot->server_buf, (unsigned int)state->payload_len);
    slot->server_write_req.data = slot;
    if (uv_write(&slot->server_write_req, (uv_stream_t *)&slot->server, &buf, 1,
                 on_server_write) != 0) {
        fail_tcp_pair(slot);
    }
}

static void on_connect(uv_connect_t *req, int status) {
    TcpSlot *slot = (TcpSlot *)req->data;
    if (slot->finishing) return;
    if (status < 0) {
        fail_tcp_pair(slot);
        return;
    }
    start_client_round(slot);
}

static void on_connection(uv_stream_t *server, int status) {
    TcpSlot *slot = (TcpSlot *)uv_handle_get_data((uv_handle_t *)server);
    if (slot->finishing) return;
    if (status < 0) {
        fail_tcp_pair(slot);
        return;
    }
    TcpEchoState *state = slot->state;
    if (uv_tcp_init(&state->loop, &slot->server) != 0) {
        fail_tcp_pair(slot);
        return;
    }
    slot->server_ready = true;
    uv_handle_set_data((uv_handle_t *)&slot->server, slot);
    if (uv_accept(server, (uv_stream_t *)&slot->server) != 0) {
        fail_tcp_pair(slot);
        return;
    }
    start_server_read(slot);
}

static void on_client_write(uv_write_t *req, int status) {
    TcpSlot *slot = (TcpSlot *)req->data;
    if (slot->finishing) return;
    if (status < 0) {
        fail_tcp_pair(slot);
        return;
    }
    slot->state->result->outcome.bytes += slot->state->payload_len;
    start_client_read(slot);
}

static void on_server_write(uv_write_t *req, int status) {
    TcpSlot *slot = (TcpSlot *)req->data;
    if (slot->finishing) return;
    if (status < 0) {
        fail_tcp_pair(slot);
        return;
    }
    start_server_read(slot);
}

static void on_tcp_read(uv_stream_t *stream, ssize_t nread, const uv_buf_t *buf) {
    (void)buf;
    TcpSlot *slot = (TcpSlot *)uv_handle_get_data((uv_handle_t *)stream);
    if (slot->finishing) return;
    if (nread < 0) {
        fail_tcp_pair(slot);
        return;
    }
    if (nread == 0) return;
    TcpEchoState *state = slot->state;
    if ((uv_stream_t *)&slot->client == stream) {
        size_t remaining = state->payload_len - slot->client_read_len;
        if ((size_t)nread > remaining) {
            fail_tcp_pair(slot);
            return;
        }
        slot->client_read_len += (size_t)nread;
        state->result->outcome.bytes += (uint64_t)nread;
        if (slot->client_read_len < state->payload_len) return;
        uv_read_stop(stream);
        if (memcmp(slot->client_buf, state->payload, state->payload_len) != 0) {
            state->result->outcome.failures++;
        }
        uint64_t now = now_ns();
        record_sample(state->result->samples, state->result->sample_count,
                      elapsed_ns(slot->round_started_ns, now));
        state->result->outcome.completed++;
        slot->rounds++;
        if (slot->rounds >= slot->quota) {
            finish_tcp_pair(slot);
            return;
        }
        start_client_round(slot);
        return;
    }
    size_t remaining = state->payload_len - slot->server_read_len;
    if ((size_t)nread > remaining) {
        fail_tcp_pair(slot);
        return;
    }
    slot->server_read_len += (size_t)nread;
    if (slot->server_read_len < state->payload_len) return;
    uv_read_stop(stream);
    start_server_write(slot);
}

static void cleanup_tcp_slots(TcpEchoState *state, uint32_t count) {
    for (uint32_t i = 0; i < count; ++i) {
        TcpSlot *slot = &state->slots[i];
        if (slot->listener_ready) uv_close((uv_handle_t *)&slot->listener, on_tcp_close);
        if (slot->client_ready) uv_close((uv_handle_t *)&slot->client, on_tcp_close);
        if (slot->server_ready) uv_close((uv_handle_t *)&slot->server, on_tcp_close);
        slot->finishing = true;
    }
    (void)run_loop_bounded(&state->loop);
}

int run_tcp_echo(const Spec *spec, Result *result) {
    uint32_t active = active_count(spec->handles, spec->iterations, COMMON_MAX_PAIRS);
    if (active == 0) return 0;
    TcpEchoState state;
    memset(&state, 0, sizeof(state));
    state.active = active;
    state.payload_len = spec->payload_len;
    state.result = result;
    fill_payload(state.payload, state.payload_len, spec->seed);
    if (uv_loop_init(&state.loop) != 0) return 1;
    TcpSlot *slots = (TcpSlot *)calloc(active, sizeof(TcpSlot));
    if (slots == NULL) {
        uv_loop_close(&state.loop);
        return 1;
    }
    state.slots = slots;
    for (uint32_t i = 0; i < active; ++i) {
        TcpSlot *slot = &slots[i];
        slot->state = &state;
        slot->index = i;
        slot->quota = quota_for(i, active, spec->iterations);
        if (uv_tcp_init(&state.loop, &slot->listener) != 0) {
            cleanup_tcp_slots(&state, i);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        slot->listener_ready = true;
        uv_handle_set_data((uv_handle_t *)&slot->listener, slot);
        struct sockaddr_in addr;
        if (uv_ip4_addr("127.0.0.1", 0, &addr) != 0 ||
            uv_tcp_bind(&slot->listener, (const struct sockaddr *)&addr, 0) != 0) {
            cleanup_tcp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        if (uv_listen((uv_stream_t *)&slot->listener, 8, on_connection) != 0) {
            cleanup_tcp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        struct sockaddr_in bound;
        int bound_len = (int)sizeof(bound);
        if (uv_tcp_getsockname(&slot->listener, (struct sockaddr *)&bound, &bound_len) != 0) {
            cleanup_tcp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        if (uv_tcp_init(&state.loop, &slot->client) != 0) {
            cleanup_tcp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        slot->client_ready = true;
        uv_handle_set_data((uv_handle_t *)&slot->client, slot);
        slot->connect_req.data = slot;
        if (uv_tcp_connect(&slot->connect_req, &slot->client,
                           (const struct sockaddr *)&bound, on_connect) != 0) {
            cleanup_tcp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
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
