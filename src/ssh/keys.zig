//! SSH 密钥：公钥 blob 解析、签名校验、OpenSSH 私钥读取与签名。

const std = @import("std");
const crypto = std.crypto;
const Ed25519 = crypto.sign.Ed25519;
const Ecdsa = crypto.sign.ecdsa.EcdsaP256Sha256;
const rsa = crypto.Certificate.rsa;
const Sha256 = crypto.hash.sha2.Sha256;
const Sha512 = crypto.hash.sha2.Sha512;
const wire = @import("wire.zig");
const glob = @import("glob.zig");

pub const Kind = enum { ed25519, rsa, ecdsa_p256 };

pub const PublicKey = struct {
    blob: []u8,
    kind: Kind,
    /// 签名算法名（证书密钥会带 -cert-v01 后缀）。
    algo: []const u8,
    ed: ?[32]u8 = null,
    rsa_e: []const u8 = &.{},
    rsa_n: []const u8 = &.{},
    ecdsa_q: ?[65]u8 = null,

    pub fn deinit(self: *PublicKey, alloc: std.mem.Allocator) void {
        alloc.free(self.blob);
    }
};

fn kindOf(algo: []const u8) ?Kind {
    if (std.mem.eql(u8, algo, "ssh-ed25519") or std.mem.eql(u8, algo, "ssh-ed25519-cert-v01@openssh.com"))
        return .ed25519;
    if (std.mem.eql(u8, algo, "ssh-rsa") or std.mem.eql(u8, algo, "rsa-sha2-256") or
        std.mem.eql(u8, algo, "rsa-sha2-512") or std.mem.eql(u8, algo, "ssh-rsa-cert-v01@openssh.com") or
        std.mem.eql(u8, algo, "rsa-sha2-256-cert-v01@openssh.com") or
        std.mem.eql(u8, algo, "rsa-sha2-512-cert-v01@openssh.com"))
        return .rsa;
    if (std.mem.eql(u8, algo, "ecdsa-sha2-nistp256") or
        std.mem.eql(u8, algo, "ecdsa-sha2-nistp256-cert-v01@openssh.com"))
        return .ecdsa_p256;
    return null;
}

/// 解析 SSH 公钥 blob（string algo + 算法字段）。
pub fn parsePublic(alloc: std.mem.Allocator, blob: []const u8) !PublicKey {
    var key = PublicKey{
        .blob = try alloc.dupe(u8, blob),
        .kind = undefined,
        .algo = undefined,
    };
    errdefer alloc.free(key.blob);

    // 在拥有所有权的副本上解析：algo / RSA e,n 都是借用切片，必须指向
    // key.blob 而不是调用方传入的临时缓冲，否则调用方释放后会悬空。
    var c = wire.Cursor.init(key.blob);
    const algo = try c.string();
    const kind = kindOf(algo) orelse return error.UnsupportedKeyType;
    key.kind = kind;
    key.algo = algo;

    switch (kind) {
        .ed25519 => {
            const pub_bytes = try c.string();
            if (pub_bytes.len != 32) return error.InvalidKey;
            key.ed = pub_bytes[0..32].*;
        },
        .rsa => {
            key.rsa_e = try c.mpint();
            key.rsa_n = try c.mpint();
        },
        .ecdsa_p256 => {
            const curve = try c.string();
            if (!std.mem.eql(u8, curve, "nistp256")) return error.UnsupportedKeyType;
            const q = try c.string();
            if (q.len != 65 or q[0] != 4) return error.InvalidKey;
            key.ecdsa_q = q[0..65].*;
        },
    }
    return key;
}

fn trimZeros(bytes: []const u8) []const u8 {
    var i: usize = 0;
    while (i < bytes.len and bytes[i] == 0) i += 1;
    return bytes[i..];
}

