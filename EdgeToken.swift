import Foundation

/// Sec-MS-GEC "v2" token: <16 hex CS64>-<64 hex modified SHA-256>.
/// Ported from rany2/edge-tts 7.3.1 drm.py (LGPL-3.0).
enum EdgeToken {
    private static let initial: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private static let midState: [UInt32] = [0xfd9fbea2, 0x91243ce7, 0xbe499094, 0xcd2e1e0a, 0x6c006f49, 0x04bd35ab, 0xfeb0a7e4, 0x03effbd2]
    private static let schedule: [UInt32] = [0xeb24bf9e, 0x1558691f, 0xa0c09ee2, 0x0cfa32ba, 0xa622ee8c, 0xd1dd9491, 0xc0dd25a0, 0xf9e70ab6, 0xf0c31573, 0x7058ce4e, 0x7188e606, 0x00e5ab33, 0xd258b060, 0x72766564]
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]
    private static let adjustment: UInt32 = 0xc9dc06a7
    private static let coefficients: [(UInt32, UInt32)] = [
        (0xe82e91b1, 0xb32700d0), (0x44de24c6, 0x88dff51d), (0x3beb65bc, 0x29514038), (0xc89c5933, 0xb328cbdf),
        (0x8d1ec211, 0xd405b4d5), (0x314ef5d5, 0x26e55f3c), (0xe92491b1, 0x607801c6), (0xf0a5b9d5, 0x82b2c1fb),
        (0x06064cf3, 0xfa51a3da), (0xda79fa60, 0x207cc464), (0xbed20560, 0x3c3c74f3), (0x89f9c9f8, 0xd2d14b61),
        (0x35fa38c6, 0xbb04a2c1), (0xcb49e3c6, 0xc5626167)
    ]

    static func make(unixSeconds: TimeInterval, token: String) -> String {
        var ticks = UInt64(unixSeconds.rounded(.down)) + 11_644_473_600
        ticks -= ticks % 300
        let data = [UInt8]("\(ticks * 10_000_000)\(token)".utf8)
        let state = sha256(data)
        let (c0, c1) = cs64(data, state)
        return hex(c0.byteSwapped) + hex(c1.byteSwapped) + "-" + state.map(hex).joined()
    }

    private static func hex(_ v: UInt32) -> String { String(format: "%08X", v) }
    private static func rol16(_ v: UInt32) -> UInt32 { (v << 16) | (v >> 16) }
    private static func rotr(_ v: UInt32, _ n: UInt32) -> UInt32 { (v >> n) | (v << (32 - n)) }
    private static func sigma0(_ v: UInt32) -> UInt32 { rotr(v, 7) ^ rotr(v, 18) ^ (v >> 3) }
    private static func sigma1(_ v: UInt32) -> UInt32 { rotr(v, 17) ^ rotr(v, 19) ^ (v >> 10) }
    private static func beInt<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func rounds(_ s: [UInt32], _ w: [UInt32], first: Int) -> [UInt32] {
        var a = s[0], b = s[1], c = s[2], d = s[3], e = s[4], f = s[5], g = s[6], h = s[7]
        for i in first..<64 {
            let ki = (first == 14 && i == 14) ? adjustment : k[i]
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = g ^ (e & (f ^ g))
            let t1 = h &+ s1 &+ ch &+ ki &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) | (c & (a | b))
            let t2 = s0 &+ maj
            h = g; g = f; f = e; e = d &+ t1
            d = c; c = b; b = a; a = t1 &+ t2
        }
        return [a, b, c, d, e, f, g, h]
    }

    private static func expand(_ w: inout [UInt32], from: Int) {
        for i in from..<64 {
            let v = sigma1(w[i - 2]) &+ w[i - 7] &+ sigma0(w[i - 15]) &+ w[i - 16]
            w.append(v)
        }
    }

    private static func firstBlock(_ head: [UInt8]) -> [UInt32] {
        var w = [UInt32](repeating: 0, count: 14)
        w.append(beInt(head[0..<3]))
        w.append(beInt(head[3..<7]))
        for i in 16..<30 {
            var v = schedule[i - 16]
            let x = sigma1(w[i - 2])
            v = v &+ (i == 16 ? x ^ 0x000b92c0 : x)
            if i - 7 >= 14 { v = v &+ w[i - 7] }
            if i - 15 >= 14 {
                let y = sigma0(w[i - 15])
                v = v &+ (i == 29 ? y ^ 0x059c0b80 : y)
            }
            w.append(v)
        }
        let w30 = sigma1(w[28]) &+ w[23] &+ sigma0(w[15]) &+ w[14] &+ adjustment &- k[14]
        w.append(w30)
        expand(&w, from: 31)
        let working = rounds(midState, w, first: 14)
        return zip(initial, working).map { $0 &+ $1 }
    }

    private static func sha256(_ data: [UInt8]) -> [UInt32] {
        let length = 57 + data.count
        let padLength = (((55 - length) % 64) + 64) % 64
        var padded = Array(data[7...])
        padded.append(0x80)
        padded.append(contentsOf: [UInt8](repeating: 0, count: padLength))
        let bits = UInt64(length * 8)
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift)))
        }
        var state = firstBlock(Array(data[0..<7]))
        for offset in stride(from: 0, to: padded.count, by: 64) {
            var w = (0..<16).map { j in beInt(padded[(offset + j * 4)..<(offset + j * 4 + 4)]) }
            expand(&w, from: 16)
            let working = rounds(state, w, first: 0)
            state = zip(state, working).map { $0 &+ $1 }
        }
        return state
    }

    private static func cs64(_ data: [UInt8], _ state: [UInt32]) -> (UInt32, UInt32) {
        let keyA = state[0].byteSwapped | 1
        let keyB = state[1].byteSwapped | 1
        let factors: [UInt32] = [keyA &* 0x82893933, keyB &* 0x82893933]
        var terms = coefficients.enumerated().map { i, pair in pair.0 &* factors[i % 2] }
        var offsets = coefficients.map { $0.1 }

        var bytes: [UInt8] = [0]
        bytes.append(contentsOf: data)
        while bytes.count % 4 != 0 { bytes.append(0) }
        var words = stride(from: 0, to: bytes.count, by: 4).map { o in beInt(bytes[o..<(o + 4)]).byteSwapped }
        if words.count % 2 != 0 { words.append(0) }

        for (i, word) in words.enumerated() {
            var term = word &* (i % 2 == 0 ? keyA : keyB)
            var offset = rol16(word) &* (i % 2 == 0 ? 0xef0569fb : 0xc31713db)
            if i == 0 {
                term = term &+ (0xf2f90b1a &* factors[0])
                offset = offset &+ 0x0b1a0000
            }
            terms.append(term)
            offsets.append(offset)
        }

        var swapAcc: UInt32 = 0, swapLast: UInt32 = 0, st: UInt32 = 0, acc: UInt32 = 0
        for i in stride(from: 0, to: terms.count, by: 2) {
            let x = terms[i], y = terms[i + 1]
            var t = rol16(offsets[i] &+ x)
            var q = t &* 0x76f50f34
            swapAcc = swapAcc &+ (rol16(q) &* 0xc3efea97 &+ q)
            t = rol16(offsets[i + 1] &+ y)
            q = t &* 0x1881ce3c
            swapLast = rol16(q) &* 0x35bd1ec9 &+ q
            swapAcc = swapAcc &+ swapLast
            st = st &* keyA &+ x
            st = rol16(st) &* 0xcf98b111
            st = rol16(st) &* 0x87085b9f
            st = rol16(st) &* 0x12ceb96d
            st = rol16(st) &* 0x257e1d83
            acc = acc &+ st
            t = st &* keyB &+ y
            t = rol16(t) &* 0xa27416f5
            t = rol16(t) &* 0xd38396ff
            st = rol16(rol16(t) &* 0x7c932b89) &* 0xbfa49f69
            acc = acc &+ st
        }
        return (swapLast ^ st, swapAcc ^ acc)
    }
}
