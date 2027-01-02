import Foundation
#if canImport(Darwin)
import CoreFoundation
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - 0. Pure-Swift RFC 1321 MD5 & FIPS 180-4 SHA-1 / SHA-256 Digest Helpers

enum RA2HTCrypto {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func hexString(_ data: Data) -> String {
        var chars = [UInt8]()
        chars.reserveCapacity(data.count * 2)
        for byte in data {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: chars, as: UTF8.self)
    }

    static func is40CharHexSHA1(_ raw: String) -> Bool {
        guard raw.utf8.count == 40 else { return false }
        for b in raw.utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            let isUpperHex = (b >= 0x41 && b <= 0x46)
            if !(isDigit || isLowerHex || isUpperHex) {
                return false
            }
        }
        return true
    }

    static func sha1(_ data: Data) -> Data {
        var h0: UInt32 = 0x6745_2301
        var h1: UInt32 = 0xEFCD_AB89
        var h2: UInt32 = 0x98BA_DCFE
        var h3: UInt32 = 0x1032_5476
        var h4: UInt32 = 0xC3D2_E1F0

        var msg = Array(data)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8((bitLen >> UInt64(shift)) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        var offset = 0
        while offset < msg.count {
            for i in 0..<16 {
                let idx = offset + i * 4
                w[i] = (UInt32(msg[idx]) << 24)
                    | (UInt32(msg[idx + 1]) << 16)
                    | (UInt32(msg[idx + 2]) << 8)
                    | UInt32(msg[idx + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4

            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                if i < 20 {
                    f = (b & c) | ((~b) & d)
                    k = 0x5A82_7999
                } else if i < 40 {
                    f = b ^ c ^ d
                    k = 0x6ED9_EBA1
                } else if i < 60 {
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1B_BCDC
                } else {
                    f = b ^ c ^ d
                    k = 0xCA62_C1D6
                }
                let rotA = (a << 5) | (a >> 27)
                let temp = rotA &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            offset += 64
        }

        var out = Data(capacity: 20)
        for word in [h0, h1, h2, h3, h4] {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }

    static func sha1Hex(_ data: Data) -> String {
        hexString(sha1(data))
    }

    private static let sha256K: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    static func sha256(_ data: Data) -> Data {
        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        var msg = Array(data)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8((bitLen >> UInt64(shift)) & 0xFF))
        }

        @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
            (x >> n) | (x << (32 - n))
        }

        var w = [UInt32](repeating: 0, count: 64)
        var offset = 0
        while offset < msg.count {
            for i in 0..<16 {
                let idx = offset + i * 4
                w[i] = (UInt32(msg[idx]) << 24)
                    | (UInt32(msg[idx + 1]) << 16)
                    | (UInt32(msg[idx + 2]) << 8)
                    | UInt32(msg[idx + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0, b = h1, c = h2, d = h3
            var e = h4, f = h5, g = h6, h = h7

            for i in 0..<64 {
                let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ S1 &+ ch &+ sha256K[i] &+ w[i]
                let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = S0 &+ maj

                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            h5 = h5 &+ f
            h6 = h6 &+ g
            h7 = h7 &+ h
            offset += 64
        }

        var out = Data(capacity: 32)
        for word in [h0, h1, h2, h3, h4, h5, h6, h7] {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }

    static func sha256Hex(_ data: Data) -> String {
        hexString(sha256(data))
    }

    static func hmacSHA256(key: Data, message: Data) -> Data {
        let blockSize = 64
        var normalizedKey: [UInt8]
        if key.count > blockSize {
            normalizedKey = Array(sha256(key))
        } else {
            normalizedKey = Array(key)
        }
        if normalizedKey.count < blockSize {
            normalizedKey.append(contentsOf: repeatElement(0, count: blockSize - normalizedKey.count))
        }
        var oKeyPad = [UInt8](repeating: 0x5C, count: blockSize)
        var iKeyPad = [UInt8](repeating: 0x36, count: blockSize)
        for i in 0..<blockSize {
            oKeyPad[i] ^= normalizedKey[i]
            iKeyPad[i] ^= normalizedKey[i]
        }
        var inner = Data(iKeyPad)
        inner.append(message)
        let innerHash = sha256(inner)
        var outer = Data(oKeyPad)
        outer.append(innerHash)
        return sha256(outer)
    }

    private static let md5S: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    ]

    private static let md5K: [UInt32] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391
    ]

    /// Pure-Swift RFC 1321 MD5 digest (16 bytes), used by HTPlatform `c2g_Login.password` (`0x52e080`).
    static func md5(_ data: Data) -> Data {
        var a0: UInt32 = 0x6745_2301
        var b0: UInt32 = 0xEFCD_AB89
        var c0: UInt32 = 0x98BA_DCFE
        var d0: UInt32 = 0x1032_5476

        var msg = Array(data)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 0, through: 56, by: 8) {
            msg.append(UInt8((bitLen >> UInt64(shift)) & 0xFF))
        }

        var m = [UInt32](repeating: 0, count: 16)
        var offset = 0
        while offset < msg.count {
            for i in 0..<16 {
                let idx = offset + i * 4
                m[i] = UInt32(msg[idx])
                    | (UInt32(msg[idx + 1]) << 8)
                    | (UInt32(msg[idx + 2]) << 16)
                    | (UInt32(msg[idx + 3]) << 24)
            }

            var A = a0
            var B = b0
            var C = c0
            var D = d0

            for i in 0..<64 {
                let F: UInt32
                let g: Int
                if i < 16 {
                    F = (B & C) | ((~B) & D)
                    g = i
                } else if i < 32 {
                    F = (D & B) | ((~D) & C)
                    g = (5 * i + 1) % 16
                } else if i < 48 {
                    F = B ^ C ^ D
                    g = (3 * i + 5) % 16
                } else {
                    F = C ^ (B | (~D))
                    g = (7 * i) % 16
                }
                let sum = F &+ A &+ md5K[i] &+ m[g]
                let s = md5S[i]
                let rotated = (sum << s) | (sum >> (32 - s))
                A = D
                D = C
                C = B
                B = B &+ rotated
            }

            a0 = a0 &+ A
            b0 = b0 &+ B
            c0 = c0 &+ C
            d0 = d0 &+ D
            offset += 64
        }

        var out = Data(capacity: 16)
        for word in [a0, b0, c0, d0] {
            out.append(UInt8(word & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 24) & 0xFF))
        }
        return out
    }

    static func md5Hex(_ data: Data) -> String {
        hexString(md5(data))
    }

    static func is32CharHexMD5(_ raw: String) -> Bool {
        guard raw.utf8.count == 32 else { return false }
        for b in raw.utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            let isUpperHex = (b >= 0x41 && b <= 0x46)
            if !(isDigit || isLowerHex || isUpperHex) {
                return false
            }
        }
        return true
    }

    /// Replicates `HTEsport.Client` `DoLogin` -> `GetMD5` (`0x521495 -> 0x52e080`, `ds:0x28de1fc = Encoding.UTF8`):
    /// hashes `UTF-8(password)` into a 32-character lowercase MD5 hex string,
    /// or normalizes an already-hashed 32-character hex digest to lowercase.
    static func passwordWireMD5Hex(_ rawPassword: String) -> String {
        if is32CharHexMD5(rawPassword) {
            return rawPassword.lowercased()
        }
        return md5Hex(Data(rawPassword.utf8))
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ bytes: [UInt8], offset: Int = 0, count: Int? = nil, seed: UInt32 = 0) -> UInt32 {
        let len = count ?? (bytes.count - offset)
        guard len > 0, offset >= 0, offset + len <= bytes.count else { return seed }
        var crc: UInt32 = seed ^ 0xFFFF_FFFF
        let end = offset + len
        var idx = offset
        while idx < end {
            let lutIdx = Int((crc ^ UInt32(bytes[idx])) & 0xFF)
            crc = crc32Table[lutIdx] ^ (crc >> 8)
            idx += 1
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        crc32([UInt8](data), seed: seed)
    }

    /// Replicates `gamemd-spawn.exe` (`0x00b7ba6c..0x00b7bb8f`) CnCNet `[Tunnel]` payload XOR key:
    /// `crc1 = CRC32_IEEE(0, mp.dat)`, `crc2 = CRC32_IEEE(crc1, SPAWNER.XDP)`,
    /// `xorKey = (crc2 + ((GameID >> 16) & 0xFFFF)) & 0xFFFFFFFF`.
    static func cncnetTunnelXorKey(mpDat: Data, spawnerXdp: Data, gameID: Int32) -> UInt32 {
        let crc1 = crc32(mpDat, seed: 0)
        let crc2 = crc32(spawnerXdp, seed: crc1)
        let high16 = (UInt32(bitPattern: gameID) >> 16) & 0xFFFF
        return crc2 &+ high16
    }

    @inline(__always)
    static func bitReverse8(_ b: UInt8) -> UInt8 {
        var x = b
        x = ((x & 0xF0) >> 4) | ((x & 0x0F) << 4)
        x = ((x & 0xCC) >> 2) | ((x & 0x33) << 2)
        x = ((x & 0xAA) >> 1) | ((x & 0x55) << 1)
        return x
    }

    /// Replicates `HTEsport.Client.exe` `.ra2mp` `1.txt` DES key derivation (`0x522a20 -> 0x522860`):
    /// 1. XOR-folds the low byte of each UTF-16 code unit into `acc[i % 8]`.
    /// 2. Reverses the 8 bits of each byte (`0x522860`).
    /// For `"Ra2mpMAP!"`, yields `[0xCE, 0x86, 0x4C, 0xB6, 0x0E, 0xB2, 0x82, 0x0A]`.
    static func deriveRa2mpDESKey(password: String = RA2HTProtocolDefaults.ra2mpInnerDecryptPassword) -> [UInt8] {
        var acc = [UInt8](repeating: 0, count: 8)
        for (idx, codeUnit) in password.utf16.enumerated() {
            acc[idx & 7] ^= UInt8(truncatingIfNeeded: codeUnit)
        }
        return acc.map { bitReverse8($0) }
    }

    // MARK: - Pure-Swift FIPS 46-3 DES-ECB (CipherMode.ECB = 2, PaddingMode.Zeros = 3)

    private static let desIP: [Int] = [
        58, 50, 42, 34, 26, 18, 10, 2,
        60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6,
        64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17,  9, 1,
        59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5,
        63, 55, 47, 39, 31, 23, 15, 7
    ]

    private static let desFP: [Int] = [
        40, 8, 48, 16, 56, 24, 64, 32,
        39, 7, 47, 15, 55, 23, 63, 31,
        38, 6, 46, 14, 54, 22, 62, 30,
        37, 5, 45, 13, 53, 21, 61, 29,
        36, 4, 44, 12, 52, 20, 60, 28,
        35, 3, 43, 11, 51, 19, 59, 27,
        34, 2, 42, 10, 50, 18, 58, 26,
        33, 1, 41,  9, 49, 17, 57, 25
    ]

    private static let desE: [Int] = [
        32,  1,  2,  3,  4,  5,
         4,  5,  6,  7,  8,  9,
         8,  9, 10, 11, 12, 13,
        12, 13, 14, 15, 16, 17,
        16, 17, 18, 19, 20, 21,
        20, 21, 22, 23, 24, 25,
        24, 25, 26, 27, 28, 29,
        28, 29, 30, 31, 32,  1
    ]

    private static let desP: [Int] = [
        16,  7, 20, 21, 29, 12, 28, 17,
         1, 15, 23, 26,  5, 18, 31, 10,
         2,  8, 24, 14, 32, 27,  3,  9,
        19, 13, 30,  6, 22, 11,  4, 25
    ]

    private static let desPC1: [Int] = [
        57, 49, 41, 33, 25, 17,  9,
         1, 58, 50, 42, 34, 26, 18,
        10,  2, 59, 51, 43, 35, 27,
        19, 11,  3, 60, 52, 44, 36,
        63, 55, 47, 39, 31, 23, 15,
         7, 62, 54, 46, 38, 30, 22,
        14,  6, 61, 53, 45, 37, 29,
        21, 13,  5, 28, 20, 12,  4
    ]

    private static let desPC2: [Int] = [
        14, 17, 11, 24,  1,  5,
         3, 28, 15,  6, 21, 10,
        23, 19, 12,  4, 26,  8,
        16,  7, 27, 20, 13,  2,
        41, 52, 31, 37, 47, 55,
        30, 40, 51, 45, 33, 48,
        44, 49, 39, 56, 34, 53,
        46, 42, 50, 36, 29, 32
    ]

    private static let desShifts: [Int] = [
        1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1
    ]

    private static let desSBoxes: [[UInt32]] = [
        [
            14,  4, 13,  1,  2, 15, 11,  8,  3, 10,  6, 12,  5,  9,  0,  7,
             0, 15,  7,  4, 14,  2, 13,  1, 10,  6, 12, 11,  9,  5,  3,  8,
             4,  1, 14,  8, 13,  6,  2, 11, 15, 12,  9,  7,  3, 10,  5,  0,
            15, 12,  8,  2,  4,  9,  1,  7,  5, 11,  3, 14, 10,  0,  6, 13
        ],
        [
            15,  1,  8, 14,  6, 11,  3,  4,  9,  7,  2, 13, 12,  0,  5, 10,
             3, 13,  4,  7, 15,  2,  8, 14, 12,  0,  1, 10,  6,  9, 11,  5,
             0, 14,  7, 11, 10,  4, 13,  1,  5,  8, 12,  6,  9,  3,  2, 15,
            13,  8, 10,  1,  3, 15,  4,  2, 11,  6,  7, 12,  0,  5, 14,  9
        ],
        [
            10,  0,  9, 14,  6,  3, 15,  5,  1, 13, 12,  7, 11,  4,  2,  8,
            13,  7,  0,  9,  3,  4,  6, 10,  2,  8,  5, 14, 12, 11, 15,  1,
            13,  6,  4,  9,  8, 15,  3,  0, 11,  1,  2, 12,  5, 10, 14,  7,
             1, 10, 13,  0,  6,  9,  8,  7,  4, 15, 14,  3, 11,  5,  2, 12
        ],
        [
             7, 13, 14,  3,  0,  6,  9, 10,  1,  2,  8,  5, 11, 12,  4, 15,
            13,  8, 11,  5,  6, 15,  0,  3,  4,  7,  2, 12,  1, 10, 14,  9,
            10,  6,  9,  0, 12, 11,  7, 13, 15,  1,  3, 14,  5,  2,  8,  4,
             3, 15,  0,  6, 10,  1, 13,  8,  9,  4,  5, 11, 12,  7,  2, 14
        ],
        [
             2, 12,  4,  1,  7, 10, 11,  6,  8,  5,  3, 15, 13,  0, 14,  9,
            14, 11,  2, 12,  4,  7, 13,  1,  5,  0, 15, 10,  3,  9,  8,  6,
             4,  2,  1, 11, 10, 13,  7,  8, 15,  9, 12,  5,  6,  3,  0, 14,
            11,  8, 12,  7,  1, 14,  2, 13,  6, 15,  0,  9, 10,  4,  5,  3
        ],
        [
            12,  1, 10, 15,  9,  2,  6,  8,  0, 13,  3,  4, 14,  7,  5, 11,
            10, 15,  4,  2,  7, 12,  9,  5,  6,  1, 13, 14,  0, 11,  3,  8,
             9, 14, 15,  5,  2,  8, 12,  3,  7,  0,  4, 10,  1, 13, 11,  6,
             4,  3,  2, 12,  9,  5, 15, 10, 11, 14,  1,  7,  6,  0,  8, 13
        ],
        [
             4, 11,  2, 14, 15,  0,  8, 13,  3, 12,  9,  7,  5, 10,  6,  1,
            13,  0, 11,  7,  4,  9,  1, 10, 14,  3,  5, 12,  2, 15,  8,  6,
             1,  4, 11, 13, 12,  3,  7, 14, 10, 15,  6,  8,  0,  5,  9,  2,
             6, 11, 13,  8,  1,  4, 10,  7,  9,  5,  0, 15, 14,  2,  3, 12
        ],
        [
            13,  2,  8,  4,  6, 15, 11,  1, 10,  9,  3, 14,  5,  0, 12,  7,
             1, 15, 13,  8, 10,  3,  7,  4, 12,  5,  6, 11,  0, 14,  9,  2,
             7, 11,  4,  1,  9, 12, 14,  2,  0,  6, 10, 13, 15,  3,  5,  8,
             2,  1, 14,  7,  4, 10,  8, 13, 15, 12,  9,  0,  3,  5,  6, 11
        ]
    ]

    private static func desSubkeys(for key: [UInt8]) -> [UInt64] {
        var key64: UInt64 = 0
        for i in 0..<8 {
            key64 = (key64 << 8) | UInt64(key[i])
        }

        var pc1: UInt64 = 0
        for bitPos in desPC1 {
            pc1 = (pc1 << 1) | ((key64 >> UInt64(64 - bitPos)) & 1)
        }

        var c = UInt32((pc1 >> 28) & 0x0FFF_FFFF)
        var d = UInt32(pc1 & 0x0FFF_FFFF)
        var subkeys = [UInt64](repeating: 0, count: 16)

        for round in 0..<16 {
            let s = UInt32(desShifts[round])
            c = ((c << s) | (c >> (28 - s))) & 0x0FFF_FFFF
            d = ((d << s) | (d >> (28 - s))) & 0x0FFF_FFFF
            let cd = (UInt64(c) << 28) | UInt64(d)

            var k48: UInt64 = 0
            for bitPos in desPC2 {
                k48 = (k48 << 1) | ((cd >> UInt64(56 - bitPos)) & 1)
            }
            subkeys[round] = k48
        }
        return subkeys
    }

    @inline(__always)
    private static func desCryptBlock(_ block: UInt64, subkeys: [UInt64]) -> UInt64 {
        var ip: UInt64 = 0
        for bitPos in desIP {
            ip = (ip << 1) | ((block >> UInt64(64 - bitPos)) & 1)
        }

        var l = UInt32((ip >> 32) & 0xFFFF_FFFF)
        var r = UInt32(ip & 0xFFFF_FFFF)

        for round in 0..<16 {
            var er: UInt64 = 0
            for bitPos in desE {
                er = (er << 1) | UInt64((r >> UInt32(32 - bitPos)) & 1)
            }
            let x = er ^ subkeys[round]

            var sOut: UInt32 = 0
            for box in 0..<8 {
                let six = Int((x >> UInt64(42 - box * 6)) & 0x3F)
                let row = ((six & 0x20) >> 4) | (six & 0x01)
                let col = (six >> 1) & 0x0F
                sOut = (sOut << 4) | desSBoxes[box][row * 16 + col]
            }

            var fOut: UInt32 = 0
            for bitPos in desP {
                fOut = (fOut << 1) | ((sOut >> UInt32(32 - bitPos)) & 1)
            }

            let nextR = l ^ fOut
            l = r
            r = nextR
        }

        let rl = (UInt64(r) << 32) | UInt64(l)
        var fp: UInt64 = 0
        for bitPos in desFP {
            fp = (fp << 1) | ((rl >> UInt64(64 - bitPos)) & 1)
        }
        return fp
    }

    static func desECBDecrypt(_ cipher: Data, key: [UInt8]) -> Data? {
        guard key.count == 8, !cipher.isEmpty, (cipher.count % 8) == 0 else { return nil }
        let decKeys = Array(desSubkeys(for: key).reversed())
        let inBytes = [UInt8](cipher)
        var out = [UInt8](repeating: 0, count: inBytes.count)

        var off = 0
        while off < inBytes.count {
            var blk: UInt64 = 0
            for i in 0..<8 {
                blk = (blk << 8) | UInt64(inBytes[off + i])
            }
            let plainBlk = desCryptBlock(blk, subkeys: decKeys)
            for i in 0..<8 {
                out[off + i] = UInt8((plainBlk >> UInt64(56 - i * 8)) & 0xFF)
            }
            off += 8
        }
        return Data(out)
    }

    static func desECBEncrypt(_ plain: Data, key: [UInt8]) -> Data? {
        guard key.count == 8, !plain.isEmpty else { return nil }
        let encKeys = desSubkeys(for: key)
        var inBytes = [UInt8](plain)
        let rem = inBytes.count % 8
        if rem != 0 {
            inBytes.append(contentsOf: repeatElement(UInt8(0), count: 8 - rem))
        }
        var out = [UInt8](repeating: 0, count: inBytes.count)

        var off = 0
        while off < inBytes.count {
            var blk: UInt64 = 0
            for i in 0..<8 {
                blk = (blk << 8) | UInt64(inBytes[off + i])
            }
            let encBlk = desCryptBlock(blk, subkeys: encKeys)
            for i in 0..<8 {
                out[off + i] = UInt8((encBlk >> UInt64(56 - i * 8)) & 0xFF)
            }
            off += 8
        }
        return Data(out)
    }
}

// MARK: - 1. UTF-8 Primary Wire Text Codec with GB18030 / GB2312 Legacy Fallback

enum RA2HTGB18030Codec {
    /// Strict RFC 3629 UTF-8 byte sequence validator so valid UTF-8 wire strings
    /// (such as 12-byte `g2c_LoginReturn.restext` `E5 AF 86 E7 A0 81 E9 94 99 E8 AF AF`)
    /// are always decoded as UTF-8 before falling back to legacy GB18030/GBK.
    static func isValidUTF8(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let bytes = [UInt8](data)
        var i = 0
        let n = bytes.count
        while i < n {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
            } else if b0 >= 0xC2 && b0 <= 0xDF {
                guard i + 1 < n else { return false }
                let b1 = bytes[i + 1]
                guard (b1 & 0xC0) == 0x80 else { return false }
                i += 2
            } else if b0 == 0xE0 {
                guard i + 2 < n else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard (b1 >= 0xA0 && b1 <= 0xBF) && ((b2 & 0xC0) == 0x80) else { return false }
                i += 3
            } else if (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF) {
                guard i + 2 < n else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard ((b1 & 0xC0) == 0x80) && ((b2 & 0xC0) == 0x80) else { return false }
                i += 3
            } else if b0 == 0xED {
                guard i + 2 < n else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard (b1 >= 0x80 && b1 <= 0x9F) && ((b2 & 0xC0) == 0x80) else { return false }
                i += 3
            } else if b0 == 0xF0 {
                guard i + 3 < n else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard (b1 >= 0x90 && b1 <= 0xBF)
                    && ((b2 & 0xC0) == 0x80)
                    && ((b3 & 0xC0) == 0x80)
                else { return false }
                i += 4
            } else if b0 >= 0xF1 && b0 <= 0xF3 {
                guard i + 3 < n else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard ((b1 & 0xC0) == 0x80)
                    && ((b2 & 0xC0) == 0x80)
                    && ((b3 & 0xC0) == 0x80)
                else { return false }
                i += 4
            } else if b0 == 0xF4 {
                guard i + 3 < n else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard (b1 >= 0x80 && b1 <= 0x8F)
                    && ((b2 & 0xC0) == 0x80)
                    && ((b3 & 0xC0) == 0x80)
                else { return false }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    static func encodeWireText(_ text: String) -> Data {
        Data(text.utf8)
    }

    #if canImport(Darwin)
    static let gb18030Encoding: String.Encoding = {
        let iana = CFStringConvertIANACharSetNameToEncoding("GB18030" as CFString)
        let cfEnc: CFStringEncoding = (iana != kCFStringEncodingInvalidId) ? iana : CFStringEncoding(0x0632)
        let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
        return String.Encoding(rawValue: nsEnc)
    }()

    static let cp936Encoding: String.Encoding = {
        let cfEnc = CFStringConvertWindowsCodepageToEncoding(936)
        if cfEnc != kCFStringEncodingInvalidId {
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
        }
        return gb18030Encoding
    }()

    static func encode(_ text: String) -> Data {
        guard !text.isEmpty else { return Data() }
        if let gbData = text.data(using: gb18030Encoding) {
            return gbData
        }
        return Data(text.utf8)
    }

    static func encodeCP936(_ text: String) -> Data {
        guard !text.isEmpty else { return Data() }
        let utf8Data = Data(text.utf8)
        if utf8Data.allSatisfy({ $0 < 0x80 }) {
            return utf8Data
        }
        if let cpData = text.data(using: cp936Encoding) {
            return cpData
        }
        if let gbData = text.data(using: gb18030Encoding) {
            return gbData
        }
        return utf8Data
    }

    static func decode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if isValidUTF8(data), let utf8Str = String(data: data, encoding: .utf8) {
            return utf8Str
        }
        if let gbStr = String(data: data, encoding: gb18030Encoding) {
            return gbStr
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Strict CP936/GB2312 decode (without opportunistic UTF-8 sniffing) matching `.NET Encoding.GetEncoding("GB2312")`
    /// in `HTEsport.Client.exe` `IniFile` (`0x5ed820` / `0x528d40`).
    static func decodeCP936(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if data.allSatisfy({ $0 < 0x80 }) {
            return String(decoding: data, as: UTF8.self)
        }
        if let cpStr = String(data: data, encoding: cp936Encoding) {
            return cpStr
        }
        if let gbStr = String(data: data, encoding: gb18030Encoding) {
            return gbStr
        }
        return decodeCP936LineTolerant(data) { chunk in
            String(data: chunk, encoding: cp936Encoding) ?? String(data: chunk, encoding: gb18030Encoding)
        }
    }
    #elseif canImport(Glibc)
    private static func transcodeIconv(_ input: Data, fromEncoding: String, toEncoding: String) -> Data? {
        guard !input.isEmpty else { return Data() }
        let cd: iconv_t? = toEncoding.withCString { toCStr in
            fromEncoding.withCString { fromCStr in
                iconv_open(toCStr, fromCStr)
            }
        }
        guard let cd = cd, cd != iconv_t(bitPattern: -1) else {
            return nil
        }
        defer { _ = iconv_close(cd) }

        var inBytes = [CChar](repeating: 0, count: input.count)
        for (idx, b) in input.enumerated() {
            inBytes[idx] = CChar(bitPattern: b)
        }
        let outCap = max(64, input.count * 4 + 16)
        var outBytes = [CChar](repeating: 0, count: outCap)

        let produced: Int? = inBytes.withUnsafeMutableBufferPointer { inBuf in
            outBytes.withUnsafeMutableBufferPointer { outBuf in
                var inPtr: UnsafeMutablePointer<CChar>? = inBuf.baseAddress
                var inLeft = inBuf.count
                var outPtr: UnsafeMutablePointer<CChar>? = outBuf.baseAddress
                var outLeft = outBuf.count
                let rc = iconv(cd, &inPtr, &inLeft, &outPtr, &outLeft)
                if rc == -1 || inLeft != 0 {
                    return nil
                }
                return outBuf.count - outLeft
            }
        }
        guard let count = produced else { return nil }
        var out = Data(capacity: count)
        for i in 0..<count {
            out.append(UInt8(bitPattern: outBytes[i]))
        }
        return out
    }

    static func encode(_ text: String) -> Data {
        guard !text.isEmpty else { return Data() }
        let utf8Data = Data(text.utf8)
        if utf8Data.allSatisfy({ $0 < 0x80 }) {
            return utf8Data
        }
        if let gb = transcodeIconv(utf8Data, fromEncoding: "UTF-8", toEncoding: "GB18030") {
            return gb
        }
        return utf8Data
    }

    static func encodeCP936(_ text: String) -> Data {
        guard !text.isEmpty else { return Data() }
        let utf8Data = Data(text.utf8)
        if utf8Data.allSatisfy({ $0 < 0x80 }) {
            return utf8Data
        }
        if let cp = transcodeIconv(utf8Data, fromEncoding: "UTF-8", toEncoding: "CP936") {
            return cp
        }
        if let gb = transcodeIconv(utf8Data, fromEncoding: "UTF-8", toEncoding: "GB18030") {
            return gb
        }
        return utf8Data
    }

    static func decode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if isValidUTF8(data), let utf8Str = String(data: data, encoding: .utf8) {
            return utf8Str
        }
        if let utf8Out = transcodeIconv(data, fromEncoding: "GB18030", toEncoding: "UTF-8"),
           let str = String(data: utf8Out, encoding: .utf8)
        {
            return str
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeCP936(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if data.allSatisfy({ $0 < 0x80 }) {
            return String(decoding: data, as: UTF8.self)
        }
        if let utf8Out = transcodeIconv(data, fromEncoding: "CP936", toEncoding: "UTF-8")
            ?? transcodeIconv(data, fromEncoding: "GB18030", toEncoding: "UTF-8"),
           let str = String(data: utf8Out, encoding: .utf8)
        {
            return str
        }
        return decodeCP936LineTolerant(data) { chunk in
            if let out = transcodeIconv(chunk, fromEncoding: "CP936", toEncoding: "UTF-8")
                ?? transcodeIconv(chunk, fromEncoding: "GB18030", toEncoding: "UTF-8")
            {
                return String(data: out, encoding: .utf8)
            }
            return nil
        }
    }
    #endif

    private static func decodeCP936LineTolerant(_ data: Data, decodeChunk: (Data) -> String?) -> String {
        let bytes = [UInt8](data)
        var result = ""
        result.reserveCapacity(bytes.count)
        var start = 0
        var idx = 0
        while idx <= bytes.count {
            if idx == bytes.count || bytes[idx] == 0x0A {
                let end = (idx < bytes.count) ? (idx + 1) : idx
                if end > start {
                    let slice = Data(bytes[start..<end])
                    if slice.allSatisfy({ $0 < 0x80 }) {
                        result.append(String(decoding: slice, as: UTF8.self))
                    } else if let decoded = decodeChunk(slice) {
                        result.append(decoded)
                    } else {
                        result.append(String(decoding: slice, as: UTF8.self))
                    }
                }
                start = end
            }
            idx += 1
        }
        return result
    }
}

// MARK: - 2. HP-Socket CTcpPackClient 4-Byte Little-Endian Pack Framing

enum RA2HTWireError: LocalizedError, Equatable {
    case emptyFrame
    case frameTooLarge(Int)
    case invalidHeaderFlags(UInt32)
    case malformedProtobuf(String)
    case malformedCompressedPayload(String)

    var errorDescription: String? {
        switch self {
        case .emptyFrame:
            return "HP-Socket frame payload must not be empty."
        case .frameTooLarge(let count):
            return "HP-Socket frame size \(count) exceeds the 262,144-byte maximum."
        case .invalidHeaderFlags(let raw):
            return String(format: "Unexpected HP-Socket header flag bits: 0x%08X.", raw)
        case .malformedProtobuf(let detail):
            return "Malformed Protobuf payload: \(detail)"
        case .malformedCompressedPayload(let detail):
            return "Malformed ZLIB/DEFLATE payload: \(detail)"
        }
    }
}

// MARK: - 2B. Pure-Swift RFC 1951 DEFLATE & RFC 1950 ZLIB Decompressor

enum RA2HTZlibDecompressor {
    private struct HuffmanTable {
        let maxBits: Int
        let mask: Int
        let entries: [UInt32] // (codeLen << 16) | symbol; 0 means invalid code
    }

    private static let codeLengthOrder: [Int] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    ]

    private static let lengthBases: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ]

    private static let lengthExtras: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ]

    private static let distBases: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ]

    private static let distExtras: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    ]

    private static let fixedLitLenTable: HuffmanTable = {
        var lengths = [Int](repeating: 0, count: 288)
        for i in 0...143 { lengths[i] = 8 }
        for i in 144...255 { lengths[i] = 9 }
        for i in 256...279 { lengths[i] = 7 }
        for i in 280...287 { lengths[i] = 8 }
        return try! buildHuffmanTable(lengths: lengths, maxAllowedBits: 9)
    }()

    private static let fixedDistTable: HuffmanTable = {
        let lengths = [Int](repeating: 5, count: 32)
        return try! buildHuffmanTable(lengths: lengths, maxAllowedBits: 5)
    }()

    static func isRFC1950ZlibHeader(_ data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let idx0 = data.startIndex
        let cmf = data[idx0]
        let flg = data[data.index(after: idx0)]
        let cm = cmf & 0x0F
        let cinfo = (cmf >> 4) & 0x0F
        guard cm == 8, cinfo <= 7 else { return false }
        return (((Int(cmf) << 8) | Int(flg)) % 31) == 0
    }

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        let mod: UInt32 = 65521
        var idx = 0
        let total = bytes.count
        while idx < total {
            let chunkEnd = min(idx + 5552, total)
            while idx < chunkEnd {
                s1 &+= UInt32(bytes[idx])
                s2 &+= s1
                idx += 1
            }
            s1 %= mod
            s2 %= mod
        }
        return (s2 << 16) | s1
    }

    static func adler32(_ data: Data) -> UInt32 {
        adler32([UInt8](data))
    }

    static func inflateZlib(_ data: Data, maxOutputBytes: Int = 64 * 1024 * 1024) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 6, isRFC1950ZlibHeader(data) else {
            throw RA2HTWireError.malformedCompressedPayload("Invalid RFC 1950 ZLIB header.")
        }
        let hasPresetDict = (bytes[1] & 0x20) != 0
        let deflateOffset = hasPresetDict ? 6 : 2
        guard deflateOffset + 4 <= bytes.count else {
            throw RA2HTWireError.malformedCompressedPayload("Truncated RFC 1950 ZLIB stream.")
        }

        let (inflatedBytes, nextByteOffset) = try inflateDeflateStream(
            bytes,
            startOffset: deflateOffset,
            endOffset: bytes.count - 4,
            maxOutputBytes: maxOutputBytes
        )
        guard nextByteOffset + 4 <= bytes.count else {
            throw RA2HTWireError.malformedCompressedPayload("Missing 4-byte RFC 1950 Adler-32 trailer.")
        }
        let expectedAdler = (UInt32(bytes[nextByteOffset]) << 24)
            | (UInt32(bytes[nextByteOffset + 1]) << 16)
            | (UInt32(bytes[nextByteOffset + 2]) << 8)
            | UInt32(bytes[nextByteOffset + 3])
        let actualAdler = adler32(inflatedBytes)
        guard actualAdler == expectedAdler else {
            throw RA2HTWireError.malformedCompressedPayload(
                String(format: "ZLIB Adler-32 mismatch (expected 0x%08X, got 0x%08X).", expectedAdler, actualAdler)
            )
        }
        return Data(inflatedBytes)
    }

    static func inflateRawDeflate(_ data: Data, maxOutputBytes: Int = 64 * 1024 * 1024) throws -> Data {
        let bytes = [UInt8](data)
        let (inflatedBytes, _) = try inflateDeflateStream(
            bytes,
            startOffset: 0,
            endOffset: bytes.count,
            maxOutputBytes: maxOutputBytes
        )
        return Data(inflatedBytes)
    }

    /// Inflates a 2-byte `0x78 0x9C` / `0x78 0xDA` ZLIB stream, falling back to raw DEFLATE after
    /// the 2-byte header when produced by `.NET DeflateStream` without a trailing 4-byte Adler-32.
    static func inflateZlibOrHeaderPrefixedDeflate(_ data: Data, maxOutputBytes: Int = 64 * 1024 * 1024) throws -> Data {
        if isRFC1950ZlibHeader(data), let strict = try? inflateZlib(data, maxOutputBytes: maxOutputBytes) {
            return strict
        }
        guard data.count >= 2 else {
            throw RA2HTWireError.malformedCompressedPayload("Truncated ZLIB/DEFLATE stream.")
        }
        let b0 = data[data.startIndex]
        let b1 = data[data.index(after: data.startIndex)]
        if b0 == 0x78 && (b1 == 0x9C || b1 == 0xDA || b1 == 0x01 || b1 == 0x5E) {
            return try inflateRawDeflate(Data(data.dropFirst(2)), maxOutputBytes: maxOutputBytes)
        }
        return try inflateRawDeflate(data, maxOutputBytes: maxOutputBytes)
    }

    /// Encodes `data` into a standards-compliant RFC 1950 ZLIB stream (`0x78 0x9C` + stored DEFLATE blocks + Adler-32).
    static func compressZlibStored(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var out = Data(capacity: bytes.count + (bytes.count / 65535 + 1) * 5 + 6)
        out.append(0x78)
        out.append(0x9C)

        if bytes.isEmpty {
            out.append(contentsOf: [0x01, 0x00, 0x00, 0xFF, 0xFF])
        } else {
            var pos = 0
            while pos < bytes.count {
                let chunkLen = min(65_535, bytes.count - pos)
                let isFinal: UInt8 = (pos + chunkLen >= bytes.count) ? 0x01 : 0x00
                let len16 = UInt16(chunkLen)
                let nlen16 = len16 ^ 0xFFFF
                out.append(isFinal)
                out.append(UInt8(len16 & 0xFF))
                out.append(UInt8((len16 >> 8) & 0xFF))
                out.append(UInt8(nlen16 & 0xFF))
                out.append(UInt8((nlen16 >> 8) & 0xFF))
                out.append(contentsOf: bytes[pos..<(pos + chunkLen)])
                pos += chunkLen
            }
        }

        let adler = adler32(bytes)
        out.append(UInt8((adler >> 24) & 0xFF))
        out.append(UInt8((adler >> 16) & 0xFF))
        out.append(UInt8((adler >> 8) & 0xFF))
        out.append(UInt8(adler & 0xFF))
        return out
    }

    private static func inflateDeflateStream(
        _ bytes: [UInt8],
        startOffset: Int,
        endOffset: Int,
        maxOutputBytes: Int
    ) throws -> ([UInt8], Int) {
        var bytePos = startOffset
        var bitBuf: UInt64 = 0
        var bitCount = 0
        var out: [UInt8] = []
        out.reserveCapacity(min(max(256, (endOffset - startOffset) * 3), 1_048_576))

        @inline(__always)
        func ensureBits(_ needed: Int) {
            while bitCount < needed && bytePos < endOffset {
                bitBuf |= UInt64(bytes[bytePos]) << UInt64(bitCount)
                bytePos += 1
                bitCount += 8
            }
        }

        @inline(__always)
        func readBits(_ count: Int) throws -> Int {
            if count == 0 { return 0 }
            ensureBits(count)
            guard bitCount >= count else {
                throw RA2HTWireError.malformedCompressedPayload("Unexpected end of DEFLATE bitstream.")
            }
            let mask = (UInt64(1) << UInt64(count)) - 1
            let val = Int(bitBuf & mask)
            bitBuf >>= UInt64(count)
            bitCount -= count
            return val
        }

        @inline(__always)
        func decodeSymbol(_ table: HuffmanTable) throws -> Int {
            ensureBits(table.maxBits)
            let entry = table.entries[Int(bitBuf) & table.mask]
            guard entry != 0 else {
                throw RA2HTWireError.malformedCompressedPayload("Invalid Huffman code in DEFLATE stream.")
            }
            let len = Int(entry >> 16)
            guard bitCount >= len else {
                throw RA2HTWireError.malformedCompressedPayload("Truncated Huffman code at end of DEFLATE stream.")
            }
            bitBuf >>= UInt64(len)
            bitCount -= len
            return Int(entry & 0xFFFF)
        }

        var isFinalBlock = false
        while !isFinalBlock {
            isFinalBlock = (try readBits(1)) != 0
            let btype = try readBits(2)

            switch btype {
            case 0:
                let discardBits = bitCount & 7
                if discardBits > 0 {
                    bitBuf >>= UInt64(discardBits)
                    bitCount -= discardBits
                }
                if bitCount > 0 {
                    bytePos -= (bitCount >> 3)
                    bitBuf = 0
                    bitCount = 0
                }
                guard bytePos + 4 <= endOffset else {
                    throw RA2HTWireError.malformedCompressedPayload("Truncated stored DEFLATE block header.")
                }
                let len = UInt16(bytes[bytePos]) | (UInt16(bytes[bytePos + 1]) << 8)
                let nlen = UInt16(bytes[bytePos + 2]) | (UInt16(bytes[bytePos + 3]) << 8)
                bytePos += 4
                guard len == (nlen ^ 0xFFFF) else {
                    throw RA2HTWireError.malformedCompressedPayload("Stored DEFLATE block LEN/NLEN mismatch.")
                }
                let blockLen = Int(len)
                guard bytePos + blockLen <= endOffset else {
                    throw RA2HTWireError.malformedCompressedPayload("Truncated stored DEFLATE block payload.")
                }
                guard out.count + blockLen <= maxOutputBytes else {
                    throw RA2HTWireError.malformedCompressedPayload("Inflated payload exceeds safety limit.")
                }
                if blockLen > 0 {
                    out.append(contentsOf: bytes[bytePos..<(bytePos + blockLen)])
                    bytePos += blockLen
                }

            case 1, 2:
                let litLenTable: HuffmanTable
                let distTable: HuffmanTable
                if btype == 1 {
                    litLenTable = fixedLitLenTable
                    distTable = fixedDistTable
                } else {
                    let hlit = (try readBits(5)) + 257
                    let hdist = (try readBits(5)) + 1
                    let hclen = (try readBits(4)) + 4
                    guard hlit <= 286, hdist <= 32 else {
                        throw RA2HTWireError.malformedCompressedPayload("Invalid dynamic Huffman HLIT/HDIST.")
                    }

                    var clLengths = [Int](repeating: 0, count: 19)
                    for i in 0..<hclen {
                        clLengths[codeLengthOrder[i]] = try readBits(3)
                    }
                    let clTable = try buildHuffmanTable(lengths: clLengths, maxAllowedBits: 7)

                    let totalCodes = hlit + hdist
                    var unpackedLengths: [Int] = []
                    unpackedLengths.reserveCapacity(totalCodes)

                    while unpackedLengths.count < totalCodes {
                        let sym = try decodeSymbol(clTable)
                        if sym <= 15 {
                            unpackedLengths.append(sym)
                        } else if sym == 16 {
                            guard let prev = unpackedLengths.last else {
                                throw RA2HTWireError.malformedCompressedPayload("Repeat code 16 with no previous length.")
                            }
                            let rep = (try readBits(2)) + 3
                            guard unpackedLengths.count + rep <= totalCodes else {
                                throw RA2HTWireError.malformedCompressedPayload("Code length repeat 16 overflows table.")
                            }
                            for _ in 0..<rep { unpackedLengths.append(prev) }
                        } else if sym == 17 {
                            let rep = (try readBits(3)) + 3
                            guard unpackedLengths.count + rep <= totalCodes else {
                                throw RA2HTWireError.malformedCompressedPayload("Code length repeat 17 overflows table.")
                            }
                            for _ in 0..<rep { unpackedLengths.append(0) }
                        } else if sym == 18 {
                            let rep = (try readBits(7)) + 11
                            guard unpackedLengths.count + rep <= totalCodes else {
                                throw RA2HTWireError.malformedCompressedPayload("Code length repeat 18 overflows table.")
                            }
                            for _ in 0..<rep { unpackedLengths.append(0) }
                        } else {
                            throw RA2HTWireError.malformedCompressedPayload("Invalid code-length symbol \(sym).")
                        }
                    }

                    let litLengths = Array(unpackedLengths[0..<hlit])
                    let dstLengths = Array(unpackedLengths[hlit..<totalCodes])
                    litLenTable = try buildHuffmanTable(lengths: litLengths, maxAllowedBits: 15)
                    distTable = try buildHuffmanTable(lengths: dstLengths, maxAllowedBits: 15)
                }

                while true {
                    let sym = try decodeSymbol(litLenTable)
                    if sym < 256 {
                        guard out.count + 1 <= maxOutputBytes else {
                            throw RA2HTWireError.malformedCompressedPayload("Inflated payload exceeds safety limit.")
                        }
                        out.append(UInt8(sym))
                    } else if sym == 256 {
                        break
                    } else if sym <= 285 {
                        let lenIdx = sym - 257
                        let matchLen = lengthBases[lenIdx] + (try readBits(lengthExtras[lenIdx]))
                        let distSym = try decodeSymbol(distTable)
                        guard distSym < 30 else {
                            throw RA2HTWireError.malformedCompressedPayload("Invalid DEFLATE distance symbol \(distSym).")
                        }
                        let distance = distBases[distSym] + (try readBits(distExtras[distSym]))
                        guard distance >= 1, distance <= out.count else {
                            throw RA2HTWireError.malformedCompressedPayload("DEFLATE distance \(distance) exceeds window (\(out.count)).")
                        }
                        guard out.count + matchLen <= maxOutputBytes else {
                            throw RA2HTWireError.malformedCompressedPayload("Inflated payload exceeds safety limit.")
                        }
                        var srcIdx = out.count - distance
                        for _ in 0..<matchLen {
                            out.append(out[srcIdx])
                            srcIdx += 1
                        }
                    } else {
                        throw RA2HTWireError.malformedCompressedPayload("Invalid DEFLATE literal/length symbol \(sym).")
                    }
                }

            default:
                throw RA2HTWireError.malformedCompressedPayload("Invalid DEFLATE block type 3.")
            }
        }

        let remBits = bitCount & 7
        if remBits > 0 {
            bitBuf >>= UInt64(remBits)
            bitCount -= remBits
        }
        let consumedEnd = bytePos - (bitCount >> 3)
        return (out, consumedEnd)
    }

    private static func buildHuffmanTable(lengths: [Int], maxAllowedBits: Int) throws -> HuffmanTable {
        var maxBits = 0
        var blCount = [Int](repeating: 0, count: maxAllowedBits + 1)
        for len in lengths {
            guard len >= 0 && len <= maxAllowedBits else {
                throw RA2HTWireError.malformedCompressedPayload("Huffman code length \(len) exceeds \(maxAllowedBits).")
            }
            if len > 0 {
                blCount[len] += 1
                if len > maxBits { maxBits = len }
            }
        }
        if maxBits == 0 {
            return HuffmanTable(maxBits: 1, mask: 1, entries: [0, 0])
        }

        var nextCode = [Int](repeating: 0, count: maxBits + 1)
        var code = 0
        for bits in 1...maxBits {
            code = (code + blCount[bits - 1]) << 1
            nextCode[bits] = code
        }
        guard code + blCount[maxBits] <= (1 << maxBits) else {
            throw RA2HTWireError.malformedCompressedPayload("Over-subscribed Huffman tree in DEFLATE block.")
        }

        let tableSize = 1 << maxBits
        var table = [UInt32](repeating: 0, count: tableSize)
        for (sym, len) in lengths.enumerated() where len > 0 {
            let canonical = nextCode[len]
            nextCode[len] += 1

            var reversed = 0
            var tmp = canonical
            for _ in 0..<len {
                reversed = (reversed << 1) | (tmp & 1)
                tmp >>= 1
            }

            let packed = UInt32((len << 16) | (sym & 0xFFFF))
            let step = 1 << len
            var slot = reversed
            while slot < tableSize {
                table[slot] = packed
                slot += step
            }
        }
        return HuffmanTable(maxBits: maxBits, mask: tableSize - 1, entries: table)
    }
}

