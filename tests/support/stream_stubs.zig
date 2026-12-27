const tempus = @import("tempus");

const contract = tempus.platform.contract;

// Test stub parameter types shared by fixtures and tests because the platform
// contract does not re-export driver slot and request storage types.
pub const Socket = tempus.TcpSocket;

// Derive platform state types from public driver slot and request storage
// because the platform contract does not re-export them.
const Slot = @typeInfo(@FieldType(tempus.loop.stream_driver.Driver(struct {}), "slots")).pointer.child;
pub const AcceptState = @FieldType(Slot, "accept_state");
pub const SendState = @FieldType(tempus.UdpSendRequest, "datagram");
pub const RecvState = @FieldType(tempus.UdpReceiveRequest, "datagram");

/// Builds unsupported stream and op hooks for a test backend that declares
/// `Fd` and `Interest` companion types.
pub fn UnsupportedBackend(comptime Backend: type) type {
    comptime {
        if (!@hasDecl(Backend, "Fd")) @compileError("UnsupportedBackend requires Backend.Fd");
        if (!@hasDecl(Backend, "Interest")) {
            @compileError("UnsupportedBackend requires Backend.Interest");
        }
    }
    return struct {
        pub fn watch_fd(
            _: *Backend,
            _: Backend.Fd,
            _: Backend.Interest,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn submit_read(
            _: *Backend,
            _: Backend.Fd,
            _: []u8,
            _: u64,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn noop_token(_: *Backend, _: u64) tempus.Error!void {}

        pub fn stream_submit_accept(
            _: *Backend,
            _: *Socket,
            _: *AcceptState,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn stream_submit_connect(
            _: *Backend,
            _: *Socket,
            _: *const anyopaque,
            _: u32,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn stream_submit_recv(
            _: *Backend,
            _: *Socket,
            _: []u8,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn stream_submit_sendmsg(
            _: *Backend,
            _: *Socket,
            _: *SendState,
            _: []const u8,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn stream_submit_recvmsg(
            _: *Backend,
            _: *Socket,
            _: *RecvState,
            _: []const u8,
            _: u64,
        ) tempus.Error!contract.DatagramSubmitOutcome {
            return error.NotSupported;
        }

        pub fn stream_watch(
            _: *Backend,
            _: *Socket,
            _: contract.Interest,
            _: u64,
        ) tempus.Error!void {
            return error.NotSupported;
        }

        pub fn stream_rearm(
            _: *Backend,
            _: u64,
            _: contract.Interest,
        ) tempus.Error!void {
            return error.NotSupported;
        }
    };
}
