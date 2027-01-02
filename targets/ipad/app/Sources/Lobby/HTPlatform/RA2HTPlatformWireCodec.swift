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

    static func encode(_ text: String) -> Data {
        guard !text.isEmpty else { return Data() }
        if let gbData = text.data(using: gb18030Encoding) {
            return gbData
        }
        return Data(text.utf8)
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
    #endif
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
    static let guestReady: Int32 = 35         // 0x23: valint1 = mySlotIndex(0..7), valint2 = 1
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
    static let disbandExtendFailed: Int32 = 18
    static let blacklistedOrKicked: Int32 = 19
    static let wrongPassword: Int32 = 21
    static let announcement: Int32 = 23
    static let expLimit: Int32 = 26
    static let disbandWarning: Int32 = 28
    static let mapDisabled: Int32 = 29
}

enum RA2HTProtocolDefaults {
    /// Numeric protocol revision `50` (`0x32`) initialized in `HTEsport.Client 1.1.1.0` (`0x5154e2`),
    /// serialized via `Int32.ToString()` into `NetBag.clientver` (`0x52a27a`) and `c2g_CreateRoom.hostVer` (`0x50e9fe`).
    static let clientVersionString = "50"
    static let clientProtocolVersion: Int32 = 50
    static let ra2mpKeyPrefix = "159-*3PL"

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