// MARK: - 2C. Pure-Swift 7-Zip (.7z Copy / LZMA1 / LZMA2) Archive Extractor & RA2 Map INI Validator

enum RA2HTSevenZipExtractor {
    static let signatureMagic: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]

    static func isSevenZipArchive(_ data: Data) -> Bool {
        guard data.count >= 32 else { return false }
        let s = data.startIndex
        for i in 0..<6 where data[data.index(s, offsetBy: i)] != signatureMagic[i] {
            return false
        }
        return true
    }

    private final class LZMAState {
        var lc: Int = 3
        var lp: Int = 0
        var pb: Int = 2
        var state: Int = 0
        var rep0: Int = 0
        var rep1: Int = 0
        var rep2: Int = 0
        var rep3: Int = 0

        var isMatch = [UInt16](repeating: 1024, count: 12 * 16)
        var isRep = [UInt16](repeating: 1024, count: 12)
        var isRepG0 = [UInt16](repeating: 1024, count: 12)
        var isRepG1 = [UInt16](repeating: 1024, count: 12)
        var isRepG2 = [UInt16](repeating: 1024, count: 12)
        var isRep0Long = [UInt16](repeating: 1024, count: 12 * 16)
        var posSlot = [UInt16](repeating: 1024, count: 4 * 64)
        var posDecoders = [UInt16](repeating: 1024, count: 115)
        var align = [UInt16](repeating: 1024, count: 16)

        var lenChoice: UInt16 = 1024
        var lenChoice2: UInt16 = 1024
        var lenLow = [UInt16](repeating: 1024, count: 16 * 8)
        var lenMid = [UInt16](repeating: 1024, count: 16 * 8)
        var lenHigh = [UInt16](repeating: 1024, count: 256)

        var repLenChoice: UInt16 = 1024
        var repLenChoice2: UInt16 = 1024
        var repLenLow = [UInt16](repeating: 1024, count: 16 * 8)
        var repLenMid = [UInt16](repeating: 1024, count: 16 * 8)
        var repLenHigh = [UInt16](repeating: 1024, count: 256)

        var literal = [UInt16](repeating: 1024, count: 0x300 << 3)

        func setProps(_ propByte: UInt8) throws {
            guard propByte < 225 else {
                throw RA2HTWireError.malformedCompressedPayload("Invalid LZMA properties byte \(propByte).")
            }
            lc = Int(propByte % 9)
            let rem = Int(propByte / 9)
            lp = rem % 5
            pb = rem / 5
            let litCount = 0x300 << (lc + lp)
            if literal.count != litCount {
                literal = [UInt16](repeating: 1024, count: litCount)
            }
        }

        func resetStateAndProbs() {
            state = 0
            rep0 = 0
            rep1 = 0
            rep2 = 0
            rep3 = 0
            for i in 0..<isMatch.count { isMatch[i] = 1024 }
            for i in 0..<isRep.count { isRep[i] = 1024; isRepG0[i] = 1024; isRepG1[i] = 1024; isRepG2[i] = 1024 }
            for i in 0..<isRep0Long.count { isRep0Long[i] = 1024 }
            for i in 0..<posSlot.count { posSlot[i] = 1024 }
            for i in 0..<posDecoders.count { posDecoders[i] = 1024 }
            for i in 0..<align.count { align[i] = 1024 }
            lenChoice = 1024
            lenChoice2 = 1024
            repLenChoice = 1024
            repLenChoice2 = 1024
            for i in 0..<lenLow.count {
                lenLow[i] = 1024
                lenMid[i] = 1024
                repLenLow[i] = 1024
                repLenMid[i] = 1024
            }
            for i in 0..<256 {
                lenHigh[i] = 1024
                repLenHigh[i] = 1024
            }
            for i in 0..<literal.count {
                literal[i] = 1024
            }
        }
    }

    private static func decodeLZMAChunk(
        lz: LZMAState,
        src: [UInt8],
        srcStart: Int,
        srcEnd: Int,
        out: inout [UInt8],
        dictResetOffset: Int,
        targetOutCount: Int
    ) throws {
        guard srcStart + 5 <= srcEnd else {
            throw RA2HTWireError.malformedCompressedPayload("Truncated LZMA range coder header.")
        }
        var srcPos = srcStart + 5
        var range: UInt32 = 0xFFFF_FFFF
        var code: UInt32 = (UInt32(src[srcStart + 1]) << 24)
            | (UInt32(src[srcStart + 2]) << 16)
            | (UInt32(src[srcStart + 3]) << 8)
            | UInt32(src[srcStart + 4])

        @inline(__always)
        func normalize() {
            if range < 0x0100_0000 {
                range <<= 8
                let b: UInt8 = srcPos < srcEnd ? src[srcPos] : 0
                if srcPos < srcEnd { srcPos += 1 }
                code = (code << 8) | UInt32(b)
            }
        }

        @inline(__always)
        func decodeBit(_ probs: inout [UInt16], _ idx: Int) -> Int {
            normalize()
            let ttt = UInt32(probs[idx])
            let bound = (range >> 11) &* ttt
            if code < bound {
                range = bound
                probs[idx] = UInt16(ttt + ((2048 - ttt) >> 5))
                return 0
            } else {
                range &-= bound
                code &-= bound
                probs[idx] = UInt16(ttt - (ttt >> 5))
                return 1
            }
        }

        @inline(__always)
        func decodeSingleBit(_ prob: inout UInt16) -> Int {
            normalize()
            let ttt = UInt32(prob)
            let bound = (range >> 11) &* ttt
            if code < bound {
                range = bound
                prob = UInt16(ttt + ((2048 - ttt) >> 5))
                return 0
            } else {
                range &-= bound
                code &-= bound
                prob = UInt16(ttt - (ttt >> 5))
                return 1
            }
        }

        @inline(__always)
        func decodeTree(_ probs: inout [UInt16], baseOffset: Int, numBits: Int) -> Int {
            var m = 1
            for _ in 0..<numBits {
                m = (m << 1) | decodeBit(&probs, baseOffset + m)
            }
            return m - (1 << numBits)
        }

        @inline(__always)
        func decodeReverseTree(_ probs: inout [UInt16], baseOffset: Int, numBits: Int) -> Int {
            var m = 1
            var symbol = 0
            for i in 0..<numBits {
                let bit = decodeBit(&probs, baseOffset + m)
                m = (m << 1) | bit
                symbol |= (bit << i)
            }
            return symbol
        }

        @inline(__always)
        func decodeDirectBits(_ count: Int) -> Int {
            var res = 0
            for _ in 0..<count {
                normalize()
                range >>= 1
                code = code &- range
                let t = 0 &- (code >> 31)
                code = code &+ (range & t)
                res = (res << 1) | Int(1 &- (t & 1))
            }
            return res
        }

        @inline(__always)
        func decodeLength(isRepLen: Bool, posState: Int) -> Int {
            if isRepLen {
                if decodeSingleBit(&lz.repLenChoice) == 0 {
                    return 2 + decodeTree(&lz.repLenLow, baseOffset: posState << 3, numBits: 3)
                }
                if decodeSingleBit(&lz.repLenChoice2) == 0 {
                    return 10 + decodeTree(&lz.repLenMid, baseOffset: posState << 3, numBits: 3)
                }
                return 18 + decodeTree(&lz.repLenHigh, baseOffset: 0, numBits: 8)
            } else {
                if decodeSingleBit(&lz.lenChoice) == 0 {
                    return 2 + decodeTree(&lz.lenLow, baseOffset: posState << 3, numBits: 3)
                }
                if decodeSingleBit(&lz.lenChoice2) == 0 {
                    return 10 + decodeTree(&lz.lenMid, baseOffset: posState << 3, numBits: 3)
                }
                return 18 + decodeTree(&lz.lenHigh, baseOffset: 0, numBits: 8)
            }
        }

        let pbMask = (1 << lz.pb) - 1
        let lpMask = (1 << lz.lp) - 1

        while out.count < targetOutCount {
            let dictPos = out.count - dictResetOffset
            let posState = dictPos & pbMask
            let statePosIdx = (lz.state << 4) + posState

            if decodeBit(&lz.isMatch, statePosIdx) == 0 {
                let prevByte: Int = (dictPos > 0) ? Int(out[out.count - 1]) : 0
                let litState = ((dictPos & lpMask) << lz.lc) + (prevByte >> (8 - lz.lc))
                let litBase = 0x300 * litState
                var symbol = 1
                if lz.state >= 7 {
                    guard lz.rep0 < dictPos else {
                        throw RA2HTWireError.malformedCompressedPayload("LZMA literal match byte out of dictionary bounds.")
                    }
                    var matchByte = Int(out[out.count - lz.rep0 - 1])
                    repeat {
                        matchByte <<= 1
                        let matchBit = (matchByte >> 8) & 1
                        let bit = decodeBit(&lz.literal, litBase + ((1 + matchBit) << 8) + symbol)
                        symbol = (symbol << 1) | bit
                        if matchBit != bit {
                            break
                        }
                    } while symbol < 0x100
                }
                while symbol < 0x100 {
                    symbol = (symbol << 1) | decodeBit(&lz.literal, litBase + symbol)
                }
                out.append(UInt8(symbol & 0xFF))
                if lz.state < 4 {
                    lz.state = 0
                } else if lz.state < 10 {
                    lz.state -= 3
                } else {
                    lz.state -= 6
                }
            } else {
                var len: Int
                if decodeBit(&lz.isRep, lz.state) == 1 {
                    if decodeBit(&lz.isRepG0, lz.state) == 0 {
                        if decodeBit(&lz.isRep0Long, statePosIdx) == 0 {
                            guard dictPos > 0 && lz.rep0 < dictPos else {
                                throw RA2HTWireError.malformedCompressedPayload("LZMA short-rep distance out of bounds.")
                            }
                            out.append(out[out.count - lz.rep0 - 1])
                            lz.state = (lz.state < 7) ? 9 : 11
                            continue
                        }
                    } else {
                        let dist: Int
                        if decodeBit(&lz.isRepG1, lz.state) == 0 {
                            dist = lz.rep1
                        } else {
                            if decodeBit(&lz.isRepG2, lz.state) == 0 {
                                dist = lz.rep2
                            } else {
                                dist = lz.rep3
                                lz.rep3 = lz.rep2
                            }
                            lz.rep2 = lz.rep1
                        }
                        lz.rep1 = lz.rep0
                        lz.rep0 = dist
                    }
                    len = decodeLength(isRepLen: true, posState: posState)
                    lz.state = (lz.state < 7) ? 8 : 11
                } else {
                    lz.rep3 = lz.rep2
                    lz.rep2 = lz.rep1
                    lz.rep1 = lz.rep0
                    len = decodeLength(isRepLen: false, posState: posState)
                    lz.state = (lz.state < 7) ? 7 : 10

                    let lenToPos = min(len - 2, 3)
                    let slot = decodeTree(&lz.posSlot, baseOffset: lenToPos << 6, numBits: 6)
                    if slot >= 4 {
                        let numDirectBits = (slot >> 1) - 1
                        var dist = (2 | (slot & 1)) << numDirectBits
                        if slot < 14 {
                            dist += decodeReverseTree(
                                &lz.posDecoders,
                                baseOffset: dist - slot,
                                numBits: numDirectBits
                            )
                        } else {
                            let hi = decodeDirectBits(numDirectBits - 4)
                            let lo = decodeReverseTree(&lz.align, baseOffset: 0, numBits: 4)
                            dist += (hi << 4) + lo
                            if dist < 0 {
                                // End-of-stream marker (0xFFFFFFFF in 32-bit unsigned)
                                break
                            }
                        }
                        lz.rep0 = dist
                    } else {
                        lz.rep0 = slot
                    }
                }

                let curDictPos = out.count - dictResetOffset
                guard lz.rep0 >= 0 && lz.rep0 < curDictPos else {
                    throw RA2HTWireError.malformedCompressedPayload("LZMA match distance \(lz.rep0) exceeds dictionary \(curDictPos).")
                }
                let copyCount = min(len, targetOutCount - out.count)
                for _ in 0..<copyCount {
                    let b = out[out.count - lz.rep0 - 1]
                    out.append(b)
                }
            }
        }
    }

    static func decodeLZMA1(
        properties: [UInt8],
        compressed: [UInt8],
        startOffset: Int,
        packSize: Int,
        unpackSize: Int,
        maxOutputBytes: Int
    ) throws -> [UInt8] {
        guard !properties.isEmpty, unpackSize >= 0, unpackSize <= maxOutputBytes else {
            throw RA2HTWireError.malformedCompressedPayload("Invalid LZMA1 properties or unpack size.")
        }
        if unpackSize == 0 { return [] }
        guard startOffset >= 0, packSize >= 5, startOffset + packSize <= compressed.count else {
            throw RA2HTWireError.malformedCompressedPayload("Truncated LZMA1 packed stream.")
        }
        let lz = LZMAState()
        try lz.setProps(properties[0])
        lz.resetStateAndProbs()
        var out: [UInt8] = []
        out.reserveCapacity(unpackSize)
        try decodeLZMAChunk(
            lz: lz,
            src: compressed,
            srcStart: startOffset,
            srcEnd: startOffset + packSize,
            out: &out,
            dictResetOffset: 0,
            targetOutCount: unpackSize
        )
        guard out.count == unpackSize else {
            throw RA2HTWireError.malformedCompressedPayload("LZMA1 output length mismatch.")
        }
        return out
    }

    struct InnoRangeSliceSpec: Equatable {
        let key: String
        let offset: Int
        let length: Int
        let expectedCRC32: UInt32
    }

    static let innoZlbMagic: [UInt8] = [0x7A, 0x6C, 0x62, 0x1A] // "zlb\x1a"

    /// Streams an Inno Setup `"zlb\x1a"` + 5-byte LZMA1 header (`[propByte, dictSizeLE32]`) range payload
    /// using an L1-resident flat `UInt16` probability buffer and a bounded power-of-two ring buffer (`8 MiB` for `0x00800000`),
    /// copying only requested `[offset ..< offset + length]` slices and verifying every slice's `CRC32_IEEE`.
    static func extractInnoLZMA1RangeSlices(
        payload: Data,
        slices: [InnoRangeSliceSpec],
        maxStreamUnpackBytes: Int = 64 * 1024 * 1024
    ) throws -> [String: Data] {
        guard !slices.isEmpty else { return [:] }
        var targetOutCount = 0
        var minSliceOffset = Int.max
        for spec in slices {
            guard !spec.key.isEmpty,
                  spec.offset >= 0,
                  spec.length > 0,
                  spec.offset <= maxStreamUnpackBytes - spec.length
            else {
                throw RA2HTWireError.malformedCompressedPayload("Invalid Inno LZMA1 slice bounds for \(spec.key).")
            }
            let endPos = spec.offset + spec.length
            if endPos > targetOutCount { targetOutCount = endPos }
            if spec.offset < minSliceOffset { minSliceOffset = spec.offset }
        }
        guard payload.count >= 14 else {
            throw RA2HTWireError.malformedCompressedPayload("Truncated Inno zlb+LZMA1 HTTP 206 Range payload.")
        }

        return try payload.withUnsafeBytes { rawBuf -> [String: Data] in
            guard let srcBase = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw RA2HTWireError.malformedCompressedPayload("Empty Inno zlb+LZMA1 Range buffer.")
            }
            let srcCount = rawBuf.count
            guard srcBase[0] == innoZlbMagic[0],
                  srcBase[1] == innoZlbMagic[1],
                  srcBase[2] == innoZlbMagic[2],
                  srcBase[3] == innoZlbMagic[3]
            else {
                throw RA2HTWireError.malformedCompressedPayload("Missing Inno Setup zlb\\x1a magic header in Range payload.")
            }

            let propByte = srcBase[4]
            guard propByte < 225 else {
                throw RA2HTWireError.malformedCompressedPayload("Invalid LZMA1 properties byte \(propByte) in Inno stream.")
            }
            let lc = Int(propByte % 9)
            let remProp = Int(propByte / 9)
            let lp = remProp % 5
            let pb = remProp / 5

            let dictU32 = UInt32(srcBase[5])
                | (UInt32(srcBase[6]) << 8)
                | (UInt32(srcBase[7]) << 16)
                | (UInt32(srcBase[8]) << 24)
            let rawDictSize = max(4096, Int(dictU32))
            guard rawDictSize <= 32 * 1024 * 1024 else {
                throw RA2HTWireError.malformedCompressedPayload("Inno LZMA1 dictionary size \(rawDictSize) exceeds 32 MiB cap.")
            }

            var ringCap = 4096
            while ringCap < rawDictSize {
                ringCap <<= 1
            }
            let ringMask = ringCap - 1

            let isMatchOff = 0
            let isRepOff = 192
            let isRepG0Off = 204
            let isRepG1Off = 216
            let isRepG2Off = 228
            let isRep0LongOff = 240
            let posSlotOff = 432
            let posDecodersOff = 688
            let alignOff = 803
            let lenChoiceIdx = 819
            let lenChoice2Idx = 820
            let lenLowOff = 821
            let lenMidOff = 949
            let lenHighOff = 1077
            let repLenChoiceIdx = 1333
            let repLenChoice2Idx = 1334
            let repLenLowOff = 1335
            let repLenMidOff = 1463
            let repLenHighOff = 1591
            let literalOff = 1847
            let totalProbs = literalOff + (0x300 << (lc + lp))

            let probs = UnsafeMutablePointer<UInt16>.allocate(capacity: totalProbs)
            probs.initialize(repeating: 1024, count: totalProbs)
            let ring = UnsafeMutablePointer<UInt8>.allocate(capacity: ringCap)
            ring.initialize(repeating: 0, count: ringCap)

            let sliceCount = slices.count
            let sliceOffsets = UnsafeMutablePointer<Int>.allocate(capacity: sliceCount)
            let sliceLengths = UnsafeMutablePointer<Int>.allocate(capacity: sliceCount)
            let slicePtrs = UnsafeMutablePointer<UnsafeMutablePointer<UInt8>>.allocate(capacity: sliceCount)
            for i in 0..<sliceCount {
                sliceOffsets[i] = slices[i].offset
                sliceLengths[i] = slices[i].length
                let p = UnsafeMutablePointer<UInt8>.allocate(capacity: slices[i].length)
                p.initialize(repeating: 0, count: slices[i].length)
                slicePtrs[i] = p
            }

            defer {
                for i in 0..<sliceCount {
                    slicePtrs[i].deallocate()
                }
                slicePtrs.deallocate()
                sliceLengths.deallocate()
                sliceOffsets.deallocate()
                ring.deallocate()
                probs.deallocate()
            }

            var range: UInt32 = 0xFFFF_FFFF
            var code: UInt32 = (UInt32(srcBase[10]) << 24)
                | (UInt32(srcBase[11]) << 16)
                | (UInt32(srcBase[12]) << 8)
                | UInt32(srcBase[13])
            var srcPos = 14

            @inline(__always)
            func decodeBit(_ idx: Int) -> Int {
                if range < 0x0100_0000 {
                    range <<= 8
                    let b: UInt8 = srcPos < srcCount ? srcBase[srcPos] : 0
                    if srcPos < srcCount { srcPos += 1 }
                    code = (code << 8) | UInt32(b)
                }
                let ttt = UInt32(probs[idx])
                let bound = (range >> 11) &* ttt
                if code < bound {
                    range = bound
                    probs[idx] = UInt16(ttt + ((2048 - ttt) >> 5))
                    return 0
                } else {
                    range &-= bound
                    code &-= bound
                    probs[idx] = UInt16(ttt - (ttt >> 5))
                    return 1
                }
            }

            @inline(__always)
            func decodeTree(_ baseOffset: Int, _ numBits: Int) -> Int {
                var m = 1
                var rem = numBits
                while rem > 0 {
                    m = (m << 1) | decodeBit(baseOffset + m)
                    rem -= 1
                }
                return m - (1 << numBits)
            }

            @inline(__always)
            func decodeReverseTree(_ baseOffset: Int, _ numBits: Int) -> Int {
                var m = 1
                var symbol = 0
                var i = 0
                while i < numBits {
                    let bit = decodeBit(baseOffset + m)
                    m = (m << 1) | bit
                    symbol |= (bit << i)
                    i += 1
                }
                return symbol
            }

            @inline(__always)
            func decodeDirectBits(_ count: Int) -> Int {
                var res = 0
                var rem = count
                while rem > 0 {
                    if range < 0x0100_0000 {
                        range <<= 8
                        let b: UInt8 = srcPos < srcCount ? srcBase[srcPos] : 0
                        if srcPos < srcCount { srcPos += 1 }
                        code = (code << 8) | UInt32(b)
                    }
                    range >>= 1
                    code = code &- range
                    let t = 0 &- (code >> 31)
                    code = code &+ (range & t)
                    res = (res << 1) | Int(1 &- (t & 1))
                    rem -= 1
                }
                return res
            }

            @inline(__always)
            func decodeLength(isRepLen: Bool, posState: Int) -> Int {
                if isRepLen {
                    if decodeBit(repLenChoiceIdx) == 0 {
                        return 2 + decodeTree(repLenLowOff + (posState << 3), 3)
                    }
                    if decodeBit(repLenChoice2Idx) == 0 {
                        return 10 + decodeTree(repLenMidOff + (posState << 3), 3)
                    }
                    return 18 + decodeTree(repLenHighOff, 8)
                } else {
                    if decodeBit(lenChoiceIdx) == 0 {
                        return 2 + decodeTree(lenLowOff + (posState << 3), 3)
                    }
                    if decodeBit(lenChoice2Idx) == 0 {
                        return 10 + decodeTree(lenMidOff + (posState << 3), 3)
                    }
                    return 18 + decodeTree(lenHighOff, 8)
                }
            }

            let pbMask = (1 << pb) - 1
            let lpMask = (1 << lp) - 1
            let lcShift = 8 - lc
            var state = 0
            var rep0 = 0
            var rep1 = 0
            var rep2 = 0
            var rep3 = 0
            var totalOut = 0
            var ringPos = 0

            while totalOut < targetOutCount {
                let posState = totalOut & pbMask
                let statePosIdx = (state << 4) + posState

                if decodeBit(isMatchOff + statePosIdx) == 0 {
                    let prevByte: Int = (totalOut > 0) ? Int(ring[(ringPos - 1) & ringMask]) : 0
                    let litState = ((totalOut & lpMask) << lc) + (prevByte >> lcShift)
                    let litBase = literalOff + (0x300 * litState)
                    var symbol = 1
                    if state >= 7 {
                        let availDict = totalOut < rawDictSize ? totalOut : rawDictSize
                        guard rep0 < availDict else {
                            throw RA2HTWireError.malformedCompressedPayload("Inno LZMA1 literal match distance out of bounds.")
                        }
                        var matchByte = Int(ring[(ringPos - rep0 - 1) & ringMask])
                        repeat {
                            matchByte <<= 1
                            let matchBit = (matchByte >> 8) & 1
                            let bit = decodeBit(litBase + ((1 + matchBit) << 8) + symbol)
                            symbol = (symbol << 1) | bit
                            if matchBit != bit {
                                break
                            }
                        } while symbol < 0x100
                    }
                    while symbol < 0x100 {
                        symbol = (symbol << 1) | decodeBit(litBase + symbol)
                    }
                    let outByte = UInt8(truncatingIfNeeded: symbol)
                    ring[ringPos] = outByte
                    if totalOut >= minSliceOffset {
                        var sIdx = 0
                        while sIdx < sliceCount {
                            let rel = totalOut - sliceOffsets[sIdx]
                            if rel >= 0 && rel < sliceLengths[sIdx] {
                                slicePtrs[sIdx][rel] = outByte
                            }
                            sIdx += 1
                        }
                    }
                    ringPos = (ringPos + 1) & ringMask
                    totalOut += 1
                    if state < 4 {
                        state = 0
                    } else if state < 10 {
                        state -= 3
                    } else {
                        state -= 6
                    }
                } else {
                    var len: Int
                    if decodeBit(isRepOff + state) == 1 {
                        if decodeBit(isRepG0Off + state) == 0 {
                            if decodeBit(isRep0LongOff + statePosIdx) == 0 {
                                let availDict = totalOut < rawDictSize ? totalOut : rawDictSize
                                guard availDict > 0 && rep0 < availDict else {
                                    throw RA2HTWireError.malformedCompressedPayload("Inno LZMA1 short-rep distance out of bounds.")
                                }
                                let outByte = ring[(ringPos - rep0 - 1) & ringMask]
                                ring[ringPos] = outByte
                                if totalOut >= minSliceOffset {
                                    var sIdx = 0
                                    while sIdx < sliceCount {
                                        let rel = totalOut - sliceOffsets[sIdx]
                                        if rel >= 0 && rel < sliceLengths[sIdx] {
                                            slicePtrs[sIdx][rel] = outByte
                                        }
                                        sIdx += 1
                                    }
                                }
                                ringPos = (ringPos + 1) & ringMask
                                totalOut += 1
                                state = (state < 7) ? 9 : 11
                                continue
                            }
                        } else {
                            let dist: Int
                            if decodeBit(isRepG1Off + state) == 0 {
                                dist = rep1
                            } else {
                                if decodeBit(isRepG2Off + state) == 0 {
                                    dist = rep2
                                } else {
                                    dist = rep3
                                    rep3 = rep2
                                }
                                rep2 = rep1
                            }
                            rep1 = rep0
                            rep0 = dist
                        }
                        len = decodeLength(isRepLen: true, posState: posState)
                        state = (state < 7) ? 8 : 11
                    } else {
                        rep3 = rep2
                        rep2 = rep1
                        rep1 = rep0
                        len = decodeLength(isRepLen: false, posState: posState)
                        state = (state < 7) ? 7 : 10

                        let lenToPos = (len - 2) < 3 ? (len - 2) : 3
                        let slot = decodeTree(posSlotOff + (lenToPos << 6), 6)
                        if slot >= 4 {
                            let numDirectBits = (slot >> 1) - 1
                            var dist = (2 | (slot & 1)) << numDirectBits
                            if slot < 14 {
                                dist += decodeReverseTree(posDecodersOff + dist - slot, numDirectBits)
                            } else {
                                let hi = decodeDirectBits(numDirectBits - 4)
                                let lo = decodeReverseTree(alignOff, 4)
                                dist += (hi << 4) + lo
                                if UInt32(truncatingIfNeeded: dist) == 0xFFFF_FFFF {
                                    break
                                }
                            }
                            rep0 = dist
                        } else {
                            rep0 = slot
                        }
                    }

                    let availDict = totalOut < rawDictSize ? totalOut : rawDictSize
                    guard rep0 >= 0 && rep0 < availDict else {
                        throw RA2HTWireError.malformedCompressedPayload("Inno LZMA1 match distance \(rep0) exceeds dictionary \(availDict).")
                    }
                    let remTarget = targetOutCount - totalOut
                    let copyCount = len < remTarget ? len : remTarget
                    let dist1 = rep0 + 1

                    if totalOut + copyCount <= minSliceOffset {
                        var rem = copyCount
                        while rem > 0 {
                            let b = ring[(ringPos - dist1) & ringMask]
                            ring[ringPos] = b
                            ringPos = (ringPos + 1) & ringMask
                            rem -= 1
                        }
                        totalOut += copyCount
                    } else {
                        var rem = copyCount
                        while rem > 0 {
                            let b = ring[(ringPos - dist1) & ringMask]
                            ring[ringPos] = b
                            if totalOut >= minSliceOffset {
                                var sIdx = 0
                                while sIdx < sliceCount {
                                    let rel = totalOut - sliceOffsets[sIdx]
                                    if rel >= 0 && rel < sliceLengths[sIdx] {
                                        slicePtrs[sIdx][rel] = b
                                    }
                                    sIdx += 1
                                }
                            }
                            ringPos = (ringPos + 1) & ringMask
                            totalOut += 1
                            rem -= 1
                        }
                    }
                }
            }

            guard totalOut == targetOutCount else {
                throw RA2HTWireError.malformedCompressedPayload(
                    "Inno LZMA1 stream ended prematurely at \(totalOut) bytes (expected \(targetOutCount))."
                )
            }

            var extracted: [String: Data] = [:]
            for i in 0..<sliceCount {
                let spec = slices[i]
                let data = Data(bytes: slicePtrs[i], count: spec.length)
                let actualCRC = RA2HTCrypto.crc32(data)
                guard actualCRC == spec.expectedCRC32 else {
                    throw RA2HTWireError.malformedCompressedPayload(
                        String(
                            format: "CRC32_IEEE mismatch for extracted map %@ (0x%08x != expected 0x%08x).",
                            spec.key,
                            actualCRC,
                            spec.expectedCRC32
                        )
                    )
                }
                extracted[spec.key] = data
            }
            return extracted
        }
    }

    static func decodeLZMA2(
        properties: [UInt8],
        compressed: [UInt8],
        startOffset: Int,
        packSize: Int,
        unpackSize: Int,
        maxOutputBytes: Int
    ) throws -> [UInt8] {
        guard unpackSize >= 0, unpackSize <= maxOutputBytes else {
            throw RA2HTWireError.malformedCompressedPayload("LZMA2 unpack size exceeds safety limit.")
        }
        if unpackSize == 0 { return [] }
        if !properties.isEmpty && (properties[0] & 0x3F) > 40 {
            throw RA2HTWireError.malformedCompressedPayload("Invalid LZMA2 dictionary property.")
        }
        guard startOffset >= 0, packSize >= 1, startOffset + packSize <= compressed.count else {
            throw RA2HTWireError.malformedCompressedPayload("Truncated LZMA2 packed stream.")
        }

        let lz = LZMAState()
        var hasProps = false
        var dictResetOffset = 0
        var out: [UInt8] = []
        out.reserveCapacity(unpackSize)

        var pos = startOffset
        let end = startOffset + packSize
        while pos < end && out.count < unpackSize {
            let ctrl = compressed[pos]
            pos += 1
            if ctrl == 0x00 {
                break
            } else if ctrl == 0x01 || ctrl == 0x02 {
                guard pos + 2 <= end else {
                    throw RA2HTWireError.malformedCompressedPayload("Truncated LZMA2 uncompressed chunk header.")
                }
                if ctrl == 0x01 {
                    dictResetOffset = out.count
                }
                let chunkLen = ((Int(compressed[pos]) << 8) | Int(compressed[pos + 1])) + 1
                pos += 2
                guard pos + chunkLen <= end, out.count + chunkLen <= maxOutputBytes else {
                    throw RA2HTWireError.malformedCompressedPayload("Truncated LZMA2 uncompressed chunk payload.")
                }
                let copyLen = min(chunkLen, unpackSize - out.count)
                out.append(contentsOf: compressed[pos..<(pos + copyLen)])
                pos += chunkLen
            } else if ctrl >= 0x80 {
                guard pos + 4 <= end else {
                    throw RA2HTWireError.malformedCompressedPayload("Truncated LZMA2 compressed chunk header.")
                }
                let resetMode = (ctrl >> 5) & 0x03
                let unpChunk = (((Int(ctrl) & 0x1F) << 16) | (Int(compressed[pos]) << 8) | Int(compressed[pos + 1])) + 1
                let packChunk = ((Int(compressed[pos + 2]) << 8) | Int(compressed[pos + 3])) + 1
                pos += 4

                if resetMode >= 2 {
                    guard pos < end else {
                        throw RA2HTWireError.malformedCompressedPayload("Missing LZMA2 properties byte.")
                    }
                    let propByte = compressed[pos]
                    pos += 1
                    try lz.setProps(propByte)
                    hasProps = true
                }
                guard hasProps else {
                    throw RA2HTWireError.malformedCompressedPayload("LZMA2 chunk encountered before properties initialization.")
                }
                if resetMode == 3 {
                    dictResetOffset = out.count
                }
                if resetMode >= 1 {
                    lz.resetStateAndProbs()
                }
                guard pos + packChunk <= end, out.count + unpChunk <= maxOutputBytes else {
                    throw RA2HTWireError.malformedCompressedPayload("LZMA2 compressed chunk overflows bounds.")
                }
                let targetCount = min(unpackSize, out.count + unpChunk)
                try decodeLZMAChunk(
                    lz: lz,
                    src: compressed,
                    srcStart: pos,
                    srcEnd: pos + packChunk,
                    out: &out,
                    dictResetOffset: dictResetOffset,
                    targetOutCount: targetCount
                )
                pos += packChunk
            } else {
                throw RA2HTWireError.malformedCompressedPayload(String(format: "Unsupported LZMA2 control byte 0x%02X.", ctrl))
            }
        }

        guard out.count == unpackSize else {
            throw RA2HTWireError.malformedCompressedPayload("LZMA2 output size \(out.count) != expected \(unpackSize).")
        }
        return out
    }

    private struct ByteCursor {
        let bytes: [UInt8]
        var pos: Int
        let end: Int

        mutating func readByte() throws -> UInt8 {
            guard pos < end else {
                throw RA2HTWireError.malformedCompressedPayload("Unexpected end of 7z header.")
            }
            let b = bytes[pos]
            pos += 1
            return b
        }

        mutating func readBytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, pos + count <= end else {
                throw RA2HTWireError.malformedCompressedPayload("Truncated byte slice in 7z header.")
            }
            let slice = Array(bytes[pos..<(pos + count)])
            pos += count
            return slice
        }

        mutating func readUInt32LE() throws -> UInt32 {
            guard pos + 4 <= end else {
                throw RA2HTWireError.malformedCompressedPayload("Truncated UInt32 in 7z header.")
            }
            let v = UInt32(bytes[pos])
                | (UInt32(bytes[pos + 1]) << 8)
                | (UInt32(bytes[pos + 2]) << 16)
                | (UInt32(bytes[pos + 3]) << 24)
            pos += 4
            return v
        }

        mutating func read7zUInt64() throws -> UInt64 {
            let first = try readByte()
            var mask: UInt8 = 0x80
            var value: UInt64 = 0
            for i in 0..<8 {
                if (first & mask) == 0 {
                    let highPart = UInt64(first & (mask - 1))
                    return value | (highPart << UInt64(i * 8))
                }
                let nextB = try readByte()
                value |= UInt64(nextB) << UInt64(i * 8)
                mask >>= 1
            }
            return value
        }

        mutating func readBoolVector(count: Int, allDefinedFlag: Bool) throws -> [Bool] {
            guard count >= 0 else { return [] }
            if allDefinedFlag {
                let allDef = try readByte()
                if allDef != 0 {
                    return [Bool](repeating: true, count: count)
                }
            }
            var result = [Bool](repeating: false, count: count)
            var mask: UInt8 = 0
            var cur: UInt8 = 0
            for i in 0..<count {
                if mask == 0 {
                    cur = try readByte()
                    mask = 0x80
                }
                result[i] = (cur & mask) != 0
                mask >>= 1
            }
            return result
        }
    }

    private struct FolderSpec {
        var methodId: [UInt8]
        var properties: [UInt8]
        var unpackSize: Int
        var unpackCRC: UInt32?
    }

    private struct StreamsSpec {
        var packPos: Int
        var packSizes: [Int]
        var folders: [FolderSpec]
        var substreamSizesPerFolder: [[Int]]
        var substreamCRCs: [UInt32?]
    }

    private static func parseStreamsInfo(_ cur: inout ByteCursor, maxOutputBytes: Int) throws -> StreamsSpec {
        var packPos = 0
        var packSizes: [Int] = []
        var folders: [FolderSpec] = []
        var substreamSizes: [[Int]] = []
        var substreamCRCs: [UInt32?] = []

        while true {
            let nid = try cur.readByte()
            if nid == 0x00 { // kEnd
                break
            } else if nid == 0x06 { // kPackInfo
                packPos = Int(try cur.read7zUInt64())
                let numPackStreams = Int(try cur.read7zUInt64())
                while true {
                    let pid = try cur.readByte()
                    if pid == 0x00 {
                        break
                    } else if pid == 0x09 { // kSize
                        packSizes.removeAll(keepingCapacity: true)
                        for _ in 0..<numPackStreams {
                            packSizes.append(Int(try cur.read7zUInt64()))
                        }
                    } else if pid == 0x0A { // kCRC
                        let defined = try cur.readBoolVector(count: numPackStreams, allDefinedFlag: true)
                        for d in defined where d { _ = try cur.readUInt32LE() }
                    } else {
                        let skipLen = Int(try cur.read7zUInt64())
                        _ = try cur.readBytes(skipLen)
                    }
                }
            } else if nid == 0x07 { // kUnpackInfo
                let fid = try cur.readByte()
                guard fid == 0x0B else { // kFolder
                    throw RA2HTWireError.malformedCompressedPayload("Expected kFolder in 7z UnpackInfo.")
                }
                let numFolders = Int(try cur.read7zUInt64())
                let external = try cur.readByte()
                guard external == 0 else {
                    throw RA2HTWireError.malformedCompressedPayload("Unsupported external folder table in 7z.")
                }

                struct TempFolder {
                    var methods: [([UInt8], [UInt8])]
                    var totalOutStreams: Int
                    var mainOutIdx: Int
                }
                var tempFolders: [TempFolder] = []
                tempFolders.reserveCapacity(numFolders)

                for _ in 0..<numFolders {
                    let numCoders = Int(try cur.read7zUInt64())
                    var methods: [([UInt8], [UInt8])] = []
                    var totalIn = 0
                    var totalOut = 0
                    for _ in 0..<numCoders {
                        let mainByte = try cur.readByte()
                        let idSize = Int(mainByte & 0x0F)
                        let isComplex = (mainByte & 0x10) != 0
                        let hasAttrs = (mainByte & 0x20) != 0
                        let methodId = try cur.readBytes(idSize)
                        if isComplex {
                            totalIn += Int(try cur.read7zUInt64())
                            totalOut += Int(try cur.read7zUInt64())
                        } else {
                            totalIn += 1
                            totalOut += 1
                        }
                        var props: [UInt8] = []
                        if hasAttrs {
                            let propLen = Int(try cur.read7zUInt64())
                            props = try cur.readBytes(propLen)
                        }
                        methods.append((methodId, props))
                    }
                    let numBindPairs = max(0, totalOut - 1)
                    var boundOutIndices = Set<Int>()
                    for _ in 0..<numBindPairs {
                        _ = try cur.read7zUInt64()
                        boundOutIndices.insert(Int(try cur.read7zUInt64()))
                    }
                    let numPacked = totalIn - numBindPairs
                    if numPacked > 1 {
                        for _ in 0..<numPacked { _ = try cur.read7zUInt64() }
                    }
                    guard methods.count == 1 else {
                        throw RA2HTWireError.malformedCompressedPayload("Unsupported multi-coder filter chain in 7z archive.")
                    }
                    let mainOut = (0..<totalOut).first(where: { !boundOutIndices.contains($0) }) ?? 0
                    tempFolders.append(TempFolder(methods: methods, totalOutStreams: totalOut, mainOutIdx: mainOut))
                }

                var folderUnpackSizes = [Int](repeating: 0, count: numFolders)
                var folderCRCs = [UInt32?](repeating: nil, count: numFolders)
                while true {
                    let uid = try cur.readByte()
                    if uid == 0x00 {
                        break
                    } else if uid == 0x0C { // kCodersUnpackSize
                        for (fIdx, tf) in tempFolders.enumerated() {
                            for outIdx in 0..<tf.totalOutStreams {
                                let sz = Int(try cur.read7zUInt64())
                                if outIdx == tf.mainOutIdx {
                                    guard sz >= 0 && sz <= maxOutputBytes else {
                                        throw RA2HTWireError.malformedCompressedPayload("7z folder unpack size exceeds safety limit.")
                                    }
                                    folderUnpackSizes[fIdx] = sz
                                }
                            }
                        }
                    } else if uid == 0x0A { // kCRC
                        let defined = try cur.readBoolVector(count: numFolders, allDefinedFlag: true)
                        for (fIdx, d) in defined.enumerated() where d {
                            folderCRCs[fIdx] = try cur.readUInt32LE()
                        }
                    } else {
                        let skipLen = Int(try cur.read7zUInt64())
                        _ = try cur.readBytes(skipLen)
                    }
                }

                folders = (0..<numFolders).map { idx in
                    FolderSpec(
                        methodId: tempFolders[idx].methods[0].0,
                        properties: tempFolders[idx].methods[0].1,
                        unpackSize: folderUnpackSizes[idx],
                        unpackCRC: folderCRCs[idx]
                    )
                }
            } else if nid == 0x08 { // kSubStreamsInfo
                var numUnpackStreams = [Int](repeating: 1, count: folders.count)
                var explicitSubSizes: [[Int]] = []
                while true {
                    let sid = try cur.readByte()
                    if sid == 0x00 {
                        break
                    } else if sid == 0x0D { // kNumUnpackStream
                        for fIdx in 0..<folders.count {
                            numUnpackStreams[fIdx] = Int(try cur.read7zUInt64())
                        }
                    } else if sid == 0x09 { // kSize
                        explicitSubSizes.removeAll(keepingCapacity: true)
                        for (fIdx, count) in numUnpackStreams.enumerated() {
                            if count == 0 {
                                explicitSubSizes.append([])
                            } else {
                                var sizes: [Int] = []
                                var sum = 0
                                for _ in 0..<(count - 1) {
                                    let s = Int(try cur.read7zUInt64())
                                    sizes.append(s)
                                    sum += s
                                }
                                let rem = max(0, folders[fIdx].unpackSize - sum)
                                sizes.append(rem)
                                explicitSubSizes.append(sizes)
                            }
                        }
                    } else if sid == 0x0A { // kCRC
                        var unknownCRCCount = 0
                        for (fIdx, count) in numUnpackStreams.enumerated() {
                            if count != 1 || folders[fIdx].unpackCRC == nil {
                                unknownCRCCount += count
                            }
                        }
                        let defined = try cur.readBoolVector(count: unknownCRCCount, allDefinedFlag: true)
                        var parsedCRCs: [UInt32?] = []
                        for d in defined {
                            parsedCRCs.append(d ? (try cur.readUInt32LE()) : nil)
                        }
                        var pIdx = 0
                        substreamCRCs.removeAll(keepingCapacity: true)
                        for (fIdx, count) in numUnpackStreams.enumerated() {
                            if count == 1, let fCRC = folders[fIdx].unpackCRC {
                                substreamCRCs.append(fCRC)
                            } else {
                                for _ in 0..<count {
                                    substreamCRCs.append(pIdx < parsedCRCs.count ? parsedCRCs[pIdx] : nil)
                                    pIdx += 1
                                }
                            }
                        }
                    } else {
                        let skipLen = Int(try cur.read7zUInt64())
                        _ = try cur.readBytes(skipLen)
                    }
                }
                if !explicitSubSizes.isEmpty {
                    substreamSizes = explicitSubSizes
                } else {
                    substreamSizes = (0..<folders.count).map { fIdx in
                        let c = numUnpackStreams[fIdx]
                        return c == 1 ? [folders[fIdx].unpackSize] : [Int](repeating: 0, count: c)
                    }
                }
            } else {
                let skipLen = Int(try cur.read7zUInt64())
                _ = try cur.readBytes(skipLen)
            }
        }

        if substreamSizes.isEmpty {
            substreamSizes = folders.map { [$0.unpackSize] }
        }
        if substreamCRCs.isEmpty {
            for (fIdx, subs) in substreamSizes.enumerated() {
                if subs.count == 1 {
                    substreamCRCs.append(folders[fIdx].unpackCRC)
                } else {
                    substreamCRCs.append(contentsOf: repeatElement(nil, count: subs.count))
                }
            }
        }

        return StreamsSpec(
            packPos: packPos,
            packSizes: packSizes,
            folders: folders,
            substreamSizesPerFolder: substreamSizes,
            substreamCRCs: substreamCRCs
        )
    }

    private static func unpackFolders(
        archiveBytes: [UInt8],
        streams: StreamsSpec,
        maxTotalOutputBytes: Int
    ) throws -> [[UInt8]] {
        var unpackedFolders: [[UInt8]] = []
        unpackedFolders.reserveCapacity(streams.folders.count)
        var currentPackOffset = 32 + streams.packPos
        var totalOut = 0

        for (fIdx, folder) in streams.folders.enumerated() {
            guard fIdx < streams.packSizes.count else {
                throw RA2HTWireError.malformedCompressedPayload("Missing packed stream size for 7z folder \(fIdx).")
            }
            let packSize = streams.packSizes[fIdx]
            guard currentPackOffset >= 32, packSize >= 0, currentPackOffset + packSize <= archiveBytes.count else {
                throw RA2HTWireError.malformedCompressedPayload("7z packed stream out of bounds.")
            }
            totalOut += folder.unpackSize
            guard totalOut <= maxTotalOutputBytes else {
                throw RA2HTWireError.malformedCompressedPayload("7z total unpacked output exceeds safety limit.")
            }

            let folderBytes: [UInt8]
            if folder.methodId == [0x00] { // Copy
                guard packSize >= folder.unpackSize else {
                    throw RA2HTWireError.malformedCompressedPayload("Truncated 7z Copy stream.")
                }
                folderBytes = Array(archiveBytes[currentPackOffset..<(currentPackOffset + folder.unpackSize)])
            } else if folder.methodId == [0x03, 0x01, 0x01] { // LZMA1
                folderBytes = try decodeLZMA1(
                    properties: folder.properties,
                    compressed: archiveBytes,
                    startOffset: currentPackOffset,
                    packSize: packSize,
                    unpackSize: folder.unpackSize,
                    maxOutputBytes: maxTotalOutputBytes
                )
            } else if folder.methodId == [0x21] { // LZMA2
                folderBytes = try decodeLZMA2(
                    properties: folder.properties,
                    compressed: archiveBytes,
                    startOffset: currentPackOffset,
                    packSize: packSize,
                    unpackSize: folder.unpackSize,
                    maxOutputBytes: maxTotalOutputBytes
                )
            } else {
                let hexMethod = RA2HTCrypto.hexString(Data(folder.methodId))
                throw RA2HTWireError.malformedCompressedPayload("Unsupported 7z codec 0x\(hexMethod).")
            }

            if let expectedCRC = folder.unpackCRC {
                let actualCRC = RA2HTCrypto.crc32(folderBytes)
                guard actualCRC == expectedCRC else {
                    throw RA2HTWireError.malformedCompressedPayload("7z folder CRC-32 mismatch.")
                }
            }
            unpackedFolders.append(folderBytes)
            currentPackOffset += packSize
        }
        return unpackedFolders
    }

    static func extractEntries(_ data: Data, maxTotalOutputBytes: Int = 64 * 1024 * 1024) throws -> [String: Data] {
        guard isSevenZipArchive(data) else {
            throw RA2HTWireError.malformedCompressedPayload("Not a valid 7-Zip archive.")
        }
        let bytes = [UInt8](data)

        func u32LE(_ off: Int) -> UInt32 {
            UInt32(bytes[off])
                | (UInt32(bytes[off + 1]) << 8)
                | (UInt32(bytes[off + 2]) << 16)
                | (UInt32(bytes[off + 3]) << 24)
        }
        func u64LE(_ off: Int) -> UInt64 {
            UInt64(u32LE(off)) | (UInt64(u32LE(off + 4)) << 32)
        }

        let startHeaderCRC = u32LE(8)
        guard RA2HTCrypto.crc32(bytes, offset: 12, count: 20) == startHeaderCRC else {
            throw RA2HTWireError.malformedCompressedPayload("7z StartHeader CRC-32 mismatch.")
        }
        let nextHeaderOffset = Int(u64LE(12))
        let nextHeaderSize = Int(u64LE(20))
        let nextHeaderCRC = u32LE(28)
        let absNextHeader = 32 + nextHeaderOffset
        guard nextHeaderOffset >= 0, nextHeaderSize > 0, absNextHeader + nextHeaderSize <= bytes.count else {
            throw RA2HTWireError.malformedCompressedPayload("7z NextHeader out of bounds.")
        }
        guard RA2HTCrypto.crc32(bytes, offset: absNextHeader, count: nextHeaderSize) == nextHeaderCRC else {
            throw RA2HTWireError.malformedCompressedPayload("7z NextHeader CRC-32 mismatch.")
        }

        var headerBytes = Array(bytes[absNextHeader..<(absNextHeader + nextHeaderSize)])
        var cur = ByteCursor(bytes: headerBytes, pos: 0, end: headerBytes.count)
        var topId = try cur.readByte()

        if topId == 0x17 { // kEncodedHeader
            let encStreams = try parseStreamsInfo(&cur, maxOutputBytes: 16 * 1024 * 1024)
            let decFolders = try unpackFolders(
                archiveBytes: bytes,
                streams: encStreams,
                maxTotalOutputBytes: 16 * 1024 * 1024
            )
            guard let firstFolder = decFolders.first else {
                throw RA2HTWireError.malformedCompressedPayload("Empty 7z kEncodedHeader.")
            }
            headerBytes = firstFolder
            cur = ByteCursor(bytes: headerBytes, pos: 0, end: headerBytes.count)
            topId = try cur.readByte()
        }

        guard topId == 0x01 else { // kHeader
            throw RA2HTWireError.malformedCompressedPayload(String(format: "Unexpected 7z root header ID 0x%02X.", topId))
        }

        var mainStreams: StreamsSpec?
        var fileNames: [String] = []
        var isEmptyStream: [Bool] = []
        var isEmptyFileByEmptyIdx: [Bool] = []
        var numFiles = 0

        while true {
            let hid = try cur.readByte()
            if hid == 0x00 { // kEnd
                break
            } else if hid == 0x04 { // kMainStreamsInfo
                mainStreams = try parseStreamsInfo(&cur, maxOutputBytes: maxTotalOutputBytes)
            } else if hid == 0x05 { // kFilesInfo
                numFiles = Int(try cur.read7zUInt64())
                isEmptyStream = [Bool](repeating: false, count: numFiles)
                while true {
                    let propType = try cur.readByte()
                    if propType == 0x00 {
                        break
                    }
                    let propSize = Int(try cur.read7zUInt64())
                    let propBytes = try cur.readBytes(propSize)
                    var pCur = ByteCursor(bytes: propBytes, pos: 0, end: propBytes.count)
                    if propType == 0x0E { // kEmptyStream
                        isEmptyStream = try pCur.readBoolVector(count: numFiles, allDefinedFlag: false)
                    } else if propType == 0x0F { // kEmptyFile
                        let emptyCount = isEmptyStream.filter { $0 }.count
                        isEmptyFileByEmptyIdx = try pCur.readBoolVector(count: emptyCount, allDefinedFlag: false)
                    } else if propType == 0x11 { // kName
                        let ext = try pCur.readByte()
                        guard ext == 0 else { continue }
                        fileNames.removeAll(keepingCapacity: true)
                        var u16Units: [UInt16] = []
                        while pCur.pos + 2 <= pCur.end {
                            let lo = UInt16(pCur.bytes[pCur.pos])
                            let hi = UInt16(pCur.bytes[pCur.pos + 1]) << 8
                            pCur.pos += 2
                            let ch = lo | hi
                            if ch == 0 {
                                fileNames.append(String(decoding: u16Units, as: UTF16.self))
                                u16Units.removeAll(keepingCapacity: true)
                            } else {
                                u16Units.append(ch)
                            }
                        }
                    }
                }
            } else {
                // Skip kArchiveProperties / kAdditionalStreamsInfo
                while try cur.readByte() != 0x00 {
                    let sz = Int(try cur.read7zUInt64())
                    _ = try cur.readBytes(sz)
                }
            }
        }

        let unpackedFolders: [[UInt8]]
        let flatSlices: [(data: Data, crc: UInt32?)]
        if let streams = mainStreams {
            unpackedFolders = try unpackFolders(
                archiveBytes: bytes,
                streams: streams,
                maxTotalOutputBytes: maxTotalOutputBytes
            )
            var slices: [(Data, UInt32?)] = []
            var crcIdx = 0
            for (fIdx, folderBytes) in unpackedFolders.enumerated() {
                let sizes = fIdx < streams.substreamSizesPerFolder.count
                    ? streams.substreamSizesPerFolder[fIdx]
                    : [folderBytes.count]
                var off = 0
                for sz in sizes {
                    guard off + sz <= folderBytes.count else {
                        throw RA2HTWireError.malformedCompressedPayload("7z substream overflows folder buffer.")
                    }
                    let sliceBytes = Array(folderBytes[off..<(off + sz)])
                    let expCRC: UInt32? = (crcIdx < streams.substreamCRCs.count) ? streams.substreamCRCs[crcIdx] : nil
                    crcIdx += 1
                    if let exp = expCRC {
                        guard RA2HTCrypto.crc32(sliceBytes) == exp else {
                            throw RA2HTWireError.malformedCompressedPayload("7z file substream CRC-32 mismatch.")
                        }
                    }
                    slices.append((Data(sliceBytes), expCRC))
                    off += sz
                }
            }
            flatSlices = slices
        } else {
            flatSlices = []
        }

        var entries: [String: Data] = [:]
        var streamCursor = 0
        var emptyCursor = 0

        for idx in 0..<numFiles {
            let rawName = (idx < fileNames.count) ? fileNames[idx] : "file_\(idx)"
            let normName = rawName.replacingOccurrences(of: "\\", with: "/")
            if idx < isEmptyStream.count && isEmptyStream[idx] {
                let isEmptyFile = (emptyCursor < isEmptyFileByEmptyIdx.count) ? isEmptyFileByEmptyIdx[emptyCursor] : false
                emptyCursor += 1
                if isEmptyFile && !normName.hasSuffix("/") {
                    entries[normName] = Data()
                }
            } else {
                guard streamCursor < flatSlices.count else {
                    throw RA2HTWireError.malformedCompressedPayload("7z file entry references missing substream.")
                }
                entries[normName] = flatSlices[streamCursor].data
                streamCursor += 1
            }
        }
        return entries
    }
}

