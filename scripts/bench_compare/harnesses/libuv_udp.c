#include "libuv_common.h"

#include <netinet/in.h>

typedef struct UdpExchangeState UdpExchangeState;

typedef struct {
    UdpExchangeState *state;
    uint32_t index;
    uint32_t quota;
    uint32_t rounds;
    uv_udp_t server;
    uv_udp_t client;
    uv_udp_send_t server_send_req;
    uv_udp_send_t client_send_req;
    struct sockaddr_in server_addr;
    struct sockaddr_in client_addr;
    bool server_ready;
    bool client_ready;
    bool finishing;
    bool server_recv_pending;
    bool server_send_pending;
    bool client_recv_pending;
    bool client_send_pending;
    bool send_needed;
    uint64_t round_started_ns;
    uint8_t server_buf[COMMON_MAX_PAYLOAD];
    uint8_t client_buf[COMMON_MAX_PAYLOAD];
} UdpSlot;

struct UdpExchangeState {
    uv_loop_t loop;
    UdpSlot *slots;
    uint32_t active;
    size_t payload_len;
    uint8_t payload[COMMON_MAX_PAYLOAD];
    Result *result;
};

static void on_udp_close(uv_handle_t *handle) {
    (void)handle;
}

static void on_server_recv(uv_udp_t *handle, ssize_t nread, const uv_buf_t *buf,
                           const struct sockaddr *addr, unsigned flags);
static void on_server_send(uv_udp_send_t *req, int status);
static void on_client_recv(uv_udp_t *handle, ssize_t nread, const uv_buf_t *buf,
                           const struct sockaddr *addr, unsigned flags);
static void on_client_send(uv_udp_send_t *req, int status);

static void finish_udp_pair(UdpSlot *slot) {
    if (slot->finishing) return;
    slot->finishing = true;
    if (slot->server_ready) uv_close((uv_handle_t *)&slot->server, on_udp_close);
    if (slot->client_ready) uv_close((uv_handle_t *)&slot->client, on_udp_close);
}

static void fail_udp_pair(UdpSlot *slot) {
    if (slot->finishing) return;
    slot->state->result->outcome.failures++;
    finish_udp_pair(slot);
}

static void on_udp_alloc(uv_handle_t *handle, size_t suggested_size, uv_buf_t *buf) {
    (void)suggested_size;
    UdpSlot *slot = (UdpSlot *)uv_handle_get_data(handle);
    UdpExchangeState *state = slot->state;
    if (slot->finishing) {
        buf->base = NULL;
        buf->len = 0;
        return;
    }
    if (handle == (uv_handle_t *)&slot->server) {
        buf->base = (char *)slot->server_buf;
        buf->len = state->payload_len;
        return;
    }
    buf->base = (char *)slot->client_buf;
    buf->len = state->payload_len;
}

static void start_server(UdpSlot *slot) {
    if (slot->finishing) return;
    if (slot->server_recv_pending || slot->server_send_pending) return;
    if (uv_udp_recv_start(&slot->server, on_udp_alloc, on_server_recv) != 0) {
        fail_udp_pair(slot);
        return;
    }
    slot->server_recv_pending = true;
}

static void pump_client(UdpSlot *slot) {
    if (slot->finishing) return;
    UdpExchangeState *state = slot->state;
    if (!slot->client_recv_pending) {
        if (uv_udp_recv_start(&slot->client, on_udp_alloc, on_client_recv) != 0) {
            fail_udp_pair(slot);
            return;
        }
        slot->client_recv_pending = true;
    }
    if (!slot->send_needed || slot->client_send_pending) return;
    slot->send_needed = false;
    slot->client_send_pending = true;
    uv_buf_t buf = uv_buf_init((char *)state->payload, (unsigned int)state->payload_len);
    slot->client_send_req.data = slot;
    if (uv_udp_send(&slot->client_send_req, &slot->client, &buf, 1,
                    (const struct sockaddr *)&slot->server_addr, on_client_send) != 0) {
        slot->client_send_pending = false;
        fail_udp_pair(slot);
    }
}

static void start_client_round(UdpSlot *slot) {
    if (slot->finishing) return;
    slot->send_needed = true;
    slot->round_started_ns = now_ns();
    pump_client(slot);
}

static void on_server_recv(uv_udp_t *handle, ssize_t nread, const uv_buf_t *buf,
                           const struct sockaddr *addr, unsigned flags) {
    (void)buf;
    UdpSlot *slot = (UdpSlot *)uv_handle_get_data((uv_handle_t *)handle);
    if (nread == 0 && addr == NULL) return;
    UdpExchangeState *state = slot->state;
    slot->server_recv_pending = false;
    if (slot->finishing) return;
    if (nread < 0) {
        fail_udp_pair(slot);
        return;
    }
    if ((flags & UV_UDP_PARTIAL) != 0 || (size_t)nread != state->payload_len) {
        fail_udp_pair(slot);
        return;
    }
    state->result->outcome.bytes += (uint64_t)nread;
    uv_udp_recv_stop(handle);
    slot->server_send_pending = true;
    uv_buf_t sbuf = uv_buf_init((char *)slot->server_buf, (unsigned int)state->payload_len);
    slot->server_send_req.data = slot;
    if (uv_udp_send(&slot->server_send_req, &slot->server, &sbuf, 1,
                    (const struct sockaddr *)&slot->client_addr, on_server_send) != 0) {
        slot->server_send_pending = false;
        fail_udp_pair(slot);
    }
}