/// 校验一个 SSH 签名 blob：string sig_algo + string sig_data。
pub fn verifySignature(alloc: std.mem.Allocator, pub_blob: []const u8, sig_blob: []const u8, msg: []const u8) !void {
    const key = try parsePublic(alloc, pub_blob);
    defer {
        var k = key;
        k.deinit(alloc);
    }
    var c = wire.Cursor.init(sig_blob);
    const sig_algo = try c.string();
    const sig_data = try c.string();

    switch (key.kind) {
        .ed25519 => {
            if (!std.mem.eql(u8, sig_algo, "ssh-ed25519")) return error.SignatureTypeMismatch;
            if (sig_data.len != Ed25519.Signature.encoded_length) return error.InvalidSignature;
            const sig = Ed25519.Signature.fromBytes(sig_data[0..Ed25519.Signature.encoded_length].*);
            try sig.verify(msg, Ed25519.PublicKey.fromBytes(key.ed.?) catch return error.InvalidKey);
        },
        .rsa => {
            const n = trimZeros(key.rsa_n);
            const e = trimZeros(key.rsa_e);
            const pk = rsa.PublicKey.fromBytes(e, n) catch return error.InvalidKey;
            if (sig_data.len != n.len) return error.InvalidSignature;
            if (std.mem.eql(u8, sig_algo, "rsa-sha2-256")) {
                try rsaVerify(n, sig_data, msg, pk, Sha256);
            } else if (std.mem.eql(u8, sig_algo, "rsa-sha2-512")) {
                try rsaVerify(n, sig_data, msg, pk, Sha512);
            } else return error.SignatureTypeMismatch;
        },
        .ecdsa_p256 => {
            if (!std.mem.eql(u8, sig_algo, "ecdsa-sha2-nistp256")) return error.SignatureTypeMismatch;
            var sc = wire.Cursor.init(sig_data);
            const r_raw = trimZeros(try sc.mpint());
            const s_raw = trimZeros(try sc.mpint());
            if (r_raw.len > 32 or s_raw.len > 32) return error.InvalidSignature;
            var r: [32]u8 = @splat(0);
            var s: [32]u8 = @splat(0);
            @memcpy(r[32 - r_raw.len ..], r_raw);
            @memcpy(s[32 - s_raw.len ..], s_raw);
            const sig = Ecdsa.Signature{ .r = r, .s = s };
            const pk = Ecdsa.PublicKey.fromSec1(&key.ecdsa_q.?) catch return error.InvalidKey;
            try sig.verify(msg, pk);
        },
    }
}

fn rsaVerify(n: []const u8, sig: []const u8, msg: []const u8, pk: rsa.PublicKey, comptime Hash: type) !void {
    switch (n.len) {
        256 => try rsa.PKCS1v1_5Signature.verify(256, sig[0..256], msg, pk, Hash),
        384 => try rsa.PKCS1v1_5Signature.verify(384, sig[0..384], msg, pk, Hash),
        512 => try rsa.PKCS1v1_5Signature.verify(512, sig[0..512], msg, pk, Hash),
        else => return error.UnsupportedKeySize,
    }
}

/// 公钥指纹：SHA256:base64(sha256(blob))，去掉 base64 填充。
pub fn fingerprint(alloc: std.mem.Allocator, blob: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(blob, &digest, .{});
    const enc = std.base64.standard_no_pad.Encoder;
    const size = enc.calcSize(digest.len);
    const out = try alloc.alloc(u8, "SHA256:".len + size);
    @memcpy(out[0.."SHA256:".len], "SHA256:");
    _ = enc.encode(out["SHA256:".len..], &digest);
    return out;
}

pub const RsaKey = struct {
    n: []u8,
    e: []u8,
    d: []u8,
};

pub const PrivateKey = struct {
    kind: Kind,
    /// 文件里的公钥 blob（认证时原样发送）。
    blob: []u8,
    ed: ?Ed25519.KeyPair = null,
    rsa: ?RsaKey = null,
    ecdsa: ?Ecdsa.KeyPair = null,
    comment: []u8 = &.{},

    pub fn deinit(self: *PrivateKey, alloc: std.mem.Allocator) void {
        alloc.free(self.blob);
        if (self.comment.len > 0) alloc.free(self.comment);
        if (self.ed) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        if (self.ecdsa) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        if (self.rsa) |k| {
            alloc.free(k.n);
            alloc.free(k.e);
            std.crypto.secureZero(u8, @constCast(k.d));
            alloc.free(k.d);
        }
    }
};