enum RA2HTMapValidator {
    /// Replicates `HTEsport.Client.exe` `0x5273b6..0x5273de` + `0x527620`:
    /// `.ra2mp` `V2`/`V3` `1.txt` streams often carry a 2-byte `0xFF 0xFE` anti-editor fake BOM
    /// prepended to single-byte GB2312/CP936 INI text; strips `;...\n` comments at byte level
    /// (preserving `0x0A`) and drops the 2-byte `0xFF 0xFE` prefix.
    static func stripRa2mpFakeFFFEAndComments(_ raw: Data) -> Data {
        guard raw.count > 2 else { return raw }
        let bytes = [UInt8](raw)
        guard bytes[0] == 0xFF && bytes[1] == 0xFE else { return raw }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var i = 0
        let n = bytes.count
        while i < n {
            if bytes[i] == 0x3B { // ';'
                while i < n && bytes[i] != 0x0A {
                    i += 1
                }
                if i < n && bytes[i] == 0x0A {
                    out.append(0x0A)
                    i += 1
                }
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out.count >= 2 ? Data(out.dropFirst(2)) : Data()
    }

    /// Normalizes BOM prefixes (`0xEF 0xBB 0xBF` UTF-8 BOM, true UTF-16LE `0xFF 0xFE`,
    /// and `.ra2mp` anti-editor fake `0xFF 0xFE` marker @ `0x5273b6`)
    /// into single-byte-compatible Red Alert 2 INI text bytes.
    static func normalizeMapData(_ raw: Data) -> Data {
        guard raw.count >= 2 else { return raw }
        let bytes = [UInt8](raw)
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            return Data(bytes.dropFirst(3))
        }
        if bytes[0] == 0xFF && bytes[1] == 0xFE {
            let body = Array(bytes.dropFirst(2))
            if body.count >= 4 && (body.count % 2) == 0 {
                let samplePairs = min(64, body.count / 2)
                var zeroHighCount = 0
                for i in 0..<samplePairs where body[i * 2 + 1] == 0x00 {
                    zeroHighCount += 1
                }
                if zeroHighCount * 4 >= samplePairs {
                    var u16: [UInt16] = []
                    u16.reserveCapacity(body.count / 2)
                    var idx = 0
                    while idx + 1 < body.count {
                        u16.append(UInt16(body[idx]) | (UInt16(body[idx + 1]) << 8))
                        idx += 2
                    }
                    let decoded = String(decoding: u16, as: UTF16.self)
                    return Data(decoded.utf8)
                }
            }
            return stripRa2mpFakeFFFEAndComments(raw)
        }
        return raw
    }

    /// Strict Red Alert 2 / Yuri's Revenge scenario INI validator:
    /// - Rejects truncated/empty buffers, NUL-containing binary payloads, unextracted `.zip`/`.7z`/`.ra2mp`/ZLIB streams,
    ///   and HTML/XML/JSON error pages (such as `3,647 B` `Map.aspx` error responses).
    /// - Requires line-anchored INI section headers `[Map]` + `[IsoMapPack5]` (or `[Basic]` + `[Waypoints]`).
    static func isValidRA2MapINI(_ rawData: Data) -> Bool {
        let data = normalizeMapData(rawData)
        guard data.count >= 64 else { return false }
        let bytes = [UInt8](data)

        // Reject NUL bytes (valid Westwood CCINIClass text maps never contain 0x00).
        if bytes.contains(0x00) {
            return false
        }

        // Reject known archive / compressed / executable binary magics.
        if bytes.count >= 4 {
            if bytes[0] == 0x50 && bytes[1] == 0x4B && (bytes[2] == 0x03 || bytes[2] == 0x05) { return false } // PKZIP
            if bytes.count >= 6 && Array(bytes[0..<6]) == RA2HTSevenZipExtractor.signatureMagic { return false } // 7z
            if bytes[0] == 0x52 && bytes[1] == 0x61 && bytes[2] == 0x72 && bytes[3] == 0x21 { return false } // RAR
            if bytes[0] == 0x1F && bytes[1] == 0x8B { return false } // GZIP
            if bytes[0] == 0x7F && bytes[1] == 0x45 && bytes[2] == 0x4C && bytes[3] == 0x46 { return false } // ELF
            if bytes[0] == 0x4D && bytes[1] == 0x5A { return false } // MZ PE
            if bytes.count >= 6 && Array(bytes[0..<6]) == Array("RA2MP1".utf8) { return false }
            if RA2HTZlibDecompressor.isRFC1950ZlibHeader(data) { return false }
        }

        // Reject HTML / XML / JSON responses after leading whitespace.
        var firstNonWS = 0
        while firstNonWS < bytes.count {
            let b = bytes[firstNonWS]
            if b != 0x20 && b != 0x09 && b != 0x0D && b != 0x0A {
                break
            }
            firstNonWS += 1
        }
        guard firstNonWS < bytes.count else { return false }
        if bytes[firstNonWS] == 0x3C || bytes[firstNonWS] == 0x7B { // '<' or '{'
            let headSlice = bytes[firstNonWS..<min(bytes.count, firstNonWS + 32)]
            let headLower = String(decoding: headSlice, as: UTF8.self).lowercased()
            if headLower.hasPrefix("<!doctype")
                || headLower.hasPrefix("<html")
                || headLower.hasPrefix("<head")
                || headLower.hasPrefix("<body")
                || headLower.hasPrefix("<?xml")
                || headLower.hasPrefix("<error")
                || bytes[firstNonWS] == 0x7B
            {
                return false
            }
        }

        // Scan line-anchored INI section headers `[SectionName]`.
        var foundSections = Set<String>()
        var idx = 0
        let n = bytes.count
        while idx < n {
            var lineStart = idx
            while idx < n && bytes[idx] != 0x0A && bytes[idx] != 0x0D {
                idx += 1
            }
            let lineEnd = idx
            while idx < n && (bytes[idx] == 0x0A || bytes[idx] == 0x0D) {
                idx += 1
            }

            while lineStart < lineEnd && (bytes[lineStart] == 0x20 || bytes[lineStart] == 0x09) {
                lineStart += 1
            }
            guard lineStart + 2 < lineEnd, bytes[lineStart] == 0x5B else { // '['
                continue
            }
            var closeBracket = lineStart + 1
            while closeBracket < lineEnd && bytes[closeBracket] != 0x5D { // ']'
                closeBracket += 1
            }
            guard closeBracket > lineStart + 1, closeBracket < lineEnd else {
                continue
            }
            // Trailing characters after ']' may only be whitespace or ';' comment.
            var tail = closeBracket + 1
            while tail < lineEnd && (bytes[tail] == 0x20 || bytes[tail] == 0x09) {
                tail += 1
            }
            if tail < lineEnd && bytes[tail] != 0x3B { // ';'
                continue
            }
            let secLen = closeBracket - (lineStart + 1)
            if secLen >= 2 && secLen <= 40 {
                var secLower: [UInt8] = []
                secLower.reserveCapacity(secLen)
                var validASCII = true
                for p in (lineStart + 1)..<closeBracket {
                    let c = bytes[p]
                    if c >= 0x41 && c <= 0x5A {
                        secLower.append(c + 32)
                    } else if (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x2D {
                        secLower.append(c)
                    } else {
                        validASCII = false
                        break
                    }
                }
                if validASCII {
                    foundSections.insert(String(decoding: secLower, as: UTF8.self))
                    if (foundSections.contains("map") && foundSections.contains("isomappack5"))
                        || (foundSections.contains("basic") && foundSections.contains("waypoints"))
                    {
                        return true
                    }
                }
            }
        }

        return (foundSections.contains("map") && foundSections.contains("isomappack5"))
            || (foundSections.contains("basic") && foundSections.contains("waypoints"))
    }
}

enum RA2HTPackFrameCodec {
    static let headerFlagMask: UInt32 = 0xFFC0_0000
    static let lengthMask: UInt32 = 0x003F_FFFF
    static let maxPackSize: Int = 0x0004_0000 // 262,144 bytes (256 KiB)

    static func encodeFrame(_ payload: Data) throws -> Data {
        let len = payload.count
        if len == 0 {
            throw RA2HTWireError.emptyFrame
        }
        if len > maxPackSize {
            throw RA2HTWireError.frameTooLarge(len)
        }
        let header = UInt32(len)
        var out = Data(capacity: 4 + len)
        out.append(UInt8(header & 0xFF))
        out.append(UInt8((header >> 8) & 0xFF))
        out.append(UInt8((header >> 16) & 0xFF))
        out.append(UInt8((header >> 24) & 0xFF))
        out.append(payload)
        return out
    }
}

final class RA2HTFrameStreamDecoder {
    let maxPackSize: Int
    private var buffer = Data()
    private var readCursor = 0

    init(maxPackSize: Int = RA2HTPackFrameCodec.maxPackSize) {
        self.maxPackSize = maxPackSize
    }

    var bufferedByteCount: Int {
        buffer.count - readCursor
    }

    func reset() {
        buffer.removeAll(keepingCapacity: false)
        readCursor = 0
    }

    func feed(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var frames: [Data] = []
        while (buffer.count - readCursor) >= 4 {
            let b0 = UInt32(buffer[readCursor])
            let b1 = UInt32(buffer[readCursor + 1]) << 8
            let b2 = UInt32(buffer[readCursor + 2]) << 16
            let b3 = UInt32(buffer[readCursor + 3]) << 24
            let header = b0 | b1 | b2 | b3

            let flags = header & RA2HTPackFrameCodec.headerFlagMask
            if flags != 0 {
                reset()
                throw RA2HTWireError.invalidHeaderFlags(flags)
            }
            let length = Int(header & RA2HTPackFrameCodec.lengthMask)
            if length == 0 {
                reset()
                throw RA2HTWireError.emptyFrame
            }
            if length > maxPackSize {
                reset()
                throw RA2HTWireError.frameTooLarge(length)
            }

            if (buffer.count - readCursor) < (4 + length) {
                break
            }

            let start = readCursor + 4
            let end = start + length
            frames.append(buffer.subdata(in: start..<end))
            readCursor = end
        }

        if readCursor > 0 {
            if readCursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                readCursor = 0
            } else if readCursor >= 16384 {
                buffer.removeSubrange(0..<readCursor)
                readCursor = 0
            }
        }
        return frames
    }
}

// MARK: - 3. Zero-Dependency Protobuf v3 Wire Codec

enum RA2HTProtobufFieldValue: Equatable {
    case varint(UInt64)
    case fixed64(UInt64)
    case lengthDelimited(Data)
    case fixed32(UInt32)
}

struct RA2HTProtobufWriter {
    private(set) var data = Data()