static void on_server_send(uv_udp_send_t *req, int status) {
    UdpSlot *slot = (UdpSlot *)req->data;
    slot->server_send_pending = false;
    if (slot->finishing) return;
    if (status < 0) {
        fail_udp_pair(slot);
        return;
    }
    start_server(slot);
}

static void on_client_send(uv_udp_send_t *req, int status) {
    UdpSlot *slot = (UdpSlot *)req->data;
    slot->client_send_pending = false;
    if (slot->finishing) return;
    if (status < 0) {
        fail_udp_pair(slot);
        return;
    }
    pump_client(slot);
}

static void on_client_recv(uv_udp_t *handle, ssize_t nread, const uv_buf_t *buf,
                           const struct sockaddr *addr, unsigned flags) {
    (void)buf;
    UdpSlot *slot = (UdpSlot *)uv_handle_get_data((uv_handle_t *)handle);
    if (nread == 0 && addr == NULL) return;
    UdpExchangeState *state = slot->state;
    slot->client_recv_pending = false;
    if (slot->finishing) return;
    if (nread < 0) {
        fail_udp_pair(slot);
        return;
    }
    if ((flags & UV_UDP_PARTIAL) != 0 || (size_t)nread != state->payload_len) {
        fail_udp_pair(slot);
        return;
    }
    if (memcmp(slot->client_buf, state->payload, state->payload_len) != 0) {
        state->result->outcome.failures++;
    }
    state->result->outcome.bytes += (uint64_t)nread;
    uv_udp_recv_stop(handle);
    state->result->outcome.completed++;
    slot->rounds++;
    uint64_t now = now_ns();
    record_sample(state->result->samples, state->result->sample_count,
                  elapsed_ns(slot->round_started_ns, now));
    if (slot->rounds >= slot->quota) {
        finish_udp_pair(slot);
        return;
    }
    start_client_round(slot);
}

static void cleanup_udp_slots(UdpExchangeState *state, uint32_t count) {
    for (uint32_t i = 0; i < count; ++i) {
        UdpSlot *slot = &state->slots[i];
        if (slot->server_ready) uv_close((uv_handle_t *)&slot->server, on_udp_close);
        if (slot->client_ready) uv_close((uv_handle_t *)&slot->client, on_udp_close);
        slot->finishing = true;
    }
    (void)run_loop_bounded(&state->loop);
}

static int setup_udp_socket(uv_loop_t *loop, uv_udp_t *handle, UdpSlot *slot,
                            struct sockaddr_in *addr_out) {
    if (uv_udp_init(loop, handle) != 0) return -1;
    uv_handle_set_data((uv_handle_t *)handle, slot);
    struct sockaddr_in bind_addr;
    if (uv_ip4_addr("127.0.0.1", 0, &bind_addr) != 0) return -1;
    if (uv_udp_bind(handle, (const struct sockaddr *)&bind_addr, 0) != 0) return -1;
    int addr_len = (int)sizeof(*addr_out);
    return uv_udp_getsockname(handle, (struct sockaddr *)addr_out, &addr_len);
}

int run_udp_exchange(const Spec *spec, Result *result) {
    uint32_t active = active_count(spec->handles, spec->iterations, COMMON_MAX_PAIRS);
    if (active == 0) return 0;
    UdpExchangeState state;
    memset(&state, 0, sizeof(state));
    state.active = active;
    state.payload_len = spec->payload_len;
    state.result = result;
    fill_payload(state.payload, state.payload_len, spec->seed);
    if (uv_loop_init(&state.loop) != 0) return 1;
    UdpSlot *slots = (UdpSlot *)calloc(active, sizeof(UdpSlot));
    if (slots == NULL) {
        uv_loop_close(&state.loop);
        return 1;
    }
    state.slots = slots;
    for (uint32_t i = 0; i < active; ++i) {
        UdpSlot *slot = &slots[i];
        slot->state = &state;
        slot->index = i;
        slot->quota = quota_for(i, active, spec->iterations);
        slot->server_ready = true;
        if (setup_udp_socket(&state.loop, &slot->server, slot, &slot->server_addr) != 0) {
            cleanup_udp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        slot->client_ready = true;
        if (setup_udp_socket(&state.loop, &slot->client, slot, &slot->client_addr) != 0) {
            cleanup_udp_slots(&state, i + 1);
            uv_loop_close(&state.loop);
            free(slots);
            return 1;
        }
        start_server(slot);
        start_client_round(slot);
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