const openssh_magic = "openssh-key-v1\x00";
const pem_begin = "-----BEGIN OPENSSH PRIVATE KEY-----";
const pem_end = "-----END OPENSSH PRIVATE KEY-----";

test "malformed pem with END before newline is rejected" {
    const data = "-----BEGIN OPENSSH PRIVATE KEY----------END OPENSSH PRIVATE KEY-----\n";
    try std.testing.expectError(error.UnsupportedPrivateKey, parsePrivate(std.testing.allocator, data, null));
}

/// 解析 OpenSSH 私钥文件。加密私钥支持 bcrypt KDF + aes*-ctr / chacha20-poly1305。
pub fn parsePrivate(alloc: std.mem.Allocator, data: []const u8, passphrase: ?[]const u8) !PrivateKey {
    var owned: ?[]u8 = null;
    defer if (owned) |o| {
        std.crypto.secureZero(u8, o);
        alloc.free(o);
    };
    var raw = data;
    if (std.mem.startsWith(u8, data, pem_begin)) {
        const body_start = std.mem.indexOfScalar(u8, data, '\n') orelse return error.UnsupportedPrivateKey;
        // END 必须在 BEGIN 行之后；从 body_start 开始找，避免畸形输入让切片
        // 起点大于终点触发越界/panic。
        const body_end = std.mem.indexOfPos(u8, data, body_start, pem_end) orelse
            return error.UnsupportedPrivateKey;
        var b64: std.ArrayList(u8) = .empty;
        defer b64.deinit(alloc);
        for (data[body_start..body_end]) |ch| {
            if (ch == '\r' or ch == '\n' or ch == ' ' or ch == '\t') continue;
            try b64.append(alloc, ch);
        }
        const size = try std.base64.standard.Decoder.calcSizeForSlice(b64.items);
        owned = try alloc.alloc(u8, size);
        try std.base64.standard.Decoder.decode(owned.?, b64.items);
        raw = owned.?;
    }
    if (raw.len < openssh_magic.len or !std.mem.eql(u8, raw[0..openssh_magic.len], openssh_magic))
        return error.UnsupportedPrivateKey;
    var c = wire.Cursor.init(raw[openssh_magic.len..]);
    const cipher = try c.string();
    const kdf = try c.string();
    const kdfopts = try c.string();
    const nkeys = try c.u32be();
    if (nkeys != 1) return error.UnsupportedPrivateKey;
    const pub_blob = try c.string();
    const encrypted = try c.string();

    var decrypted: ?[]u8 = null;
    defer if (decrypted) |d| {
        std.crypto.secureZero(u8, d);
        alloc.free(d);
    };
    var priv_section: []const u8 = encrypted;
    if (!std.mem.eql(u8, cipher, "none")) {
        const pass = passphrase orelse return error.EncryptedPrivateKey;
        decrypted = try decryptSection(alloc, cipher, kdf, kdfopts, encrypted, pass);
        priv_section = decrypted.?;
    }

    var p = wire.Cursor.init(priv_section);
    const check1 = try p.u32be();
    const check2 = try p.u32be();
    if (check1 != check2) return error.InvalidPrivateKey;
    const key_type = try p.string();
    const kind = kindOf(key_type) orelse return error.UnsupportedKeyType;

    var key = PrivateKey{
        .kind = kind,
        .blob = try alloc.dupe(u8, pub_blob),
    };
    errdefer key.deinit(alloc);

    switch (kind) {
        .ed25519 => {
            const pub_bytes = try p.string();
            const priv_bytes = try p.string();
            if (pub_bytes.len != 32 or priv_bytes.len != 64) return error.InvalidPrivateKey;
            const seed = priv_bytes[0..32];
            key.ed = try Ed25519.KeyPair.generateDeterministic(seed.*);
        },
        .rsa => {
            const n = trimZeros(try p.mpint());
            const e = trimZeros(try p.mpint());
            const d = trimZeros(try p.mpint());
            _ = try p.mpint(); // iqmp
            _ = try p.mpint(); // p
            _ = try p.mpint(); // q
            const n_copy = try alloc.dupe(u8, n);
            errdefer alloc.free(n_copy);
            const e_copy = try alloc.dupe(u8, e);
            errdefer alloc.free(e_copy);
            const d_copy = try alloc.dupe(u8, d);
            key.rsa = .{ .n = n_copy, .e = e_copy, .d = d_copy };
        },
        .ecdsa_p256 => {
            _ = try p.string(); // curve
            const q = try p.string();
            if (q.len != 65) return error.InvalidPrivateKey;
            const d = trimZeros(try p.mpint());
            if (d.len > 32) return error.InvalidPrivateKey;
            var secret: [32]u8 = @splat(0);
            @memcpy(secret[32 - d.len ..], d);
            const sk = try Ecdsa.SecretKey.fromBytes(secret);
            key.ecdsa = try Ecdsa.KeyPair.fromSecretKey(sk);
            std.crypto.secureZero(u8, &secret);
        },
    }

    const comment = try p.string();
    key.comment = try alloc.dupe(u8, comment);
    return key;
}