    init(capacity: Int = 128) {
        data.reserveCapacity(capacity)
    }

    static func encodeZigZag32(_ value: Int32) -> UInt32 {
        let shifted = UInt32(bitPattern: value << 1)
        let sign = UInt32(bitPattern: value >> 31)
        return shifted ^ sign
    }

    static func encodeZigZag64(_ value: Int64) -> UInt64 {
        let shifted = UInt64(bitPattern: value << 1)
        let sign = UInt64(bitPattern: value >> 63)
        return shifted ^ sign
    }

    mutating func appendRawVarint(_ raw: UInt64) {
        var v = raw
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                data.append(byte | 0x80)
            } else {
                data.append(byte)
                break
            }
        }
    }

    mutating func appendTag(fieldNumber: Int, wireType: UInt8) {
        let tag = (UInt64(fieldNumber) << 3) | UInt64(wireType & 0x07)
        appendRawVarint(tag)
    }

    mutating func writeInt32(_ fieldNumber: Int, _ value: Int32, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 0)
        // Standard Protobuf int32 negative encoding: 64-bit two's-complement varint (10 bytes).
        appendRawVarint(UInt64(bitPattern: Int64(value)))
    }

    mutating func writeUInt32(_ fieldNumber: Int, _ value: UInt32, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 0)
        appendRawVarint(UInt64(value))
    }

    mutating func writeInt64(_ fieldNumber: Int, _ value: Int64, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 0)
        appendRawVarint(UInt64(bitPattern: value))
    }

    mutating func writeSInt32(_ fieldNumber: Int, _ value: Int32, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 0)
        appendRawVarint(UInt64(Self.encodeZigZag32(value)))
    }

    mutating func writeSInt64(_ fieldNumber: Int, _ value: Int64, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 0)
        appendRawVarint(Self.encodeZigZag64(value))
    }

    mutating func writeBool(_ fieldNumber: Int, _ value: Bool, emitDefault: Bool = false) {
        if !value && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 0)
        data.append(value ? 0x01 : 0x00)
    }

    mutating func writeFixed32(_ fieldNumber: Int, _ value: UInt32, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 5)
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    mutating func writeFixed64(_ fieldNumber: Int, _ value: UInt64, emitDefault: Bool = false) {
        if value == 0 && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 1)
        for shift in stride(from: 0, through: 56, by: 8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    mutating func writeBytes(_ fieldNumber: Int, _ raw: Data, emitDefault: Bool = false) {
        if raw.isEmpty && !emitDefault { return }
        appendTag(fieldNumber: fieldNumber, wireType: 2)
        appendRawVarint(UInt64(raw.count))
        data.append(raw)
    }

    mutating func writeUTF8String(_ fieldNumber: Int, _ text: String, emitDefault: Bool = false) {
        if text.isEmpty && !emitDefault { return }
        writeBytes(fieldNumber, Data(text.utf8), emitDefault: emitDefault)
    }

    mutating func writeGBString(_ fieldNumber: Int, _ text: String, emitDefault: Bool = false) {
        if text.isEmpty && !emitDefault { return }
        writeBytes(fieldNumber, RA2HTGB18030Codec.encode(text), emitDefault: emitDefault)
    }

    mutating func writePackedInt32(_ fieldNumber: Int, _ values: [Int32]) {
        guard !values.isEmpty else { return }
        var inner = RA2HTProtobufWriter(capacity: values.count * 2)
        for v in values {
            inner.appendRawVarint(UInt64(bitPattern: Int64(v)))
        }
        writeBytes(fieldNumber, inner.data, emitDefault: true)
    }

    static let anyTypeURLPrefix = "type.googleapis.com/"

    static func packAny(typeName: String, payload: Data) -> Data {
        let typeURL = typeName.contains("/") ? typeName : (anyTypeURLPrefix + typeName)
        var w = RA2HTProtobufWriter(capacity: typeURL.utf8.count + payload.count + 8)
        w.writeUTF8String(1, typeURL)
        w.writeBytes(2, payload)
        return w.data
    }
}

