//! SSH 层的自检：私钥格式、加密私钥、证书、签名与 ProxyJump 解析。
//!
//! 这些测试自己构造密钥和证书，不依赖外部 sshd，也不读用户的 ~/.ssh。

const std = @import("std");
const crypto = std.crypto;
const Ed25519 = crypto.sign.Ed25519;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const client = @import("client.zig");

fn ed25519PublicBlob(alloc: std.mem.Allocator, pk: Ed25519.PublicKey) ![]u8 {
    var w = wire.Writer.init(alloc);
    errdefer w.deinit();
    try w.string("ssh-ed25519");
    const pk_bytes = pk.toBytes();
    try w.string(&pk_bytes);
    return w.list.toOwnedSlice(alloc);
}

fn ed25519PrivateSection(alloc: std.mem.Allocator, kp: Ed25519.KeyPair, comment: []const u8) ![]u8 {
    var w = wire.Writer.init(alloc);
    errdefer w.deinit();
    try w.u32be(0x12345678);
    try w.u32be(0x12345678);
    try w.string("ssh-ed25519");
    const pk_bytes = kp.public_key.toBytes();
    try w.string(&pk_bytes);
    var sk: [64]u8 = undefined;
    const seed = kp.secret_key.seed();
    @memcpy(sk[0..32], &seed);
    @memcpy(sk[32..], &pk_bytes);
    try w.string(&sk);
    try w.string(comment);
    return w.list.toOwnedSlice(alloc);
}

fn wrapKeyFile(
    alloc: std.mem.Allocator,
    pub_blob: []const u8,
    cipher: []const u8,
    kdf: []const u8,
    kdfopts: []const u8,
    section: []const u8,
) ![]u8 {
    var w = wire.Writer.init(alloc);
    errdefer w.deinit();
    try w.raw("openssh-key-v1\x00");
    try w.string(cipher);
    try w.string(kdf);
    try w.string(kdfopts);
    try w.u32be(1);
    try w.string(pub_blob);
    try w.string(section);
    return w.list.toOwnedSlice(alloc);
}

test "openssh ed25519 private key parses and signs" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(7));
    const pub_blob = try ed25519PublicBlob(alloc, kp.public_key);
    defer alloc.free(pub_blob);
    const section = try ed25519PrivateSection(alloc, kp, "test@host");
    defer alloc.free(section);
    const file = try wrapKeyFile(alloc, pub_blob, "none", "none", "", section);
    defer alloc.free(file);

    const key = try keys.parsePrivate(alloc, file, null);
    var owned = key;
    defer owned.deinit(alloc);
    try std.testing.expectEqual(keys.Kind.ed25519, key.kind);
    try std.testing.expectEqualStrings("test@host", key.comment);

    const sig = try keys.signBlob(alloc, key, "ssh-ed25519", "hello", std.testing.io);
    defer alloc.free(sig);
    try keys.verifySignature(alloc, pub_blob, sig, "hello");
    try std.testing.expectError(error.SignatureVerificationFailed, keys.verifySignature(alloc, pub_blob, sig, "hello!"));
}

test "encrypted openssh private key round trips with bcrypt" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(9));
    const pub_blob = try ed25519PublicBlob(alloc, kp.public_key);
    defer alloc.free(pub_blob);
    const section = try ed25519PrivateSection(alloc, kp, "enc@host");
    defer alloc.free(section);

    const passphrase = "correct horse battery staple";
    const salt: [16]u8 = @splat(3);
    const rounds: u32 = 4;

    var keyiv: [64]u8 = undefined;
    try crypto.pwhash.bcrypt.opensshKdf(passphrase, &salt, &keyiv, rounds);

    var encrypted: std.ArrayList(u8) = .empty;
    defer encrypted.deinit(alloc);
    try wire.Chacha.sealRaw(keyiv, section, &encrypted, alloc);

    var opts = wire.Writer.init(alloc);
    defer opts.deinit();
    try opts.string(&salt);
    try opts.u32be(rounds);

    const file = try wrapKeyFile(
        alloc,
        pub_blob,
        "chacha20-poly1305@openssh.com",
        "bcrypt",
        opts.items(),
        encrypted.items,
    );
    defer alloc.free(file);

    const key = try keys.parsePrivate(alloc, file, passphrase);
    var owned = key;
    defer owned.deinit(alloc);
    try std.testing.expectEqual(keys.Kind.ed25519, key.kind);

    try std.testing.expectError(
        error.EncryptedPrivateKey,
        keys.parsePrivate(alloc, file, null),
    );
    try std.testing.expectError(
        error.BadPassphrase,
        keys.parsePrivate(alloc, file, "wrong passphrase"),
    );
}