const Aes256 = crypto.core.aes.Aes256;
const Aes128 = crypto.core.aes.Aes128;

fn decryptSection(
    alloc: std.mem.Allocator,
    cipher_name: []const u8,
    kdf_name: []const u8,
    kdfopts: []const u8,
    encrypted: []const u8,
    passphrase: []const u8,
) ![]u8 {
    if (!std.mem.eql(u8, kdf_name, "bcrypt")) return error.UnsupportedKeyCipher;
    var kc = wire.Cursor.init(kdfopts);
    const salt = try kc.string();
    const rounds = try kc.u32be();
    if (rounds > 1_000_000) return error.UnsupportedKeyCipher;

    var key_len: usize = 0;
    var iv_len: usize = 0;
    if (std.mem.eql(u8, cipher_name, "aes256-ctr")) {
        key_len = 32;
        iv_len = 16;
    } else if (std.mem.eql(u8, cipher_name, "aes128-ctr")) {
        key_len = 16;
        iv_len = 16;
    } else if (std.mem.eql(u8, cipher_name, "chacha20-poly1305@openssh.com")) {
        key_len = 64;
        iv_len = 0;
    } else return error.UnsupportedKeyCipher;

    const keyiv = try alloc.alloc(u8, key_len + iv_len);
    defer {
        std.crypto.secureZero(u8, keyiv);
        alloc.free(keyiv);
    }
    crypto.pwhash.bcrypt.opensshKdf(passphrase, salt, keyiv, rounds) catch return error.InvalidPrivateKey;

    const out = try alloc.dupe(u8, encrypted);
    errdefer alloc.free(out);

    if (key_len == 64) {
        _ = wire.Chacha.openRaw(keyiv[0..64].*, out) catch return error.BadPassphrase;
        return out;
    }

    const iv = keyiv[key_len..][0..16].*;
    if (key_len == 32) {
        decryptAesCtr(Aes256, keyiv[0..32].*, iv, out);
    } else {
        decryptAesCtr(Aes128, keyiv[0..16].*, iv, out);
    }
    return out;
}

/// AES-CTR 解密（密钥流异或）；只用于解密本地私钥段。
fn decryptAesCtr(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, out: []u8) void {
    var counter: u128 = std.mem.readInt(u128, &iv, .big);
    const ctx = Aes.initEnc(key);
    var offset: usize = 0;
    while (offset < out.len) : (offset += 16) {
        var block: [16]u8 = undefined;
        std.mem.writeInt(u128, &block, counter, .big);
        var stream: [16]u8 = undefined;
        ctx.encrypt(&stream, &block);
        const n = @min(@as(usize, 16), out.len - offset);
        for (out[offset..][0..n], stream[0..n]) |*b, k| b.* ^= k;
        counter +%= 1;
    }
}

const sha256_digest_info = "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
const sha512_digest_info = "\x30\x51\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x03\x05\x00\x04\x40";