struct RA2HTProtobufReader {
    let fields: [Int: [RA2HTProtobufFieldValue]]

    init(data: Data) throws {
        var parsed: [Int: [RA2HTProtobufFieldValue]] = [:]
        let bytes = [UInt8](data)
        var pos = 0
        let end = bytes.count

        while pos < end {
            let (tag, afterTag) = try Self.decodeVarint(bytes, offset: pos, end: end)
            pos = afterTag
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            if fieldNumber <= 0 {
                throw RA2HTWireError.malformedProtobuf("field number <= 0")
            }

            switch wireType {
            case 0:
                let (val, nextPos) = try Self.decodeVarint(bytes, offset: pos, end: end)
                pos = nextPos
                parsed[fieldNumber, default: []].append(.varint(val))
            case 1:
                guard pos + 8 <= end else {
                    throw RA2HTWireError.malformedProtobuf("truncated 64-bit field \(fieldNumber)")
                }
                var v: UInt64 = 0
                for i in 0..<8 {
                    v |= UInt64(bytes[pos + i]) << UInt64(i * 8)
                }
                pos += 8
                parsed[fieldNumber, default: []].append(.fixed64(v))
            case 2:
                let (lenU64, afterLen) = try Self.decodeVarint(bytes, offset: pos, end: end)
                pos = afterLen
                guard lenU64 <= UInt64(end - pos) else {
                    throw RA2HTWireError.malformedProtobuf("truncated length-delimited field \(fieldNumber)")
                }
                let length = Int(lenU64)
                let sub = data.subdata(in: pos..<(pos + length))
                pos += length
                parsed[fieldNumber, default: []].append(.lengthDelimited(sub))
            case 5:
                guard pos + 4 <= end else {
                    throw RA2HTWireError.malformedProtobuf("truncated 32-bit field \(fieldNumber)")
                }
                let v = UInt32(bytes[pos])
                    | (UInt32(bytes[pos + 1]) << 8)
                    | (UInt32(bytes[pos + 2]) << 16)
                    | (UInt32(bytes[pos + 3]) << 24)
                pos += 4
                parsed[fieldNumber, default: []].append(.fixed32(v))
            default:
                throw RA2HTWireError.malformedProtobuf("unsupported wire type \(wireType)")
            }
        }
        self.fields = parsed
    }

