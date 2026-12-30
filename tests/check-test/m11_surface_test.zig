const std = @import("std");
const tempus = @import("tempus");

fn is_in_error_set(name: []const u8) bool {
    const names = @typeInfo(tempus.Error).error_set.error_names.?;
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

test "Root surface: re-exports M11 DNS and random modules and aliases" {
    try std.testing.expect(@hasDecl(tempus, "dns"));
    try std.testing.expect(@hasDecl(tempus, "random"));
    try std.testing.expect(@hasDecl(tempus, "DnsType"));
    try std.testing.expect(@hasDecl(tempus, "DnsTypeWith"));
    try std.testing.expect(@hasDecl(tempus, "DnsRequest"));
    try std.testing.expect(@hasDecl(tempus, "DnsCallback"));
    try std.testing.expect(@hasDecl(tempus, "DnsOp"));
    try std.testing.expect(@hasDecl(tempus, "DnsAddress"));
    try std.testing.expect(@hasDecl(tempus, "DnsFamily"));
    try std.testing.expect(@hasDecl(tempus, "DnsSocketType"));
    try std.testing.expect(@hasDecl(tempus, "DnsProtocol"));
    try std.testing.expect(@hasDecl(tempus, "DnsAddrinfoOptions"));
    try std.testing.expect(@hasDecl(tempus, "DnsNameinfoOptions"));
    try std.testing.expect(@hasDecl(tempus, "LinuxDns"));
    try std.testing.expect(@hasDecl(tempus, "KqueueDns"));
    try std.testing.expect(@hasDecl(tempus, "WindowsDns"));
    try std.testing.expect(@hasDecl(tempus, "RandomType"));
    try std.testing.expect(@hasDecl(tempus, "RandomTypeWith"));
    try std.testing.expect(@hasDecl(tempus, "RandomRequest"));
    try std.testing.expect(@hasDecl(tempus, "RandomCallback"));
    try std.testing.expect(@hasDecl(tempus, "RandomOp"));
    try std.testing.expect(@hasDecl(tempus, "LinuxRandom"));
    try std.testing.expect(@hasDecl(tempus, "KqueueRandom"));
    try std.testing.expect(@hasDecl(tempus, "WindowsRandom"));
    try std.testing.expect(tempus.DnsType == tempus.dns.DnsType);
    try std.testing.expect(tempus.DnsTypeWith == tempus.dns.DnsTypeWith);
    try std.testing.expect(tempus.DnsRequest == tempus.dns.Request);
    try std.testing.expect(tempus.DnsCallback == tempus.dns.Callback);
    try std.testing.expect(tempus.DnsOp == tempus.dns.Op);
    try std.testing.expect(tempus.DnsAddress == tempus.dns.Address);
    try std.testing.expect(tempus.DnsFamily == tempus.dns.Family);
    try std.testing.expect(tempus.DnsSocketType == tempus.dns.SocketType);
    try std.testing.expect(tempus.DnsProtocol == tempus.dns.Protocol);
    try std.testing.expect(tempus.DnsAddrinfoOptions == tempus.dns.AddrinfoOptions);
    try std.testing.expect(tempus.DnsNameinfoOptions == tempus.dns.NameinfoOptions);
    try std.testing.expect(tempus.RandomType == tempus.random.RandomType);
    try std.testing.expect(tempus.RandomTypeWith == tempus.random.RandomTypeWith);
    try std.testing.expect(tempus.RandomRequest == tempus.random.Request);
    try std.testing.expect(tempus.RandomCallback == tempus.random.Callback);
    try std.testing.expect(tempus.RandomOp == tempus.random.Op);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.DnsRequest, "work"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.RandomRequest, "work"));
    try std.testing.expect(@hasDecl(tempus.platform, "dns"));
    try std.testing.expect(@hasDecl(tempus.platform, "random"));
    try std.testing.expect(@hasDecl(tempus.platform.dns, "Address"));
    try std.testing.expect(@hasDecl(tempus.platform.random, "fill"));
    try std.testing.expect(is_in_error_set("EntropyUnavailable"));
}
