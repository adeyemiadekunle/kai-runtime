const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

/// The certificate authorities fx trusts for HTTPS: the system store (std's
/// `Bundle.rescan`), plus `SSL_CERT_FILE` and each directory in
/// `SSL_CERT_DIR` when set to absolute paths, as OpenSSL-based tools read
/// them. std reads only fixed system paths, so without this fx rejected a
/// sandbox proxy that terminates TLS with a CA it names in `SSL_CERT_FILE`
/// (OpenShell does, to put a provider's key on requests), and a corporate
/// TLS-inspecting proxy whose CA was not in the system store.
///
/// The variables add authorities; they never remove the system ones. One
/// that names a file or directory that can't be read adds nothing and is
/// traced, leaving the system store, so a stale variable can't turn every
/// request into a certificate failure.
pub fn load(bundle: *std.crypto.Certificate.Bundle, gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp) !void {
    try loadFrom(bundle, gpa, io, now, io_mod.getenv("SSL_CERT_FILE"), io_mod.getenv("SSL_CERT_DIR"));
}

pub fn loadFrom(
    bundle: *std.crypto.Certificate.Bundle,
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    cert_file: ?[]const u8,
    cert_dirs: ?[]const u8,
) !void {
    try bundle.rescan(gpa, io, now);
    if (io_mod.absolutePath(nonEmpty(cert_file))) |path| {
        bundle.addCertsFromFilePathAbsolute(gpa, io, now, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => debug_trace.logf("tls", "trust_roots SSL_CERT_FILE skipped err={s}", .{@errorName(err)}),
        };
    }
    var dirs = std.mem.tokenizeScalar(u8, cert_dirs orelse "", ':');
    while (dirs.next()) |dir| {
        const path = io_mod.absolutePath(dir) orelse continue;
        bundle.addCertsFromDirPathAbsolute(gpa, io, now, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => debug_trace.logf("tls", "trust_roots SSL_CERT_DIR entry skipped err={s}", .{@errorName(err)}),
        };
    }
}

/// Loads `client`'s authorities before its first HTTPS request, which std's
/// request preamble would otherwise fill from the system store alone. Call
/// once, right after creating the client and before sharing it. On a failure
/// the client is left unloaded and std loads the system store as before.
pub fn prime(client: *std.http.Client) void {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(client.io);
    load(&bundle, client.allocator, client.io, now) catch |err| {
        debug_trace.logf("tls", "trust_roots prime failed err={s}", .{@errorName(err)});
        return;
    };
    client.ca_bundle_lock.lockUncancelable(client.io);
    defer client.ca_bundle_lock.unlock(client.io);
    if (client.now != null) return;
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

const test_ca_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBjjCCATOgAwIBAgIUWUtEg9F6bkObbw0Vjrdi5oMKkLQwCgYIKoZIzj0EAwIw
    \\GzEZMBcGA1UEAwwQa2FpIHRlc3Qgcm9vdCBDQTAgFw0yNjExMjkyMzI2NTZaGA8y
    \\MTI2MTEwNTIzMjY1NlowGzEZMBcGA1UEAwwQa2FpIHRlc3Qgcm9vdCBDQTBZMBMG
    \\ByqGSM49AgEGCCqGSM49AwEHA0IABHDNc2MNa4ZBJ/P+gwn4XTa7GjMJqRaq+9rS
    \\wDSNylhDaAQIqGBbOBy6eoxOQjaRUMeuzCckm4pEIwX4ine5pG6jUzBRMB0GA1Ud
    \\DgQWBBSUonZpIg3ZeBeNTf1ELjRMZglKNTAfBgNVHSMEGDAWgBSUonZpIg3ZeBeN
    \\Tf1ELjRMZglKNTAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0kAMEYCIQD9
    \\5Te2MLrXI+sIlrX+/Wx6M7DwTSRNO4CoPEuwvdWZdwIhAIqk1W9ZMaL9X1WCUZ1E
    \\wbBHjqy+J+yeNXErmhYe2VUm
    \\-----END CERTIFICATE-----
    \\
;

fn testBundle(cert_file: ?[]const u8, cert_dirs: ?[]const u8) !std.crypto.Certificate.Bundle {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    errdefer bundle.deinit(std.testing.allocator);
    try loadFrom(&bundle, std.testing.allocator, std.testing.io, std.Io.Clock.real.now(std.testing.io), cert_file, cert_dirs);
    return bundle;
}

fn absolute(tmp: *std.testing.TmpDir, buffer: []u8, name: []const u8) ![]const u8 {
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &dir_buffer);
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ dir_buffer[0..len], name });
}

test "SSL_CERT_FILE adds its authority to the system store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sandbox-ca.pem", .data = test_ca_pem });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try absolute(&tmp, &path_buffer, "sandbox-ca.pem");

    var system = try testBundle(null, null);
    defer system.deinit(std.testing.allocator);

    var with_file = try testBundle(path, null);
    defer with_file.deinit(std.testing.allocator);
    try std.testing.expect(with_file.map.count() == system.map.count() + 1);
}

test "SSL_CERT_DIR adds each listed directory's authorities" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "certs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "certs/sandbox-ca.pem", .data = test_ca_pem });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try absolute(&tmp, &path_buffer, "certs");
    var list_buffer: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const list = try std.fmt.bufPrint(&list_buffer, "relative/ignored:{s}:/no/such/dir", .{dir});

    var system = try testBundle(null, null);
    defer system.deinit(std.testing.allocator);
    var with_dir = try testBundle(null, list);
    defer with_dir.deinit(std.testing.allocator);
    try std.testing.expect(with_dir.map.count() == system.map.count() + 1);
}

test "a missing, relative or empty SSL_CERT_FILE keeps the system store" {
    var system = try testBundle(null, null);
    defer system.deinit(std.testing.allocator);
    for ([_][]const u8{ "/no/such/ca.pem", "relative/ca.pem", "" }) |value| {
        var bundle = try testBundle(value, "");
        defer bundle.deinit(std.testing.allocator);
        try std.testing.expectEqual(system.map.count(), bundle.map.count());
    }
}