    static func decodeZigZag32(_ raw: UInt32) -> Int32 {
        Int32(bitPattern: (raw >> 1) ^ (0 &- (raw & 1)))
    }

    static func decodeZigZag64(_ raw: UInt64) -> Int64 {
        Int64(bitPattern: (raw >> 1) ^ (0 &- (raw & 1)))
    }

    static func decodeVarint(_ bytes: [UInt8], offset: Int, end: Int) throws -> (UInt64, Int) {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var pos = offset
        while true {
            guard pos < end else {
                throw RA2HTWireError.malformedProtobuf("truncated varint")
            }
            let b = bytes[pos]
            pos += 1
            if shift < 64 {
                result |= UInt64(b & 0x7F) << shift
            } else if shift == 63 {
                if (b & 0x7E) != 0 {
                    throw RA2HTWireError.malformedProtobuf("varint overflow")
                }
            }
            if (b & 0x80) == 0 {
                return (result, pos)
            }
            shift += 7
            if shift >= 70 {
                throw RA2HTWireError.malformedProtobuf("varint exceeds 10 bytes")
            }
        }
    }

    func int32(_ fieldNumber: Int, default defaultValue: Int32 = 0) -> Int32 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .varint(let raw) = last {
            return Int32(truncatingIfNeeded: raw)
        }
        return defaultValue
    }

    func uint32(_ fieldNumber: Int, default defaultValue: UInt32 = 0) -> UInt32 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        switch last {
        case .varint(let raw):
            return UInt32(truncatingIfNeeded: raw)
        case .fixed32(let raw):
            return raw
        default:
            return defaultValue
        }
    }

    func int64(_ fieldNumber: Int, default defaultValue: Int64 = 0) -> Int64 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .varint(let raw) = last {
            return Int64(bitPattern: raw)
        }
        return defaultValue
    }

    func sint32(_ fieldNumber: Int, default defaultValue: Int32 = 0) -> Int32 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .varint(let raw) = last {
            return Self.decodeZigZag32(UInt32(truncatingIfNeeded: raw))
        }
        return defaultValue
    }

    func sint64(_ fieldNumber: Int, default defaultValue: Int64 = 0) -> Int64 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .varint(let raw) = last {
            return Self.decodeZigZag64(raw)
        }
        return defaultValue
    }

    func fixed32(_ fieldNumber: Int, default defaultValue: UInt32 = 0) -> UInt32 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .fixed32(let raw) = last { return raw }
        return defaultValue
    }

    func fixed64(_ fieldNumber: Int, default defaultValue: UInt64 = 0) -> UInt64 {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .fixed64(let raw) = last { return raw }
        return defaultValue
    }

    func bool(_ fieldNumber: Int, default defaultValue: Bool = false) -> Bool {
        guard let last = fields[fieldNumber]?.last else { return defaultValue }
        if case .varint(let raw) = last {
            return raw != 0
        }
        return defaultValue
    }

    func bytes(_ fieldNumber: Int) -> Data {
        guard let entries = fields[fieldNumber] else { return Data() }
        for item in entries.reversed() {
            if case .lengthDelimited(let sub) = item {
                return sub
            }
        }
        return Data()
    }

    func utf8String(_ fieldNumber: Int) -> String {
        let raw = bytes(fieldNumber)
        guard !raw.isEmpty else { return "" }
        return String(decoding: raw, as: UTF8.self)
    }

    func wireString(_ fieldNumber: Int) -> String {
        RA2HTGB18030Codec.decode(bytes(fieldNumber))
    }

    func gbString(_ fieldNumber: Int) -> String {
        wireString(fieldNumber)
    }

    func repeatedInt32(_ fieldNumber: Int) throws -> [Int32] {
        guard let entries = fields[fieldNumber] else { return [] }
        var out: [Int32] = []
        for entry in entries {
            switch entry {
            case .varint(let raw):
                out.append(Int32(truncatingIfNeeded: raw))
            case .lengthDelimited(let packedData):
                let bytes = [UInt8](packedData)
                var pos = 0
                while pos < bytes.count {
                    let (v, nextPos) = try Self.decodeVarint(bytes, offset: pos, end: bytes.count)
                    pos = nextPos
                    out.append(Int32(truncatingIfNeeded: v))
                }
            default:
                break
            }
        }
        return out
    }

    func repeatedBytes(_ fieldNumber: Int) -> [Data] {
        guard let entries = fields[fieldNumber] else { return [] }
        var out: [Data] = []
        for entry in entries {
            if case .lengthDelimited(let sub) = entry {
                out.append(sub)
            }
        }
        return out
    }

    static func unpackAny(_ rawAny: Data) throws -> (typeName: String, typeURL: String, payload: Data) {
        guard !rawAny.isEmpty else {
            return ("", "", Data())
        }
        let r = try RA2HTProtobufReader(data: rawAny)
        let typeURL = r.utf8String(1)
        let shortName: String
        if let slash = typeURL.lastIndex(of: "/") {
            shortName = String(typeURL[typeURL.index(after: slash)...])
        } else {
            shortName = typeURL
        }
        return (shortName, typeURL, r.bytes(2))
    }
}

// MARK: - 4. Protocol Opcodes, Constants & Wire Envelopes

enum RA2HTOpcode {
    // Client -> Server (NetBag.mtype)
    static let c2gLogin: Int32 = 100
    static let c2gCreateRoom: Int32 = 101
    static let c2gChangeParamRoom: Int32 = 102
    static let c2gJoinRoom: Int32 = 103
    static let c2gNotifyMessage: Int32 = 104
    static let c2gStatusChanged: Int32 = 105
    static let c2gGlobalOp: Int32 = 106
    static let c2gMapRecordOp: Int32 = 107
    static let c2gFriendOp: Int32 = 108
    static let c2gProfileOp: Int32 = 109
    static let c2gPreloginOp: Int32 = 110

    // Server -> Client (NetBagReturn.mtype)
    static let g2cLoginReturn: Int32 = 301
    static let r2gRoomInfo: Int32 = 302
    static let r2gRoomEvent: Int32 = 303
    static let r2gRoomList: Int32 = 304
    static let r2gGameStart: Int32 = 305
    static let g2cUpdateData: Int32 = 306
    static let g2cGenericReturn: Int32 = 307
    static let g2cFriendLists: Int32 = 308
    static let g2cMailLists: Int32 = 309
    static let g2cBlackLists: Int32 = 310
    static let g2cMapData: Int32 = 311
    static let g2cGameRecord: Int32 = 312
    static let g2cMyInfo: Int32 = 313
    static let g2cBagsReturn: Int32 = 314
    static let g2cDynamicData: Int32 = 315
}

enum RA2HTRoomMutationKey {
    static let side: Int32 = 31               // 0x1F: valint1 = slotIndex(0..7), valint2 = wireSide
    static let color: Int32 = 32              // 0x20: valint1 = slotIndex(0..7), valint2 = wireColor
    static let location: Int32 = 33           // 0x21: valint1 = slotIndex(0..7), valint2 = 0..7 or 20(Random)
    static let team: Int32 = 34               // 0x22: valint1 = slotIndex(0..7), valint2 = 0..4
    static let guestReady: Int32 = 35         // 0x23: valint1 = mySlotIndex(0..7), valint2 = 1 (Set Ready) or 0 (Cancel Ready)
    static let changeMap: Int32 = 36          // 0x24: valstr = mapKey, valint1..3, valstr2 = mapTitle
    static let slotAdmin: Int32 = 38          // 0x26: valint1 = slotIndex(0..7), valint2 = RA2HTSlotAdminAction(1..5)
    static let paramRule: Int32 = 39          // 0x27: valint1 = paramIndex, valint2 = 0/1 (checkbox rule)
    static let paramNumericRule: Int32 = 40   // 0x28: valint1 = paramIndex(26..28), valint2 = value
    static let startConfirmOrTunnel: Int32 = 42 // 0x2A: valint1 = isAres(0), valint2 = 0/1, valstr = "0" or tunnel port reply
    static let extendCode: Int32 = 42         // 0x2A (legacy alias)
    static let startMatch: Int32 = 43         // 0x2B: valint1 = isAres ? 1 : 0 (0 on iPad), valint2 = 0
    static let syncMapMaxPlayers: Int32 = 44  // 0x2C: valstr = mapDisplayName, valint1 = mapMaxPlayers, valint2 = hasCustomINI, valint3 = isAres
    static let gameEnd: Int32 = 45            // 0x2D
    static let chat: Int32 = 46               // 0x2E
    static let hostOp: Int32 = 47             // 0x2F
    static let announce: Int32 = 49           // 0x31
    static let closeEmpty: Int32 = 50         // 0x32
    static let toPublic: Int32 = 52           // 0x34

