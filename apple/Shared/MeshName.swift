import Foundation
import CryptoKit
import Darwin

/// Npub text rules, with no node: the npub checksum and its mesh address.
/// The same rules as fips-apple's `MeshName` (docs/BRIDGE_CONTRACT.md, "resolve").
enum MeshName {
    /// Lowercased, trimmed, without a trailing `.fips` / `.fips.`.
    static func clean(_ npub: String) -> String {
        var n = npub.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        if n.hasSuffix(".fips") { n.removeLast(5) }
        return n
    }

    /// The 32-byte x-only key in an npub, checksum verified (BIP-173 bech32),
    /// or nil, so a mistyped npub is never turned into a stranger's address.
    static func key(npub: String) -> Data? {
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        guard npub.count == 63, npub.hasPrefix("npub1") else { return nil }
        var values: [UInt8] = []
        for c in npub.dropFirst(5) {
            guard let i = charset.firstIndex(of: c) else { return nil }
            values.append(UInt8(i))
        }
        let hrp = Array("npub".utf8)
        guard polymod(hrp.map { $0 >> 5 } + [0] + hrp.map { $0 & 31 } + values) == 1 else { return nil }
        var acc = 0, bits = 0
        var out = Data()
        for v in values.dropLast(6) {
            acc = (acc << 5) | Int(v); bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8((acc >> bits) & 0xff)) }
        }
        guard out.count == 32, acc & ((1 << bits) - 1) == 0 else { return nil }
        return out
    }

    /// The npub of a 32-byte x-only key.
    static func npub(key: Data) -> String {
        let hrp = Array("npub".utf8)
        var values: [UInt8] = [], acc = 0, bits = 0
        for b in key {
            acc = (acc << 8 | Int(b)) & 0xfff; bits += 8
            while bits >= 5 { bits -= 5; values.append(UInt8(acc >> bits & 31)) }
        }
        if bits > 0 { values.append(UInt8(acc << (5 - bits) & 31)) }
        let sum = polymod(hrp.map { $0 >> 5 } + [0] + hrp.map { $0 & 31 } + values + [UInt8](repeating: 0, count: 6)) ^ 1
        values += (0..<6).map { UInt8(sum >> (5 * (5 - UInt32($0))) & 31) }
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        return "npub1" + String(values.map { charset[Int($0)] })
    }

    /// The npub's mesh address: `fd` + the first 15 bytes of SHA-256 of its
    /// key (RFC 5952 text), or nil for a bad npub. Accepts `.fips` names.
    static func address(of npub: String) -> String? {
        guard let k = key(npub: clean(npub)) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0xfd
        bytes[1...] = Array(SHA256.hash(data: k).prefix(15))[...]
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { $0.copyBytes(from: bytes) }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        let g: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var chk: UInt32 = 1
        for v in values {
            let b = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ UInt32(v)
            for i in 0..<5 where (b >> i) & 1 == 1 { chk ^= g[i] }
        }
        return chk
    }
}