fn rsaSign(alloc: std.mem.Allocator, key: RsaKey, msg: []const u8, comptime Hash: type) ![]u8 {
    const n_bytes = trimZeros(key.n);
    const em_len = n_bytes.len;
    var digest: [Hash.digest_length]u8 = undefined;
    Hash.hash(msg, &digest, .{});

    const prefix = if (Hash == Sha256) sha256_digest_info else sha512_digest_info;
    const t_len = prefix.len + digest.len;
    if (em_len < t_len + 11) return error.KeyTooSmall;

    var em = try alloc.alloc(u8, em_len);
    defer alloc.free(em);
    em[0] = 0;
    em[1] = 1;
    @memset(em[2 .. em_len - t_len - 1], 0xff);
    em[em_len - t_len - 1] = 0;
    @memcpy(em[em_len - t_len ..][0..prefix.len], prefix);
    @memcpy(em[em_len - digest.len ..], &digest);

    const Modulus = crypto.ff.Modulus(4096);
    const mod = Modulus.fromBytes(n_bytes, .big) catch return error.InvalidPrivateKey;
    const m = Modulus.Fe.fromBytes(mod, em, .big) catch return error.KeyTooSmall;
    const d = trimZeros(key.d);
    const s = mod.powWithEncodedExponent(m, d, .big) catch return error.InvalidPrivateKey;

    const out = try alloc.alloc(u8, em_len);
    errdefer alloc.free(out);
    s.toBytes(out, .big) catch return error.InvalidPrivateKey;
    return out;
}

/// 生成 SSH 签名 blob（含算法名字段）。
pub fn signBlob(
    alloc: std.mem.Allocator,
    key: PrivateKey,
    sig_algo: []const u8,
    msg: []const u8,
    io: std.Io,
) ![]u8 {
    var w = wire.Writer.init(alloc);
    errdefer w.deinit();
    try w.string(sig_algo);

    var data = wire.Writer.init(alloc);
    defer data.deinit();

    switch (key.kind) {
        .ed25519 => {
            const sig = try key.ed.?.sign(msg, null);
            try data.raw(&sig.toBytes());
        },
        .rsa => {
            const sig = if (std.mem.eql(u8, sig_algo, "rsa-sha2-512"))
                try rsaSign(alloc, key.rsa.?, msg, Sha512)
            else
                try rsaSign(alloc, key.rsa.?, msg, Sha256);
            defer alloc.free(sig);
            try data.raw(sig);
        },
        .ecdsa_p256 => {
            var noise: [Ecdsa.noise_length]u8 = undefined;
            io.random(&noise);
            const sig = try key.ecdsa.?.sign(msg, noise);
            try data.mpint(&sig.r);
            try data.mpint(&sig.s);
        },
    }

    try w.string(data.items());
    return w.list.toOwnedSlice(alloc);
}

// ---- OpenSSH 证书 ----

pub const Cert = struct {
    alloc: std.mem.Allocator,
    cert_type: []const u8,
    base_type: []const u8,
    /// 证书里内嵌的公钥 blob（不含证书字段），可直接用于验签。
    key_blob: []u8,
    ca_blob: []const u8,
    signature: []const u8,
    signed: []const u8,
    principals: []const u8,
    valid_after: u64,
    valid_before: u64,
    is_host: bool,
    critical_options: []const u8,
    reserved: []const u8,

    pub fn deinit(self: *Cert) void {
        self.alloc.free(self.key_blob);
    }
};

fn certBaseType(cert_type: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, cert_type, "ssh-ed25519-cert-v01@openssh.com")) return "ssh-ed25519";
    if (std.mem.eql(u8, cert_type, "ssh-rsa-cert-v01@openssh.com")) return "ssh-rsa";
    if (std.mem.eql(u8, cert_type, "rsa-sha2-256-cert-v01@openssh.com")) return "ssh-rsa";
    if (std.mem.eql(u8, cert_type, "rsa-sha2-512-cert-v01@openssh.com")) return "ssh-rsa";
    if (std.mem.eql(u8, cert_type, "ecdsa-sha2-nistp256-cert-v01@openssh.com")) return "ecdsa-sha2-nistp256";
    return null;
}