    // Source-compatible aliases
    static let mapMode: Int32 = 35
    static let readyOrStart: Int32 = 40
    static let gameMode: Int32 = 43
    static let starMap: Int32 = 44
}

enum RA2HTSlotAdminAction {
    static let openSlot: Int32 = 1      // Open slot (also removes AI / kicks human -> occupied = 0)
    static let closeSlot: Int32 = 2     // Close slot (also removes AI / kicks human -> occupied = 2)
    static let addAIEasy: Int32 = 3     // Add Easy AI (isai = 2)
    static let addAINormal: Int32 = 4   // Add Normal AI (isai = 1)
    static let addAIHard: Int32 = 5     // Add Hard AI (isai = 0)
}

enum RA2HTRoomInfoDataType {
    static let fullSnapshot: Int32 = 20     // 0x14: Full 8-slot room snapshot
    static let paramsOnly: Int32 = 21       // 0x15: Incremental 29-item params rule update only
    static let mapAndModeOnly: Int32 = 22   // 0x16: Incremental map / mapname / maptype / gamemode update only
}

enum RA2HTWireSlotState {
    static let occupiedOpen: Int32 = 0
    static let occupiedActive: Int32 = 1
    static let occupiedClosed: Int32 = 2

    static let isaiHuman: Int32 = -1
    static let isaiHard: Int32 = 0
    static let isaiNormal: Int32 = 1
    static let isaiEasy: Int32 = 2

    static let sideSpectator: Int32 = 10
    static let sideRandom: Int32 = 20
    static let sideRandomAllies: Int32 = 21
    static let sideRandomSoviet: Int32 = 22

    static let colorRandom: Int32 = 20
    static let locationRandom: Int32 = 20
}

enum RA2HTGlobalOpKey {
    static let setNickname: Int32 = 1
    static let hallChat: Int32 = 15
    static let hallInvite: Int32 = 16
    static let checkRoomName: Int32 = 17
    static let reconnectRebind: Int32 = 21
    static let logout: Int32 = 22
}

enum RA2HTFriendOpKey {
    static let addFriend: Int32 = 2
    static let sendChat: Int32 = 3
    static let deleteFriend: Int32 = 4
    static let setRemark: Int32 = 5
    static let acceptFriend: Int32 = 6
    static let roomInvite: Int32 = 7
    static let queryBlacklist: Int32 = 8
    static let setBlacklist: Int32 = 9
}

enum RA2HTFriendMessageType {
    static let setList: Int32 = 1
    static let addFriend: Int32 = 2
    static let removeFriend: Int32 = 3
    static let updateFriend: Int32 = 4
    static let newChat: Int32 = 5
    static let invited: Int32 = 6
    static let remarkUpdated: Int32 = 7
}

enum RA2HTRoomEventCode {
    static let hostDisbanded: Int32 = 1
    static let kicked: Int32 = 2
    static let disbandExtended: Int32 = 3
    static let noop4: Int32 = 4
    static let noop5: Int32 = 5
    static let noop6: Int32 = 6
    static let duplicateLocation: Int32 = 7
    static let duplicateColor: Int32 = 8
    static let duplicateSide: Int32 = 9
    static let notReady: Int32 = 10
    static let startHandshake: Int32 = 11
    static let starting: Int32 = 12
    static let fullOrStarted: Int32 = 13
    static let notFound: Int32 = 14
    static let tooManyPlayers: Int32 = 15
    static let chat: Int32 = 16
    static let antiAfkCaptcha: Int32 = 17
    static let disbandExtendFailed: Int32 = 18
    static let blacklistedOrKicked: Int32 = 19
    static let experienceRefresh: Int32 = 20
    static let wrongPassword: Int32 = 21
    static let uiDelegate22: Int32 = 22
    static let announcement: Int32 = 23
    static let factionConflict: Int32 = 24
    static let createRoomCompliance: Int32 = 25
    static let expLimit: Int32 = 26
    static let uiDelegate27: Int32 = 27
    static let disbandWarning: Int32 = 28
    static let mapDisabled: Int32 = 29
}

enum RA2HTProtocolDefaults {
    /// Numeric protocol revision `50` (`0x32`) initialized in `HTEsport.Client 1.1.1.0` (`0x5154e2`),
    /// serialized via `Int32.ToString()` into `NetBag.clientver` (`0x52a27a`) and `c2g_CreateRoom.hostVer` (`0x50e9fe`).
    static let clientVersionString = "50"
    static let clientProtocolVersion: Int32 = 50
    static let ra2mpKeyPrefix = "159-*3PL"
    /// Authoritative `.ra2mp` inner `1.txt` DES-ECB password (`0x522810 -> "Ra2mpMAP!"` -> DES key `CE 86 4C B6 0E B2 82 0A`).
    static let ra2mpInnerDecryptPassword = "Ra2mpMAP!"

    static let defaultParams29: [Int32] = [
        1,     // [0] ShortGame = Yes
        0,     // [1] Crates = No
        1,     // [2] BuildOffAlly = Yes
        1,     // [3] Superweapons = Yes
        0,     // [4] Brutal AI = Off
        1,     // [5] MCVRedeploy = Yes
        0,     // [6] MultiEngineer = No
        1,     // [7] BridgeDestroy = Yes
        1,     // [8] AlliesAllowed = Yes
        0,     // [9] No Spawn Previews = Off
        0,     // [10] No Dog Engi Eat = Off
        0, 0, 0, 0, 0,
        0,     // [16] Faction/unit ban = None
        1,     // [17] RepairGameBUG = On
        0, 0, 0, 0, 0, 0, 0,
        0,     // [25] ally_repair = false
        0,     // [26] UnitCount = 0
        10000, // [27] Credits = 10000
        1      // [28] GameSpeed = 1
    ]
}

// MARK: - 5. Outer Envelopes (NetBag & NetBagReturn)

struct RA2HTWireNetBag: Equatable {
    var mtype: Int32
    var uid: Int32
    var token: Data
    var timestamp: Int64
    var anyTypeName: String
    var anyPayload: Data
    var crc: Int32
    var clientVersion: String

    init(
        mtype: Int32,
        uid: Int32 = 0,
        token: Data = Data(),
        timestamp: Int64 = Int64(Date().timeIntervalSince1970),
        anyTypeName: String = "",
        anyPayload: Data = Data(),
        crc: Int32 = 0,
        clientVersion: String = RA2HTProtocolDefaults.clientVersionString
    ) {
        self.mtype = mtype
        self.uid = uid
        self.token = token
        self.timestamp = timestamp
        self.anyTypeName = anyTypeName
        self.anyPayload = anyPayload
        self.crc = crc
        self.clientVersion = clientVersion
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: anyPayload.count + 64)
        w.writeInt32(1, mtype)
        w.writeInt32(2, uid)
        w.writeBytes(3, token)
        w.writeInt64(4, timestamp)
        if !anyTypeName.isEmpty {
            let anyBytes = RA2HTProtobufWriter.packAny(typeName: anyTypeName, payload: anyPayload)
            w.writeBytes(5, anyBytes, emitDefault: true)
        }
        w.writeInt32(6, crc)
        w.writeUTF8String(7, clientVersion)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireNetBag {
        let r = try RA2HTProtobufReader(data: data)
        let unpacked = try RA2HTProtobufReader.unpackAny(r.bytes(5))
        return RA2HTWireNetBag(
            mtype: r.int32(1),
            uid: r.int32(2),
            token: r.bytes(3),
            timestamp: r.int64(4),
            anyTypeName: unpacked.typeName,
            anyPayload: unpacked.payload,
            crc: r.int32(6),
            clientVersion: r.gbString(7)
        )
    }
}

struct RA2HTWireNetBagReturn: Equatable {
    var mtype: Int32
    var anyTypeName: String
    var anyPayload: Data
    var databytes: Data
    var extra: Int32

    init(
        mtype: Int32,
        anyTypeName: String = "",
        anyPayload: Data = Data(),
        databytes: Data = Data(),
        extra: Int32 = 0
    ) {
        self.mtype = mtype
        self.anyTypeName = anyTypeName
        self.anyPayload = anyPayload
        self.databytes = databytes
        self.extra = extra
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: anyPayload.count + databytes.count + 32)
        w.writeInt32(1, mtype)
        if !anyTypeName.isEmpty {
            let anyBytes = RA2HTProtobufWriter.packAny(typeName: anyTypeName, payload: anyPayload)
            w.writeBytes(2, anyBytes, emitDefault: true)
        }
        w.writeBytes(3, databytes)
        w.writeInt32(4, extra)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireNetBagReturn {
        let r = try RA2HTProtobufReader(data: data)
        let unpacked = try RA2HTProtobufReader.unpackAny(r.bytes(2))
        return RA2HTWireNetBagReturn(
            mtype: r.int32(1),
            anyTypeName: unpacked.typeName,
            anyPayload: unpacked.payload,
            databytes: r.bytes(3),
            extra: r.int32(4)
        )
    }
}

// MARK: - 6. Client -> Server Inner Messages

struct RA2HTWireLoginRequest: Equatable {
    var username: String
    var password: String
    var verifycode: String
    var machinecode: String
    var sku: String
    var system: Int32
    var systemver: String
    var systemmaxmemory: Int32
    var systemvideo: String

    init(
        username: String,
        password: String,
        verifycode: String = "",
        machinecode: String = "0123456789abcdef0123456789abcdef",
        sku: String = "",
        system: Int32 = 0,
        systemver: String = "",
        systemmaxmemory: Int32 = 0,
        systemvideo: String = ""
    ) {
        self.username = username
        self.password = password
        self.verifycode = verifycode
        self.machinecode = machinecode
        self.sku = sku
        self.system = system
        self.systemver = systemver
        self.systemmaxmemory = systemmaxmemory
        self.systemvideo = systemvideo
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 192)
        w.writeUTF8String(1, username)
        w.writeUTF8String(2, password)
        w.writeUTF8String(3, verifycode)
        w.writeUTF8String(4, machinecode)
        w.writeUTF8String(5, sku)
        w.writeInt32(6, system)
        w.writeUTF8String(7, systemver)
        w.writeInt32(8, systemmaxmemory)
        w.writeUTF8String(9, systemvideo)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireLoginRequest {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireLoginRequest(
            username: r.gbString(1),
            password: r.gbString(2),
            verifycode: r.gbString(3),
            machinecode: r.gbString(4),
            sku: r.gbString(5),
            system: r.int32(6),
            systemver: r.gbString(7),
            systemmaxmemory: r.int32(8),
            systemvideo: r.gbString(9)
        )
    }
}

struct RA2HTWireCreateRoomRequest: Equatable {
    var roomname: String
    var password: String
    var map: String
    var params: [Int32]
    var gamemode: Int32
    var mapmode: Int32
    var roomtype: Int32
    var ispublic: Bool
    var ares: Int32
    var sideonly: Int32
    var hostVer: Int32
    var expLimit: Int32
    var playerOpen: Int32
    var delay: Int32
    var oldstyle: Int32

    init(
        roomname: String,
        password: String = "",
        map: String,
        params: [Int32] = RA2HTProtocolDefaults.defaultParams29,
        gamemode: Int32 = 2,
        mapmode: Int32 = 0,
        roomtype: Int32 = 0,
        ispublic: Bool = true,
        ares: Int32 = 0,
        sideonly: Int32 = 0,
        hostVer: Int32 = RA2HTProtocolDefaults.clientProtocolVersion,
        expLimit: Int32 = 0,
        playerOpen: Int32 = 8,
        delay: Int32 = 15,
        oldstyle: Int32 = 0
    ) {
        self.roomname = roomname
        self.password = password
        self.map = map
        self.params = params
        self.gamemode = gamemode
        self.mapmode = mapmode
        self.roomtype = roomtype
        self.ispublic = ispublic
        self.ares = ares
        self.sideonly = sideonly
        self.hostVer = hostVer
        self.expLimit = expLimit
        self.playerOpen = playerOpen
        self.delay = delay
        self.oldstyle = oldstyle
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 256)
        w.writeUTF8String(1, roomname)
        w.writeUTF8String(2, password)
        w.writeUTF8String(3, map)
        w.writePackedInt32(4, params)
        w.writeInt32(5, gamemode)
        w.writeInt32(6, mapmode)
        w.writeInt32(7, roomtype)
        w.writeBool(8, ispublic)
        w.writeInt32(9, ares)
        w.writeInt32(10, sideonly)
        w.writeInt32(11, hostVer)
        w.writeInt32(12, expLimit)
        w.writeInt32(13, playerOpen)
        w.writeInt32(14, delay)
        w.writeInt32(15, oldstyle)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireCreateRoomRequest {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireCreateRoomRequest(
            roomname: r.gbString(1),
            password: r.gbString(2),
            map: r.gbString(3),
            params: try r.repeatedInt32(4),
            gamemode: r.int32(5),
            mapmode: r.int32(6),
            roomtype: r.int32(7),
            ispublic: r.bool(8),
            ares: r.int32(9),
            sideonly: r.int32(10),
            hostVer: r.int32(11),
            expLimit: r.int32(12),
            playerOpen: r.int32(13),
            delay: r.int32(14),
            oldstyle: r.int32(15)
        )
    }
}

struct RA2HTWireChangeParam: Equatable {
    var key: Int32
    var valint1: Int32
    var valint2: Int32
    var valstrBytes: Data
    var isPublic: Bool
    var valint3: Int32
    var valint4: Int32
    var valstr2Bytes: Data
    var isStarted: Bool

    var valstr: String {
        get { RA2HTGB18030Codec.decode(valstrBytes) }
        set { valstrBytes = Data(newValue.utf8) }
    }

    var valstr2: String {
        get { RA2HTGB18030Codec.decode(valstr2Bytes) }
        set { valstr2Bytes = Data(newValue.utf8) }
    }

    init(
        key: Int32,
        valint1: Int32 = 0,
        valint2: Int32 = 0,
        valstr: String = "",
        isPublic: Bool = false,
        valint3: Int32 = 0,
        valint4: Int32 = 0,
        valstr2: String = "",
        isStarted: Bool = false
    ) {
        self.key = key
        self.valint1 = valint1
        self.valint2 = valint2
        self.valstrBytes = Data(valstr.utf8)
        self.isPublic = isPublic
        self.valint3 = valint3
        self.valint4 = valint4
        self.valstr2Bytes = Data(valstr2.utf8)
        self.isStarted = isStarted
    }

    init(
        key: Int32,
        valint1: Int32 = 0,
        valint2: Int32 = 0,
        valstrBytes: Data,
        isPublic: Bool = false,
        valint3: Int32 = 0,
        valint4: Int32 = 0,
        valstr2Bytes: Data = Data(),
        isStarted: Bool = false
    ) {
        self.key = key
        self.valint1 = valint1
        self.valint2 = valint2
        self.valstrBytes = valstrBytes
        self.isPublic = isPublic
        self.valint3 = valint3
        self.valint4 = valint4
        self.valstr2Bytes = valstr2Bytes
        self.isStarted = isStarted
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: valstrBytes.count + valstr2Bytes.count + 48)
        w.writeInt32(1, key)
        w.writeInt32(2, valint1)
        w.writeInt32(3, valint2)
        w.writeBytes(4, valstrBytes)
        w.writeBool(5, isPublic)
        w.writeInt32(6, valint3)
        w.writeInt32(7, valint4)
        w.writeBytes(8, valstr2Bytes)
        w.writeBool(9, isStarted)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireChangeParam {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireChangeParam(
            key: r.int32(1),
            valint1: r.int32(2),
            valint2: r.int32(3),
            valstrBytes: r.bytes(4),
            isPublic: r.bool(5),
            valint3: r.int32(6),
            valint4: r.int32(7),
            valstr2Bytes: r.bytes(8),
            isStarted: r.bool(9)
        )
    }
}

struct RA2HTWireJoinRoomRequest: Equatable {
    var roomID: Int32
    var password: String
    var isStarted: Bool
    var isPublic: Bool
    var myVer: Int32
    var delay: Int32
    var mystyle: Int32

    init(
        roomID: Int32,
        password: String = "",
        isStarted: Bool = false,
        isPublic: Bool = true,
        myVer: Int32 = RA2HTProtocolDefaults.clientProtocolVersion,
        delay: Int32 = 15,
        mystyle: Int32 = 0
    ) {
        self.roomID = roomID
        self.password = password
        self.isStarted = isStarted
        self.isPublic = isPublic
        self.myVer = myVer
        self.delay = delay
        self.mystyle = mystyle
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 64)
        w.writeInt32(1, roomID)
        w.writeUTF8String(2, password)
        w.writeBool(3, isStarted)
        w.writeBool(4, isPublic)
        w.writeInt32(5, myVer)
        w.writeInt32(6, delay)
        w.writeInt32(7, mystyle)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireJoinRoomRequest {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireJoinRoomRequest(
            roomID: r.int32(1),
            password: r.gbString(2),
            isStarted: r.bool(3),
            isPublic: r.bool(4),
            myVer: r.int32(5),
            delay: r.int32(6),
            mystyle: r.int32(7)
        )
    }
}

struct RA2HTWireNotifyMessage: Equatable {
    var datatype: Int32
    var isPublic: Bool
    var isStarted: Bool

    init(datatype: Int32, isPublic: Bool = false, isStarted: Bool = false) {
        self.datatype = datatype
        self.isPublic = isPublic
        self.isStarted = isStarted
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 16)
        w.writeInt32(1, datatype)
        w.writeBool(2, isPublic)
        w.writeBool(3, isStarted)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireNotifyMessage {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireNotifyMessage(
            datatype: r.int32(1),
            isPublic: r.bool(2),
            isStarted: r.bool(3)
        )
    }
}

struct RA2HTWireStatusChanged: Equatable {
    var status: Int32
    var inGaming: Bool
    var roomid: Int32

    init(status: Int32, inGaming: Bool = false, roomid: Int32 = 0) {
        self.status = status
        self.inGaming = inGaming
        self.roomid = roomid
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 16)
        w.writeInt32(1, status)
        w.writeBool(2, inGaming)
        w.writeInt32(3, roomid)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireStatusChanged {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireStatusChanged(
            status: r.int32(1),
            inGaming: r.bool(2),
            roomid: r.int32(3)
        )
    }
}

// MARK: - 7. Server -> Client Inner Messages

struct RA2HTWireDynamicData: Equatable {
    var voiceIP: String = ""
    var voicePort: Int32 = 0
    var voiceVer: Int32 = 0
    var voiceDownFile: String = ""
    var downHead: String = ""
    var disableAutoSS: Int32 = 0
    var enableFreeVIP: Int32 = 0
    var enableADVIP: Int32 = 0
    var ghDownFile: String = ""
    var jsonBytes: Data = Data()

    func encode() -> Data {
        // g2c_DynamicData string fields (1, 4, 5, 9) are native UTF-8 in NetBag.proto.
        var w = RA2HTProtobufWriter(capacity: 160)
        w.writeUTF8String(1, voiceIP)
        w.writeInt32(2, voicePort)
        w.writeInt32(3, voiceVer)
        w.writeUTF8String(4, voiceDownFile)
        w.writeUTF8String(5, downHead)
        w.writeInt32(6, disableAutoSS)
        w.writeInt32(7, enableFreeVIP)
        w.writeInt32(8, enableADVIP)
        w.writeUTF8String(9, ghDownFile)
        w.writeBytes(10, jsonBytes)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireDynamicData {
        guard !data.isEmpty else { return RA2HTWireDynamicData() }
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireDynamicData(
            voiceIP: r.wireString(1),
            voicePort: r.int32(2),
            voiceVer: r.int32(3),
            voiceDownFile: r.wireString(4),
            downHead: r.wireString(5),
            disableAutoSS: r.int32(6),
            enableFreeVIP: r.int32(7),
            enableADVIP: r.int32(8),
            ghDownFile: r.wireString(9),
            jsonBytes: r.bytes(10)
        )
    }
}

struct RA2HTWireLoginReturn: Equatable {
    static let resultPasswordError: Int32 = 0
    static let resultSuccess: Int32 = 1
    static let resultBanned: Int32 = 2
    static let resultNeedVerify: Int32 = 3

    var loginres: Int32 = 0
    var restext: String = ""
    var tokenBytes: Data = Data()
    var uid: Int32 = 0
    var vipexpire: Int64 = 0
    var svipexpire: Int64 = 0
    var experience: Int32 = 0
    var nick: String = ""
    var olduid: Int32 = 0
    var headimg: Int32 = 0
    var extratitle: Int32 = 0
    var dynamicData: RA2HTWireDynamicData = RA2HTWireDynamicData()
    var muteRemainMatch: Int32 = 0
    var muteRemainTime: Int64 = 0
    var inRoomWarningReason: String = ""