test "host certificate parses and verifies" {
    const alloc = std.testing.allocator;
    const ca = try Ed25519.KeyPair.generateDeterministic(@splat(11));
    const host = try Ed25519.KeyPair.generateDeterministic(@splat(13));
    const ca_blob = try ed25519PublicBlob(alloc, ca.public_key);
    defer alloc.free(ca_blob);

    var w = wire.Writer.init(alloc);
    defer w.deinit();
    try w.string("ssh-ed25519-cert-v01@openssh.com");
    try w.string("nonce-12345678901234567890123456789012");
    const host_pk = host.public_key.toBytes();
    try w.string(&host_pk);
    try w.u64be(42);
    try w.u32be(2); // host certificate
    try w.string("host-cert");
    try w.string("host.example,10.0.0.1");
    try w.u64be(0);
    try w.u64be(0xffffffffffffffff);
    try w.string(""); // critical options
    try w.string(""); // extensions
    try w.string(""); // reserved
    try w.string(ca_blob);
    const signable = try alloc.dupe(u8, w.items());
    defer alloc.free(signable);
    const ca_signed = try keys.signBlob(alloc, .{
        .kind = .ed25519,
        .blob = ca_blob,
        .ed = ca,
    }, "ssh-ed25519", signable, std.testing.io);
    defer alloc.free(ca_signed);
    try w.string(ca_signed);

    const cert_blob = try alloc.dupe(u8, w.items());
    defer alloc.free(cert_blob);

    const cert = try keys.parseCert(alloc, cert_blob);
    var owned = cert;
    defer owned.deinit();
    try std.testing.expect(cert.is_host);
    try std.testing.expectEqualStrings("ssh-ed25519", cert.base_type);
    try keys.verifyCert(alloc, cert, 10, "host.example", true);
    try std.testing.expectError(
        error.CertificatePrincipalMismatch,
        keys.verifyCert(alloc, cert, 10, "other.example", true),
    );
    try std.testing.expectError(
        error.CertificateTypeMismatch,
        keys.verifyCert(alloc, cert, 10, "host.example", false),
    );

    // 证书里内嵌的公钥必须与主机私钥的公钥一致。
    const embedded = try keys.certKeyBlob(alloc, cert_blob);
    defer alloc.free(embedded);
    const host_blob = try ed25519PublicBlob(alloc, host.public_key);
    defer alloc.free(host_blob);
    try std.testing.expectEqualSlices(u8, host_blob, embedded);
}

test "proxy jump target parsing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const one = try client.parseJump(a, "deploy@jump.example:2222");
    try std.testing.expectEqualStrings("jump.example", one.alias);
    try std.testing.expectEqual(@as(?u16, 2222), one.port);

    const two = try client.parseJump(a, "jump1,jump2");
    try std.testing.expectEqualStrings("jump1", two.alias);
    try std.testing.expectEqual(@as(?u16, null), two.port);

    const ipv6 = try client.parseJump(a, "deploy@[2001:db8::1]:2200");
    try std.testing.expectEqualStrings("2001:db8::1", ipv6.alias);
    try std.testing.expectEqual(@as(?u16, 2200), ipv6.port);
    try std.testing.expectEqualStrings("deploy", ipv6.user.?);

    const bare_v6 = try client.parseJump(a, "[2001:db8::1]");
    try std.testing.expectEqualStrings("2001:db8::1", bare_v6.alias);
    try std.testing.expectEqual(@as(?u16, null), bare_v6.port);
}

test "openssh private key pem envelope parses" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(21));
    const pub_blob = try ed25519PublicBlob(alloc, kp.public_key);
    defer alloc.free(pub_blob);
    const section = try ed25519PrivateSection(alloc, kp, "pem@host");
    defer alloc.free(section);
    const raw = try wrapKeyFile(alloc, pub_blob, "none", "none", "", section);
    defer alloc.free(raw);

    const enc = std.base64.standard.Encoder;
    const encoded = try alloc.alloc(u8, enc.calcSize(raw.len));
    defer alloc.free(encoded);
    _ = enc.encode(encoded, raw);

    var pem: std.ArrayList(u8) = .empty;
    defer pem.deinit(alloc);
    try pem.appendSlice(alloc, "-----BEGIN OPENSSH PRIVATE KEY-----\n");
    var off: usize = 0;
    while (off < encoded.len) : (off += 70) {
        const n = @min(@as(usize, 70), encoded.len - off);
        try pem.appendSlice(alloc, encoded[off..][0..n]);
        try pem.append(alloc, '\n');
    }
    try pem.appendSlice(alloc, "-----END OPENSSH PRIVATE KEY-----\n");

    const key = try keys.parsePrivate(alloc, pem.items, null);
    var owned = key;
    defer owned.deinit(alloc);
    try std.testing.expectEqual(keys.Kind.ed25519, key.kind);
    try std.testing.expectEqualStrings("pem@host", key.comment);
}

test "public key file line decodes to the wire blob" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(23));
    const blob = try ed25519PublicBlob(alloc, kp.public_key);
    defer alloc.free(blob);

    const enc = std.base64.standard.Encoder;
    const encoded = try alloc.alloc(u8, enc.calcSize(blob.len));
    defer alloc.free(encoded);
    _ = enc.encode(encoded, blob);

    const line = try std.fmt.allocPrint(alloc, "ssh-ed25519 {s} user@host\n", .{encoded});
    defer alloc.free(line);
    const decoded = try keys.fileKeyBlob(alloc, line);
    defer alloc.free(decoded);
    try std.testing.expectEqualSlices(u8, blob, decoded);

    const raw_copy = try keys.fileKeyBlob(alloc, blob);
    defer alloc.free(raw_copy);
    try std.testing.expectEqualSlices(u8, blob, raw_copy);
}