pub fn parseCert(alloc: std.mem.Allocator, blob: []const u8) !Cert {
    var c = wire.Cursor.init(blob);
    const cert_type = try c.string();
    const base_type = certBaseType(cert_type) orelse return error.UnsupportedKeyType;
    _ = try c.string(); // nonce
    const fields_start = c.pos;
    switch (kindOf(base_type) orelse return error.UnsupportedKeyType) {
        .ed25519 => _ = try c.string(),
        .rsa => {
            _ = try c.mpint();
            _ = try c.mpint();
        },
        .ecdsa_p256 => {
            _ = try c.string();
            _ = try c.string();
        },
    }
    const fields_end = c.pos;

    var key_blob = wire.Writer.init(alloc);
    errdefer key_blob.deinit();
    try key_blob.string(base_type);
    try key_blob.raw(blob[fields_start..fields_end]);

    _ = try c.u64be(); // serial
    const cert_kind = try c.u32be();
    _ = try c.string(); // key id
    const principals = try c.string();
    const valid_after = try c.u64be();
    const valid_before = try c.u64be();
    const critical_options = try c.string();
    _ = try c.string(); // extensions
    const reserved = try c.string();
    const ca_blob = try c.string();
    const signed_len = c.pos;
    const signature = try c.string();

    return .{
        .alloc = alloc,
        .cert_type = cert_type,
        .base_type = base_type,
        .key_blob = key_blob.list.toOwnedSlice(alloc) catch return error.OutOfMemory,
        .ca_blob = ca_blob,
        .signature = signature,
        .signed = blob[0..signed_len],
        .principals = principals,
        .valid_after = valid_after,
        .valid_before = valid_before,
        .is_host = cert_kind == 2,
        .critical_options = critical_options,
        .reserved = reserved,
    };
}

/// 校验证书签名、有效期与主机名/用户名。
pub fn verifyCert(alloc: std.mem.Allocator, cert: Cert, now: u64, name: []const u8, want_host: bool) !void {
    if (cert.is_host != want_host) return error.CertificateTypeMismatch;
    // 未实现的 critical options 不能静默忽略（否则 source-address 等限制
    // 会失效）；保留字段按协议必须为空，直接拒绝畸形证书。
    if (cert.reserved.len != 0) return error.CertificateMalformed;
    if (cert.critical_options.len != 0) return error.CertificateUnsupportedCritical;
    if (now < cert.valid_after or now > cert.valid_before) return error.CertificateExpired;
    var matched = cert.principals.len == 0;
    var it = std.mem.splitScalar(u8, cert.principals, ',');
    while (it.next()) |p| {
        if (glob.match(p, name)) matched = true;
    }
    if (!matched) return error.CertificatePrincipalMismatch;
    try verifySignature(alloc, cert.ca_blob, cert.signature, cert.signed);
}

/// 把证书里内嵌的公钥转成普通公钥 blob，用于和私钥匹配。
/// 读公钥/证书文件：`.pub` 是“类型 base64 注释”，也可能是裸 wire blob。
pub fn fileKeyBlob(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const text = std.mem.trim(u8, data, " \t\r\n");
    if (text.len == 0) return error.InvalidKey;
    const is_text = std.mem.startsWith(u8, text, "ssh-") or
        std.mem.startsWith(u8, text, "ecdsa-") or
        std.mem.startsWith(u8, text, "sk-");
    if (!is_text) return alloc.dupe(u8, text);
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    _ = it.next() orelse return error.InvalidKey;
    const b64 = it.next() orelse return error.InvalidKey;
    const size = try std.base64.standard.Decoder.calcSizeForSlice(b64);
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    try std.base64.standard.Decoder.decode(out, b64);
    return out;
}

pub fn certKeyBlob(alloc: std.mem.Allocator, blob: []const u8) ![]u8 {
    var cert = try parseCert(alloc, blob);
    defer cert.deinit();
    return alloc.dupe(u8, cert.key_blob);
}