    var tokenString: String {
        RA2HTGB18030Codec.decode(tokenBytes)
    }

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 256)
        w.writeInt32(1, loginres)
        w.writeUTF8String(2, restext)
        w.writeBytes(3, tokenBytes)
        w.writeInt32(4, uid)
        w.writeInt64(5, vipexpire)
        w.writeInt64(6, svipexpire)
        w.writeInt32(7, experience)
        w.writeUTF8String(8, nick)
        w.writeInt32(9, olduid)
        w.writeInt32(10, headimg)
        w.writeInt32(11, extratitle)
        let dynRaw = dynamicData.encode()
        if !dynRaw.isEmpty {
            w.writeBytes(12, dynRaw)
        }
        w.writeInt32(13, muteRemainMatch)
        w.writeInt64(14, muteRemainTime)
        w.writeUTF8String(15, inRoomWarningReason)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireLoginReturn {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireLoginReturn(
            loginres: r.int32(1),
            restext: r.gbString(2),
            tokenBytes: r.bytes(3),
            uid: r.int32(4),
            vipexpire: r.int64(5),
            svipexpire: r.int64(6),
            experience: r.int32(7),
            nick: r.gbString(8),
            olduid: r.int32(9),
            headimg: r.int32(10),
            extratitle: r.int32(11),
            dynamicData: try RA2HTWireDynamicData.decode(r.bytes(12)),
            muteRemainMatch: r.int32(13),
            muteRemainTime: r.int64(14),
            inRoomWarningReason: r.gbString(15)
        )
    }
}

struct RA2HTWireGenericReturn: Equatable {
    var returncode: Int32 = 0
    var returntext: String = ""
    var flag: Int32 = 0
    var flagtext: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 96)
        w.writeInt32(1, returncode)
        w.writeUTF8String(2, returntext)
        w.writeInt32(3, flag)
        w.writeUTF8String(4, flagtext)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireGenericReturn {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireGenericReturn(
            returncode: r.int32(1),
            returntext: r.gbString(2),
            flag: r.int32(3),
            flagtext: r.gbString(4)
        )
    }
}

struct RA2HTWireUpdateFile: Equatable {
    var path: String = ""
    var crc: UInt32 = 0
    var down: String = ""
    var ifExistThenUpdate: Bool = false
}

struct RA2HTWireUpdateData: Equatable {
    var version: Int32 = RA2HTProtocolDefaults.clientProtocolVersion
    var verText: String = "1"
    var downloadURL: String = ""
    var mapURL: String = ""
    var files: [RA2HTWireUpdateFile] = []
    var mainexeDown: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 192)
        w.writeInt32(1, version)
        w.writeUTF8String(2, verText)
        w.writeUTF8String(3, downloadURL)
        w.writeUTF8String(4, mapURL)
        for f in files {
            var fw = RA2HTProtobufWriter(capacity: 64)
            fw.writeUTF8String(1, f.path)
            fw.writeUInt32(2, f.crc)
            fw.writeUTF8String(3, f.down)
            fw.writeBool(4, f.ifExistThenUpdate)
            w.writeBytes(5, fw.data, emitDefault: true)
        }
        w.writeUTF8String(6, mainexeDown)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireUpdateData {
        let r = try RA2HTProtobufReader(data: data)
        var parsedFiles: [RA2HTWireUpdateFile] = []
        for fb in r.repeatedBytes(5) {
            let fr = try RA2HTProtobufReader(data: fb)
            parsedFiles.append(RA2HTWireUpdateFile(
                path: fr.gbString(1),
                crc: fr.uint32(2),
                down: fr.gbString(3),
                ifExistThenUpdate: fr.bool(4)
            ))
        }
        return RA2HTWireUpdateData(
            version: r.int32(1),
            verText: r.gbString(2),
            downloadURL: r.gbString(3),
            mapURL: r.gbString(4),
            files: parsedFiles,
            mainexeDown: r.gbString(6)
        )
    }
}

struct RA2HTWireRoomListItem: Equatable {
    var roomid: Int32 = 0
    var roomname: String = ""
    var mapname: String = ""
    var maptype: Int32 = 0
    var gamemode: Int32 = 0
    var roomtype: Int32 = 0
    var playersNum: Int32 = 1
    var maxPlayersNum: Int32 = 8
    var oldstyle: Int32 = 0
    var fakeroomid: Int32 = 0

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 128)
        w.writeInt32(1, roomid)
        w.writeUTF8String(2, roomname)
        w.writeUTF8String(3, mapname)
        w.writeInt32(4, maptype)
        w.writeInt32(5, gamemode)
        w.writeInt32(6, roomtype)
        w.writeInt32(7, playersNum)
        w.writeInt32(8, maxPlayersNum)
        w.writeInt32(9, oldstyle)
        w.writeInt32(10, fakeroomid)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireRoomListItem {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireRoomListItem(
            roomid: r.int32(1),
            roomname: r.gbString(2),
            mapname: r.gbString(3),
            maptype: r.int32(4),
            gamemode: r.int32(5),
            roomtype: r.int32(6),
            playersNum: r.int32(7, default: 1),
            maxPlayersNum: r.int32(8, default: 8),
            oldstyle: r.int32(9),
            fakeroomid: r.int32(10)
        )
    }
}

struct RA2HTWireRoomList: Equatable {
    var rooms: [RA2HTWireRoomListItem] = []
    var roomsvrid: Int32 = 1
    var dtime: Int64 = 0

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: rooms.count * 80 + 24)
        for item in rooms {
            w.writeBytes(1, item.encode(), emitDefault: true)
        }
        w.writeInt32(2, roomsvrid)
        w.writeInt64(3, dtime)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireRoomList {
        let r = try RA2HTProtobufReader(data: data)
        let items = try r.repeatedBytes(1).map { try RA2HTWireRoomListItem.decode($0) }
        return RA2HTWireRoomList(
            rooms: items,
            roomsvrid: r.int32(2),
            dtime: r.int64(3)
        )
    }

    /// Decodes `_304RoomList` from `NetBagReturn`, supporting both live HTPlatform RFC 1950 ZLIB
    /// `databytes` (`0x78 0x9C` / `0x78 0xDA` with empty `anyPayload`) and uncompressed `databytes` / `anyPayload`.
    static func decodeFromBagReturn(_ bagRet: RA2HTWireNetBagReturn) throws -> RA2HTWireRoomList {
        if !bagRet.databytes.isEmpty {
            if RA2HTZlibDecompressor.isRFC1950ZlibHeader(bagRet.databytes) {
                let inflated = try RA2HTZlibDecompressor.inflateZlib(bagRet.databytes)
                return try decode(inflated)
            }
            return try decode(bagRet.databytes)
        }
        return try decode(bagRet.anyPayload)
    }
}

struct RA2HTWireRoomPlayerInfo: Equatable {
    var uid: Int32 = 0
    var nick: String = ""
    var delay: Int32 = 0
    var card: String = ""
    var side: Int32 = 0
    var color: Int32 = 0
    var location: Int32 = -1
    var team: Int32 = 0
    var isready: Int32 = 0
    var isai: Int32 = 0
    var occupied: Int32 = 0
    var head: Int32 = 0
    var extratitle: Int32 = 0
    var extraint: Int32 = 0
    var headbadge: Int32 = 0
    var warning: String = ""
    var recentGameID: [Int32] = []
    var ip: Int32 = 0
    var ouid: Int32 = 0
    var acco: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 128)
        w.writeInt32(1, uid)
        w.writeUTF8String(2, nick)
        w.writeInt32(3, delay)
        w.writeUTF8String(4, card)
        w.writeInt32(5, side)
        w.writeInt32(6, color)
        w.writeInt32(7, location)
        w.writeInt32(8, team)
        w.writeInt32(9, isready)
        w.writeInt32(10, isai)
        w.writeInt32(11, occupied)
        w.writeInt32(12, head)
        w.writeInt32(13, extratitle)
        w.writeInt32(14, extraint)
        w.writeInt32(15, headbadge)
        w.writeUTF8String(16, warning)
        w.writePackedInt32(17, recentGameID)
        w.writeInt32(18, ip)
        w.writeInt32(19, ouid)
        w.writeUTF8String(20, acco)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireRoomPlayerInfo {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireRoomPlayerInfo(
            uid: r.int32(1),
            nick: r.gbString(2),
            delay: r.int32(3),
            card: r.gbString(4),
            side: r.int32(5),
            color: r.int32(6),
            location: r.int32(7),
            team: r.int32(8),
            isready: r.int32(9),
            isai: r.int32(10),
            occupied: r.int32(11),
            head: r.int32(12),
            extratitle: r.int32(13),
            extraint: r.int32(14),
            headbadge: r.int32(15),
            warning: r.gbString(16),
            recentGameID: try r.repeatedInt32(17),
            ip: r.int32(18),
            ouid: r.int32(19),
            acco: r.gbString(20)
        )
    }
}

struct RA2HTWireRoomInfo: Equatable {
    var roomid: Int32 = 0
    var password: String = ""
    var roomname: String = ""
    var gamemode: Int32 = 0
    var roomtype: Int32 = 0
    var map: String = ""
    var mapname: String = ""
    var maptype: Int32 = 0
    var params: [Int32] = RA2HTProtocolDefaults.defaultParams29
    var players: [RA2HTWireRoomPlayerInfo] = []
    var datatype: Int32 = 0
    var isInit: Bool = false
    var mapmaxplayers: Int32 = 8
    var isPublic: Bool = true
    var isStarted: Bool = false
    var announce: String = ""
    var oldstyle: Int32 = 0
    var fakeroomid: Int32 = 0

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 768)
        w.writeInt32(1, roomid)
        w.writeUTF8String(2, password)
        w.writeUTF8String(3, roomname)
        w.writeInt32(4, gamemode)
        w.writeInt32(5, roomtype)
        w.writeUTF8String(6, map)
        w.writeUTF8String(7, mapname)
        w.writeInt32(8, maptype)
        w.writePackedInt32(9, params)
        for p in players {
            w.writeBytes(10, p.encode(), emitDefault: true)
        }
        w.writeInt32(11, datatype)
        w.writeBool(12, isInit)
        w.writeInt32(13, mapmaxplayers)
        w.writeBool(14, isPublic)
        w.writeBool(15, isStarted)
        w.writeUTF8String(16, announce)
        w.writeInt32(17, oldstyle)
        w.writeInt32(18, fakeroomid)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireRoomInfo {
        let r = try RA2HTProtobufReader(data: data)
        let parsedPlayers = try r.repeatedBytes(10).map { try RA2HTWireRoomPlayerInfo.decode($0) }
        return RA2HTWireRoomInfo(
            roomid: r.int32(1),
            password: r.gbString(2),
            roomname: r.gbString(3),
            gamemode: r.int32(4),
            roomtype: r.int32(5),
            map: r.gbString(6),
            mapname: r.gbString(7),
            maptype: r.int32(8),
            params: try r.repeatedInt32(9),
            players: parsedPlayers,
            datatype: r.int32(11),
            isInit: r.bool(12),
            mapmaxplayers: (r.fields[13] != nil) ? r.int32(13) : 0,
            isPublic: r.bool(14),
            isStarted: r.bool(15),
            announce: r.gbString(16),
            oldstyle: r.int32(17),
            fakeroomid: r.int32(18)
        )
    }
}

struct RA2HTWireRoomEvent: Equatable {
    var eventid: Int32 = 0
    var eventtext: String = ""
    var eventint: Int32 = 0
    var eventtext2: String = ""
    var eventint2: String = ""
    var eventint3: Int32 = 0
    var eventint4: Int32 = 0
    var eventlong1: Int64 = 0
    var eventlong2: Int64 = 0
    var eventtext3: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 160)
        w.writeInt32(1, eventid)
        w.writeUTF8String(2, eventtext)
        w.writeInt32(3, eventint)
        w.writeUTF8String(4, eventtext2)
        w.writeUTF8String(5, eventint2)
        w.writeInt32(6, eventint3)
        w.writeInt32(7, eventint4)
        w.writeInt64(8, eventlong1)
        w.writeInt64(9, eventlong2)
        w.writeUTF8String(10, eventtext3)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireRoomEvent {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireRoomEvent(
            eventid: r.int32(1),
            eventtext: r.gbString(2),
            eventint: r.int32(3),
            eventtext2: r.gbString(4),
            eventint2: r.gbString(5),
            eventint3: r.int32(6),
            eventint4: r.int32(7),
            eventlong1: r.int64(8),
            eventlong2: r.int64(9),
            eventtext3: r.gbString(10)
        )
    }
}

struct RA2HTWireGameStartPlayer: Equatable {
    var nick: String = ""
    var side: Int32 = 0
    var color: Int32 = 0
    var location: Int32 = -1
    var team: Int32 = 0
    var isai: Int32 = 0
    var port: Int32 = 0
    var uid: Int32 = 0
    var ouid: Int32 = 0
    var acco: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 96)
        w.writeUTF8String(1, nick)
        w.writeInt32(2, side)
        w.writeInt32(3, color)
        w.writeInt32(4, location)
        w.writeInt32(5, team)
        w.writeInt32(6, isai)
        w.writeInt32(7, port)
        w.writeInt32(8, uid)
        w.writeInt32(9, ouid)
        w.writeUTF8String(10, acco)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireGameStartPlayer {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireGameStartPlayer(
            nick: r.gbString(1),
            side: r.int32(2),
            color: r.int32(3),
            location: r.int32(4),
            team: r.int32(5),
            isai: r.int32(6),
            port: r.int32(7),
            uid: r.int32(8),
            ouid: r.int32(9),
            acco: r.gbString(10)
        )
    }
}

struct RA2HTWireGameStart: Equatable {
    var map: String = ""
    var seed: Int32 = 0
    var gameMode: Int32 = 0
    var mapMode: Int32 = 0
    var tunnel: String = ""
    var params: [Int32] = RA2HTProtocolDefaults.defaultParams29
    var players: [RA2HTWireGameStartPlayer] = []
    var playerCount: Int32 = 0
    var aiPlayers: Int32 = 0
    var tunnelPort: Int32 = 0
    var ares: Int32 = 0
    var isSinglePlayer: Bool = false
    var gameID: Int32 = 0
    var oldstyle: Int32 = 0

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 512)
        w.writeUTF8String(1, map)
        w.writeInt32(2, seed)
        w.writeInt32(3, gameMode)
        w.writeInt32(4, mapMode)
        w.writeUTF8String(5, tunnel)
        w.writePackedInt32(6, params)
        for p in players {
            w.writeBytes(7, p.encode(), emitDefault: true)
        }
        w.writeInt32(8, playerCount)
        w.writeInt32(9, aiPlayers)
        w.writeInt32(10, tunnelPort)
        w.writeInt32(11, ares)
        w.writeBool(12, isSinglePlayer)
        w.writeInt32(13, gameID)
        w.writeInt32(14, oldstyle)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireGameStart {
        let r = try RA2HTProtobufReader(data: data)
        let parsedPlayers = try r.repeatedBytes(7).map { try RA2HTWireGameStartPlayer.decode($0) }
        return RA2HTWireGameStart(
            map: r.gbString(1),
            seed: r.int32(2),
            gameMode: r.int32(3),
            mapMode: r.int32(4),
            tunnel: r.gbString(5),
            params: try r.repeatedInt32(6),
            players: parsedPlayers,
            playerCount: r.int32(8),
            aiPlayers: r.int32(9),
            tunnelPort: r.int32(10),
            ares: r.int32(11),
            isSinglePlayer: r.bool(12),
            gameID: r.int32(13),
            oldstyle: r.int32(14)
        )
    }
}

struct RA2HTWireFriendChat: Equatable {
    var senddate: Int64 = 0
    var chatdata: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: chatdata.utf8.count + 16)
        w.writeInt64(1, senddate)
        w.writeUTF8String(2, chatdata)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireFriendChat {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireFriendChat(
            senddate: r.int64(1),
            chatdata: r.gbString(2)
        )
    }
}

struct RA2HTWireFriendInfo: Equatable {
    var uid: Int32 = 0
    var nick: String = ""
    var remark: String = ""
    var headimg: Int32 = 0
    var status: Int32 = 4
    var lastlogin: Int64 = 0
    var chats: [RA2HTWireFriendChat] = []
    var roomid: Int32 = 0
    var extraTitle: Int32 = 0
    var gatesid: String = ""

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: 160)
        w.writeInt32(1, uid)
        w.writeUTF8String(2, nick)
        w.writeUTF8String(3, remark)
        w.writeInt32(4, headimg)
        w.writeInt32(5, status)
        w.writeInt64(6, lastlogin)
        for ch in chats {
            w.writeBytes(7, ch.encode(), emitDefault: true)
        }
        w.writeInt32(8, roomid)
        w.writeInt32(9, extraTitle)
        w.writeUTF8String(10, gatesid)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireFriendInfo {
        let r = try RA2HTProtobufReader(data: data)
        let parsedChats = try r.repeatedBytes(7).map { try RA2HTWireFriendChat.decode($0) }
        return RA2HTWireFriendInfo(
            uid: r.int32(1),
            nick: r.gbString(2),
            remark: r.gbString(3),
            headimg: r.int32(4),
            status: r.int32(5),
            lastlogin: r.int64(6),
            chats: parsedChats,
            roomid: r.int32(8),
            extraTitle: r.int32(9),
            gatesid: r.gbString(10)
        )
    }
}

struct RA2HTWireFriendLists: Equatable {
    var friends: [RA2HTWireFriendInfo] = []
    var msgType: Int32 = 1

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: friends.count * 96 + 16)
        for f in friends {
            w.writeBytes(1, f.encode(), emitDefault: true)
        }
        w.writeInt32(2, msgType)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireFriendLists {
        let r = try RA2HTProtobufReader(data: data)
        let items = try r.repeatedBytes(1).map { try RA2HTWireFriendInfo.decode($0) }
        return RA2HTWireFriendLists(
            friends: items,
            msgType: r.int32(2)
        )
    }
}

struct RA2HTWireBlackUser: Equatable {
    var uid: Int32 = 0
    var nick: String = ""
}

struct RA2HTWireBlackLists: Equatable {
    var blackUsers: [RA2HTWireBlackUser] = []
    var msgType: Int32 = 1

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: blackUsers.count * 32 + 16)
        for u in blackUsers {
            var uw = RA2HTProtobufWriter(capacity: 32)
            uw.writeInt32(1, u.uid)
            uw.writeUTF8String(2, u.nick)
            w.writeBytes(1, uw.data, emitDefault: true)
        }
        w.writeInt32(2, msgType)
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireBlackLists {
        let r = try RA2HTProtobufReader(data: data)
        var users: [RA2HTWireBlackUser] = []
        for ub in r.repeatedBytes(1) {
            let ur = try RA2HTProtobufReader(data: ub)
            users.append(RA2HTWireBlackUser(uid: ur.int32(1), nick: ur.gbString(2)))
        }
        return RA2HTWireBlackLists(blackUsers: users, msgType: r.int32(2))
    }
}

struct RA2HTWireMapEntry: Equatable {
    var mapName: String = ""
    var mapFile: String = ""
    var rid: Int32 = 0
}

struct RA2HTWireMapData: Equatable {
    var msgType: Int32 = 1
    var mapLists: [RA2HTWireMapEntry] = []

    func encode() -> Data {
        var w = RA2HTProtobufWriter(capacity: mapLists.count * 64 + 16)
        w.writeInt32(1, msgType)
        for m in mapLists {
            var mw = RA2HTProtobufWriter(capacity: 64)
            mw.writeUTF8String(1, m.mapName)
            mw.writeUTF8String(2, m.mapFile)
            mw.writeInt32(3, m.rid)
            w.writeBytes(2, mw.data, emitDefault: true)
        }
        return w.data
    }

    static func decode(_ data: Data) throws -> RA2HTWireMapData {
        let r = try RA2HTProtobufReader(data: data)
        var items: [RA2HTWireMapEntry] = []
        for mb in r.repeatedBytes(2) {
            let mr = try RA2HTProtobufReader(data: mb)
            items.append(RA2HTWireMapEntry(
                mapName: mr.gbString(1),
                mapFile: mr.gbString(2),
                rid: mr.int32(3)
            ))
        }
        return RA2HTWireMapData(msgType: r.int32(1), mapLists: items)
    }
}

struct RA2HTWireMyInfo: Equatable {
    var nick: String = ""
    var vipexpire: Int64 = 0
    var svipexpire: Int64 = 0
    var experience: Int32 = 0
    var headimg: Int32 = 0
    var extratitle: Int32 = 0

    static func decode(_ data: Data) throws -> RA2HTWireMyInfo {
        let r = try RA2HTProtobufReader(data: data)
        return RA2HTWireMyInfo(
            nick: r.gbString(1),
            vipexpire: r.int64(2),
            svipexpire: r.int64(3),
            experience: r.int32(4),
            headimg: r.int32(5),
            extratitle: r.int32(6)
        )
    }
}
