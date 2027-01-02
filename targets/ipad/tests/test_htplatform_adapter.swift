import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if !RA2_HT_ADAPTER_TEST_COMPILED
// Self-bootstrapping entry so `swift targets/ipad/tests/test_htplatform_adapter.swift`
// compiles `RA2MixArchive.c` via `clang -std=c11`, stages this file as `main.swift`,
// and links all pure-Foundation Bridge, Lobby, and HTPlatform adapter modules into a
// standalone test binary without requiring UIKit.
func bootstrapAndRunHTPlatformAdapterTests() -> Never {
    let testFileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let ipadDirURL = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let repoRootURL = ipadDirURL.deletingLastPathComponent().deletingLastPathComponent()
    let mixHeaderURL = ipadDirURL.appendingPathComponent("app/Sources/Lobby/RA2MixArchive.h")
    let mixCSourceURL = ipadDirURL.appendingPathComponent("app/Sources/Lobby/RA2MixArchive.c")
    let sourceRelPaths = [
        "app/Sources/Bridge/RA2BridgeCore.swift",
        "app/Sources/Bridge/RA2BridgeSession.swift",
        "app/Sources/Lobby/RA2LobbyModels.swift",
        "app/Sources/Lobby/RA2LobbyAdapter.swift",
        "app/Sources/Lobby/RA2SpawnIniBuilder.swift",
        "app/Sources/Lobby/RA2UDPTunnelRelay.swift",
        "app/Sources/Lobby/RA2MapPreview.swift",
        "app/Sources/Lobby/RA2MixCatalog.swift",
        "app/Sources/Lobby/RA2EmbeddedBridgeServer.swift",
        "app/Sources/Lobby/RA2BridgeLobbyAdapter.swift",
        "app/Sources/Lobby/HTPlatform/RA2HTPlatformModels.swift",
        "app/Sources/Lobby/HTPlatform/RA2HTPlatformWireCodec.swift",
        "app/Sources/Lobby/HTPlatform/RA2HTPlatformLobbyAdapter.swift",
        "app/Sources/Lobby/RA2HTPlatformViewModel.swift"
    ]

    let fm = FileManager.default
    for requiredCFile in [mixHeaderURL, mixCSourceURL] {
        guard fm.fileExists(atPath: requiredCFile.path) else {
            FileHandle.standardError.write(Data("missing C source file: \(requiredCFile.path)\n".utf8))
            exit(2)
        }
    }

    var sourceURLs: [URL] = []
    for rel in sourceRelPaths {
        let url = ipadDirURL.appendingPathComponent(rel)
        guard fm.fileExists(atPath: url.path) else {
            FileHandle.standardError.write(Data("missing Swift source file: \(url.path)\n".utf8))
            exit(2)
        }
        sourceURLs.append(url)
    }

    let tempDir = fm.temporaryDirectory.appendingPathComponent(
        "ra2-htplatform-test-\(UUID().uuidString)",
        isDirectory: true
    )
    do {
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    } catch {
        FileHandle.standardError.write(Data("failed to create temp dir: \(error)\n".utf8))
        exit(2)
    }
    defer {
        try? fm.removeItem(at: tempDir)
    }

    let mixObjURL = tempDir.appendingPathComponent("RA2MixArchive.o")
    let cCompileProc = Process()
    let cArgs = [
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-O2",
        "-c", mixCSourceURL.path,
        "-o", mixObjURL.path
    ]
    if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
        cCompileProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        cCompileProc.arguments = ["clang"] + cArgs
    } else {
        cCompileProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        cCompileProc.arguments = ["clang"] + cArgs
    }
    do {
        try cCompileProc.run()
        cCompileProc.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("failed to invoke clang: \(error)\n".utf8))
        exit(2)
    }
    if cCompileProc.terminationStatus != 0 {
        exit(cCompileProc.terminationStatus)
    }

    let mainSwiftURL = tempDir.appendingPathComponent("main.swift")
    let binURL = tempDir.appendingPathComponent("test_htplatform_adapter_bin")
    do {
        try fm.copyItem(at: testFileURL, to: mainSwiftURL)
    } catch {
        FileHandle.standardError.write(Data("failed to stage main.swift: \(error)\n".utf8))
        exit(2)
    }

    let compilerArgs = [
        "-swift-version", "5",
        "-DRA2_HT_ADAPTER_TEST_COMPILED",
        "-import-objc-header", mixHeaderURL.path
    ] + sourceURLs.map { $0.path } + [
        mixObjURL.path,
        mainSwiftURL.path,
        "-o", binURL.path
    ]

    let compileProc = Process()
    if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compileProc.arguments = ["swiftc"] + compilerArgs
    } else {
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compileProc.arguments = ["swiftc"] + compilerArgs
    }
    do {
        try compileProc.run()
        compileProc.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("failed to invoke swiftc: \(error)\n".utf8))
        exit(2)
    }
    if compileProc.terminationStatus != 0 {
        exit(compileProc.terminationStatus)
    }

    let runProc = Process()
    runProc.executableURL = binURL
    runProc.environment = ProcessInfo.processInfo.environment.merging([
        "RA2_IPAD_DIR_PATH": ipadDirURL.path,
        "RA2_REPO_ROOT_PATH": repoRootURL.path
    ]) { _, new in new }
    do {
        try runProc.run()
        runProc.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("failed to run test binary: \(error)\n".utf8))
        exit(2)
    }
    try? fm.removeItem(at: tempDir)
    exit(runProc.terminationStatus)
}

bootstrapAndRunHTPlatformAdapterTests()

#else

private var passCount = 0
private var failureLabels: [String] = []

private func check(_ condition: Bool, _ label: String) {
    if condition {
        passCount += 1
        print("PASS: \(label)")
    } else {
        failureLabels.append(label)
        print("FAIL: \(label)")
    }
    fflush(stdout)
}

private func pumpMainRunLoop(for duration: TimeInterval) {
    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
}

private func waitUntil(timeout: TimeInterval = 6.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !predicate() && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return predicate()
}

private func makeTempDir(_ prefix: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func containsCJKOrFullwidth(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
        let v = scalar.value
        if (v >= 0x2E80 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x3000 && v <= 0x303F)
            || (v >= 0xFF00 && v <= 0xFFEF)
            || (v >= 0x20000 && v <= 0x2FA1F)
        {
            return true
        }
    }
    return false
}

// MARK: - 1. Source Boundary & Zero-CJK / Zero-UIKit Audit

private func testSourceBoundaryAndZeroCJKAudit() {
    guard let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] else {
        check(false, "RA2_IPAD_DIR_PATH environment variable provided")
        return
    }
    let htDir = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
        .appendingPathComponent("app/Sources/Lobby/HTPlatform", isDirectory: true)
    let expectedFiles = [
        "RA2HTPlatformModels.swift",
        "RA2HTPlatformWireCodec.swift",
        "RA2HTPlatformLobbyAdapter.swift"
    ]
    let forbiddenCorner = "corner" + "Radius"
    let forbiddenBorder = "border" + "Width"

    for fname in expectedFiles {
        let url = htDir.appendingPathComponent(fname)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            check(false, "\(fname) exists and is valid UTF-8")
            continue
        }
        check(!containsCJKOrFullwidth(text), "\(fname) contains 0 CJK or fullwidth characters")
        check(!text.contains("import UIKit"), "\(fname) is pure Foundation with 0 UIKit imports")
        check(
            !text.contains(forbiddenCorner) && !text.contains(forbiddenBorder),
            "\(fname) contains 0 custom layer border/corner substrings"
        )
    }
}

// MARK: - 2. Wire Codec, GB18030, HP-Socket Framing, .ra2mp & MakeSpawn Unit Tests

private func testWireCodecFramingRA2MPAndSpawnSynthesis() {
    // 2.1 FIPS 180-4 SHA-1 & SHA-256 vectors
    check(
        RA2HTCrypto.sha1Hex(Data("abc".utf8)) == "a9993e364706816aba3e25717850c26c9cd0d89d",
        "RA2HTCrypto.sha1Hex matches FIPS 180-4 test vector"
    )
    check(
        RA2HTCrypto.sha256Hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "RA2HTCrypto.sha256Hex matches FIPS 180-4 test vector"
    )

    // 2.2 UTF-8 primary wire decoding with GB_18030_2000 / GBK legacy fallback (constructed via Unicode escapes)
    let cnMapTitle = "\u{51b0}\u{5929}\u{96ea}\u{5730} [8]" // GB2312: B1 F9 CC EC D1 A9 B5 D8 20 5B 38 5D
    let gbEncoded = RA2HTGB18030Codec.encode(cnMapTitle)
    let utf8MapBytes = Data(cnMapTitle.utf8)
    let expectedPrefix = Data([0xB1, 0xF9, 0xCC, 0xEC, 0xD1, 0xA9, 0xB5, 0xD8])
    check(
        gbEncoded.prefix(8) == expectedPrefix
            && RA2HTGB18030Codec.decode(utf8MapBytes) == cnMapTitle
            && RA2HTGB18030Codec.decode(gbEncoded) == cnMapTitle,
        "RA2HTGB18030Codec decodes valid UTF-8 wire bytes first and falls back cleanly to legacy GB2312/GB18030 bytes"
    )

    // 2.2b Live UTF-8 vs legacy GBK dual-encoding regression for "password error" (code 0), room names, and nicknames
    let cnPasswordError = "\u{5bc6}\u{7801}\u{9519}\u{8bef}"
    let liveUTF8PwdErrBytes = Data([0xE5, 0xAF, 0x86, 0xE7, 0xA0, 0x81, 0xE9, 0x94, 0x99, 0xE8, 0xAF, 0xAF])
    let legacyGBKPwdErrBytes = Data([0xC3, 0xDC, 0xC2, 0xEB, 0xB4, 0xED, 0xCE, 0xF3])
    check(
        Data(cnPasswordError.utf8) == liveUTF8PwdErrBytes
            && RA2HTGB18030Codec.encode(cnPasswordError) == legacyGBKPwdErrBytes
            && RA2HTGB18030Codec.isValidUTF8(liveUTF8PwdErrBytes)
            && !RA2HTGB18030Codec.isValidUTF8(legacyGBKPwdErrBytes)
            && RA2HTGB18030Codec.decode(liveUTF8PwdErrBytes) == cnPasswordError
            && RA2HTGB18030Codec.decode(legacyGBKPwdErrBytes) == cnPasswordError,
        "RA2HTGB18030Codec decodes both 12-byte live UTF-8 and 8-byte GBK password-error payloads without 0xe780b5 Mojibake"
    )

    let utf8LoginRejectWire = RA2HTWireLoginReturn(
        loginres: RA2HTWireLoginReturn.resultPasswordError,
        restext: cnPasswordError
    ).encode()
    var gbkLoginRejectWriter = RA2HTProtobufWriter()
    gbkLoginRejectWriter.writeInt32(1, RA2HTWireLoginReturn.resultPasswordError)
    gbkLoginRejectWriter.writeGBString(2, cnPasswordError)
    let decodedUTF8Reject = try! RA2HTWireLoginReturn.decode(utf8LoginRejectWire)
    let decodedGBKReject = try! RA2HTWireLoginReturn.decode(gbkLoginRejectWriter.data)
    let translatedUTF8Reject = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: decodedUTF8Reject.loginres,
        rawRestext: decodedUTF8Reject.restext,
        fallback: "fallback"
    )
    let translatedGBKReject = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: decodedGBKReject.loginres,
        rawRestext: decodedGBKReject.restext,
        fallback: "fallback"
    )
    check(
        utf8LoginRejectWire.range(of: liveUTF8PwdErrBytes) != nil
            && gbkLoginRejectWriter.data.range(of: legacyGBKPwdErrBytes) != nil
            && decodedUTF8Reject.restext == cnPasswordError
            && decodedGBKReject.restext == cnPasswordError
            && translatedUTF8Reject == "Sign-in failed: incorrect HTPlatform username or password."
            && translatedGBKReject == "Sign-in failed: incorrect HTPlatform username or password."
            && !translatedUTF8Reject.contains("0xe780b5")
            && !containsCJKOrFullwidth(translatedUTF8Reject)
            && !containsCJKOrFullwidth(translatedGBKReject),
        "g2c_LoginReturn(code=0) decodes both UTF-8 and GBK restext and maps to clear pure-English password error message"
    )

    let cnRoomTitle = "\u{9e3f}\u{56fe}\u{6df7}\u{6218}\u{623f}"
    let cnNickAlpha = "\u{6307}\u{6325}\u{5b98}Alpha"
    let cnRemark = "\u{4e3b}\u{529b}\u{961f}\u{53cb}"
    let utf8CreateRoomWire = RA2HTWireCreateRoomRequest(roomname: cnRoomTitle, map: "0123456789abcdef0123456789abcdef01234567").encode()
    let utf8SetNickWire = RA2HTWireChangeParam(key: RA2HTGlobalOpKey.setNickname, valstr: cnNickAlpha).encode()

    var gbkRoomItemW = RA2HTProtobufWriter()
    gbkRoomItemW.writeInt32(1, 3099)
    gbkRoomItemW.writeGBString(2, cnRoomTitle)
    gbkRoomItemW.writeGBString(3, cnMapTitle)
    gbkRoomItemW.writeInt32(10, 68888)
    let decodedGBKRoomItem = try! RA2HTWireRoomListItem.decode(gbkRoomItemW.data)
    let utf8RoomItemWire = RA2HTWireRoomListItem(roomid: 3099, roomname: cnRoomTitle, mapname: cnMapTitle, fakeroomid: 68888).encode()
    let decodedUTF8RoomItem = try! RA2HTWireRoomListItem.decode(utf8RoomItemWire)

    var gbkPlayerW = RA2HTProtobufWriter()
    gbkPlayerW.writeInt32(1, 10001)
    gbkPlayerW.writeGBString(2, cnNickAlpha)
    var gbkRoomInfoW = RA2HTProtobufWriter()
    gbkRoomInfoW.writeInt32(1, 3099)
    gbkRoomInfoW.writeGBString(3, cnRoomTitle)
    gbkRoomInfoW.writeGBString(7, cnMapTitle)
    gbkRoomInfoW.writeBytes(10, gbkPlayerW.data, emitDefault: true)
    let decodedGBKRoomInfo = try! RA2HTWireRoomInfo.decode(gbkRoomInfoW.data)

    var gbkFriendW = RA2HTProtobufWriter()
    gbkFriendW.writeInt32(1, 10002)
    gbkFriendW.writeGBString(2, cnNickAlpha)
    gbkFriendW.writeGBString(3, cnRemark)
    let decodedGBKFriend = try! RA2HTWireFriendInfo.decode(gbkFriendW.data)
    let utf8FriendWire = RA2HTWireFriendInfo(uid: 10002, nick: cnNickAlpha, remark: cnRemark).encode()
    let decodedUTF8Friend = try! RA2HTWireFriendInfo.decode(utf8FriendWire)

    check(
        utf8CreateRoomWire.range(of: Data(cnRoomTitle.utf8)) != nil
            && utf8SetNickWire.range(of: Data(cnNickAlpha.utf8)) != nil
            && utf8RoomItemWire.range(of: Data(cnRoomTitle.utf8)) != nil
            && utf8FriendWire.range(of: Data(cnNickAlpha.utf8)) != nil
            && decodedUTF8RoomItem.roomname == cnRoomTitle
            && decodedUTF8RoomItem.mapname == cnMapTitle
            && decodedGBKRoomItem.roomname == cnRoomTitle
            && decodedGBKRoomItem.mapname == cnMapTitle
            && decodedGBKRoomInfo.roomname == cnRoomTitle
            && decodedGBKRoomInfo.mapname == cnMapTitle
            && decodedGBKRoomInfo.players.first?.nick == cnNickAlpha
            && decodedUTF8Friend.nick == cnNickAlpha
            && decodedUTF8Friend.remark == cnRemark
            && decodedGBKFriend.nick == cnNickAlpha
            && decodedGBKFriend.remark == cnRemark,
        "CreateRoom, SetNick, _304RoomList, _302RoomInfo, and _308FriendInfo encode UTF-8 and decode both UTF-8 and GBK room names/nicknames"
    )

    // 2.3 HP-Socket 4-byte Little-Endian framing (1-byte fragmentation, coalescing & error bounds)
    let p1 = Data([0x10, 0x20, 0x30])
    let p2 = Data(repeating: 0xAB, count: 1025)
    let p3 = Data("HTPlatformFrame3".utf8)
    let f1 = try! RA2HTPackFrameCodec.encodeFrame(p1)
    let f2 = try! RA2HTPackFrameCodec.encodeFrame(p2)
    let f3 = try! RA2HTPackFrameCodec.encodeFrame(p3)
    check(
        f1.prefix(4) == Data([0x03, 0x00, 0x00, 0x00]),
        "RA2HTPackFrameCodec writes 4-byte Little-Endian length header with PackHeaderFlag=0x0000"
    )

    let combinedStream = f1 + f2 + f3
    let fragDecoder = RA2HTFrameStreamDecoder()
    var recoveredFrag: [Data] = []
    for byte in combinedStream {
        let out = try! fragDecoder.feed(Data([byte]))
        recoveredFrag.append(contentsOf: out)
    }
    check(
        recoveredFrag == [p1, p2, p3] && fragDecoder.bufferedByteCount == 0,
        "RA2HTFrameStreamDecoder reassembles frames across 1-byte fragmented TCP reads"
    )

    let coalescedDecoder = RA2HTFrameStreamDecoder()
    let recoveredCoalesced = try! coalescedDecoder.feed(combinedStream)
    check(
        recoveredCoalesced == [p1, p2, p3],
        "RA2HTFrameStreamDecoder splits multiple coalesced frames in a single TCP chunk"
    )

    var rejectedEmpty = false
    var rejectedOversize = false
    var rejectedFlagBits = false
    do { _ = try RA2HTPackFrameCodec.encodeFrame(Data()) } catch RA2HTWireError.emptyFrame { rejectedEmpty = true } catch {}
    do { _ = try RA2HTPackFrameCodec.encodeFrame(Data(count: 262_145)) } catch RA2HTWireError.frameTooLarge { rejectedOversize = true } catch {}
    do {
        let badHeader = Data([0x04, 0x00, 0x40, 0x00, 1, 2, 3, 4]) // flag bit 22 set
        _ = try RA2HTFrameStreamDecoder().feed(badHeader)
    } catch RA2HTWireError.invalidHeaderFlags {
        rejectedFlagBits = true
    } catch {}
    check(
        rejectedEmpty && rejectedOversize && rejectedFlagBits,
        "HP-Socket framing rejects 0-byte frames, >256 KiB frames, and non-zero PackHeaderFlag bits"
    )

    // 2.4 Protobuf primitives (negative int32 two's-complement, ZigZag, fixed32/64, packed int32, Any)
    var w = RA2HTProtobufWriter()
    w.writeInt32(1, -1)
    w.writeInt32(2, Int32.min)
    w.writeInt64(3, -9_000_000_000)
    w.writeSInt32(4, -12345)
    w.writeSInt64(5, -9876543210)
    w.writeFixed32(6, 0xDEAD_BEEF)
    w.writeFixed64(7, 0x0123_4567_89AB_CDEF)
    w.writePackedInt32(8, [-1, 0, 1, 10000, -42])
    w.writeInt32(99, 777) // unknown extra field

    let r = try! RA2HTProtobufReader(data: w.data)
    let packedArr = try! r.repeatedInt32(8)
    check(
        r.int32(1) == -1
            && r.int32(2) == Int32.min
            && r.int64(3) == -9_000_000_000
            && r.sint32(4) == -12345
            && r.sint64(5) == -9876543210
            && r.fixed32(6) == 0xDEAD_BEEF
            && r.fixed64(7) == 0x0123_4567_89AB_CDEF
            && packedArr == [-1, 0, 1, 10000, -42],
        "RA2HTProtobufWriter/Reader round-trips negative int32/int64, ZigZag sint32/64, fixed32/64, and packed repeated int32"
    )

    // NetBag + c2g_ChangeParam + NetBagReturn + g2c_LoginReturn (UTF-8 DynamicData + GB18030 nick)
    let cp = RA2HTWireChangeParam(
        key: RA2HTRoomMutationKey.changeMap,
        valint1: 8,
        valstr: "0123456789abcdef0123456789abcdef01234567",
        isPublic: true,
        valstr2: cnMapTitle,
        isStarted: false
    )
    let bag = RA2HTWireNetBag(
        mtype: RA2HTOpcode.c2gChangeParamRoom,
        uid: 10001,
        token: Data("tok-xyz".utf8),
        timestamp: 1_798_780_000,
        anyTypeName: "c2g_ChangeParam",
        anyPayload: cp.encode()
    )
    let decodedBag = try! RA2HTWireNetBag.decode(bag.encode())
    let decodedCP = try! RA2HTWireChangeParam.decode(decodedBag.anyPayload)
    check(
        decodedBag.mtype == 102
            && decodedBag.uid == 10001
            && decodedBag.clientVersion == "50"
            && decodedBag.anyTypeName == "c2g_ChangeParam"
            && decodedCP.key == 36
            && decodedCP.valint1 == 8
            && decodedCP.valstr2 == cnMapTitle
            && decodedCP.isPublic == true,
        "NetBag + google.protobuf.Any + c2g_ChangeParam round-trips GB18030, clientver=\"50\", and metadata fields"
    )

    // 2.4b Live auth wire parity: RFC 1321 MD5(UTF-8(password)) lowercase hex, clientver="50", hostVer=50, and restext error mapping
    let utf8PwdText = "Pass\u{7ea2}\u{8b66}123"
    let expectedUTF8PwdMD5 = RA2HTCrypto.md5Hex(Data(utf8PwdText.utf8))
    let legacyGBPwdMD5 = RA2HTCrypto.md5Hex(RA2HTGB18030Codec.encode(utf8PwdText))
    check(
        RA2HTCrypto.md5Hex(Data()) == "d41d8cd98f00b204e9800998ecf8427e"
            && RA2HTCrypto.md5Hex(Data("abc".utf8)) == "900150983cd24fb0d6963f7d28e17f72"
            && RA2HTCrypto.md5Hex(Data("123456".utf8)) == "e10adc3949ba59abbe56e057f20f883e"
            && RA2HTCrypto.passwordWireMD5Hex("123456") == "e10adc3949ba59abbe56e057f20f883e"
            && RA2HTCrypto.passwordWireMD5Hex("E10ADC3949BA59ABBE56E057F20F883E") == "e10adc3949ba59abbe56e057f20f883e"
            && RA2HTCrypto.passwordWireMD5Hex(utf8PwdText) == expectedUTF8PwdMD5
            && expectedUTF8PwdMD5 != legacyGBPwdMD5
            && expectedUTF8PwdMD5.utf8.count == 32,
        "RA2HTCrypto.md5Hex and passwordWireMD5Hex match HTEsport.Client 0x52e080 32-char lowercase MD5(UTF-8(password))"
    )

    let defaultLoginReq = RA2HTWireLoginRequest(
        username: "commander_alpha",
        password: RA2HTCrypto.passwordWireMD5Hex("123456")
    )
    let defaultCreateReq = RA2HTWireCreateRoomRequest(roomname: "TestRoom", map: "0123456789abcdef0123456789abcdef01234567")
    check(
        RA2HTProtocolDefaults.clientVersionString == "50"
            && RA2HTProtocolDefaults.clientProtocolVersion == 50
            && defaultCreateReq.hostVer == 50
            && defaultLoginReq.sku.isEmpty
            && defaultLoginReq.system == 0
            && defaultLoginReq.password == "e10adc3949ba59abbe56e057f20f883e",
        "RA2HTProtocolDefaults uses numeric protocol revision 50 for NetBag.clientver and c2g_CreateRoom.hostVer"
    )

    let genericUnauthMsg = RA2LobbyError.unauthorized.localizedDescription
    let errWrongPwd = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: 0,
        rawRestext: "\u{8d26}\u{53f7}\u{6216}\u{5bc6}\u{7801}\u{9519}\u{8bef}",
        fallback: "fallback"
    )
    let errOutdatedVer = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: 0,
        rawRestext: "\u{5ba2}\u{6237}\u{7aef}\u{7248}\u{672c}\u{8fc7}\u{4f4e}\u{ff0c}\u{8bf7}\u{66f4}\u{65b0}",
        fallback: "fallback"
    )
    let errNoSuchUser = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: 0,
        rawRestext: "\u{8be5}\u{7528}\u{6237}\u{4e0d}\u{5b58}\u{5728}",
        fallback: "fallback"
    )
    let errAsciiCustom = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: 0,
        rawRestext: "Invalid client signature",
        fallback: "fallback"
    )
    let errUnknownNonAscii = RA2HTPlatformLobbyAdapter.translateLoginRejectionToEnglish(
        code: 0,
        rawRestext: "\u{672a}\u{77e5}\u{5f02}\u{5e38}",
        fallback: "fallback"
    )
    check(
        errWrongPwd == "Sign-in failed: incorrect HTPlatform username or password."
            && errOutdatedVer.contains("version is outdated")
            && errNoSuchUser.contains("does not exist")
            && errAsciiCustom == "Sign-in failed: Invalid client signature"
            && errUnknownNonAscii.contains("server detail 0x")
            && ![errWrongPwd, errOutdatedVer, errNoSuchUser, errAsciiCustom, errUnknownNonAscii].contains(genericUnauthMsg)
            && ![errWrongPwd, errOutdatedVer, errNoSuchUser, errAsciiCustom, errUnknownNonAscii].contains(where: { containsCJKOrFullwidth($0) }),
        "translateLoginRejectionToEnglish maps GB2312/ASCII restext to specific pure-English diagnostics without generic .unauthorized"
    )

    let dyn = RA2HTWireDynamicData(
        voiceIP: "127.0.0.1",
        voicePort: 9988,
        downHead: "https://cdn.example.invalid/head/",
        jsonBytes: Data("{\"mapBaseURL\":\"http://127.0.0.1:18080/maps/\"}".utf8)
    )
    let loginRet = RA2HTWireLoginReturn(
        loginres: 1,
        restext: "OK",
        tokenBytes: Data("mock-token".utf8),
        uid: 10001,
        vipexpire: 1_924_905_600,
        experience: 2500,
        nick: "\u{6307}\u{6325}\u{5b98}Alpha",
        headimg: 3,
        dynamicData: dyn
    )
    let bagRet = RA2HTWireNetBagReturn(
        mtype: RA2HTOpcode.g2cLoginReturn,
        anyTypeName: "g2c_LoginReturn",
        anyPayload: loginRet.encode(),
        extra: -1
    )
    let decodedRet = try! RA2HTWireNetBagReturn.decode(bagRet.encode())
    let decodedLogin = try! RA2HTWireLoginReturn.decode(decodedRet.anyPayload)
    check(
        decodedRet.mtype == 301
            && decodedRet.extra == -1
            && decodedLogin.uid == 10001
            && decodedLogin.nick == "\u{6307}\u{6325}\u{5b98}Alpha"
            && decodedLogin.dynamicData.downHead == "https://cdn.example.invalid/head/",
        "NetBagReturn + g2c_LoginReturn preserves negative extra=-1, GB18030 nick, and UTF-8 DynamicData strings"
    )

    // 2.5 .ra2mp custom map encryption/decryption (both Stored method=0 and DEFLATE method=8)
    let sampleMapData = Data("[Basic]\r\nName=Test RA2MP\r\nMaxPlayer=4\r\n".utf8)
    let packedRA2MP = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "custom_duel_4p",
        mapData: sampleMapData,
        mapTitle: "Test RA2MP"
    )
    let unpackedRA2MP = try! RA2HTRA2MPArchiveCodec.unpackArchive(
        mapId: "custom_duel_4p",
        archiveData: packedRA2MP
    )
    check(
        packedRA2MP.prefix(6) == Data("RA2MP1".utf8)
            && unpackedRA2MP["custom_duel_4p.map"] == sampleMapData,
        "RA2HTRA2MPArchiveCodec packs and unpacks 159-*3PL XOR-encrypted .ra2mp archives"
    )

    // 2.5b Live _304RoomList RFC 1950 ZLIB databytes (stored 0x7801, fixed Huffman 0x789c, dynamic Huffman 0x78da) & Adler-32 check
    let liveRoomList = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(
                roomid: 3001,
                roomname: "\u{9e3f}\u{56fe}\u{6df7}\u{6218}\u{623f}",
                mapname: "\u{51b0}\u{5929}\u{96ea}\u{5730} [8]",
                maptype: 1,
                gamemode: 0,
                roomtype: 0,
                playersNum: 5,
                maxPlayersNum: 8,
                oldstyle: 0,
                fakeroomid: 61234
            ),
            RA2HTWireRoomListItem(
                roomid: 3002,
                roomname: "YR Classic 2v2",
                mapname: "Tour of Egypt [6]",
                maptype: 1,
                gamemode: 1,
                roomtype: 0x200,
                playersNum: 2,
                maxPlayersNum: 4,
                oldstyle: 1,
                fakeroomid: 61235
            )
        ],
        roomsvrid: 0,
        dtime: 0
    )
    let rawRoomListProtobuf = liveRoomList.encode()

    // Construct a valid RFC 1950 ZLIB stream (0x78 0x01 + BFINAL=1,BTYPE=00 + LEN/NLEN + payload + BE Adler-32)
    var storedZlibRoomList = Data([0x78, 0x01, 0x01])
    let rlLen16 = UInt16(rawRoomListProtobuf.count)
    let rlNlen16 = rlLen16 ^ 0xFFFF
    storedZlibRoomList.append(UInt8(rlLen16 & 0xFF))
    storedZlibRoomList.append(UInt8(rlLen16 >> 8))
    storedZlibRoomList.append(UInt8(rlNlen16 & 0xFF))
    storedZlibRoomList.append(UInt8(rlNlen16 >> 8))
    storedZlibRoomList.append(rawRoomListProtobuf)
    let rlAdler = RA2HTZlibDecompressor.adler32(rawRoomListProtobuf)
    storedZlibRoomList.append(UInt8((rlAdler >> 24) & 0xFF))
    storedZlibRoomList.append(UInt8((rlAdler >> 16) & 0xFF))
    storedZlibRoomList.append(UInt8((rlAdler >> 8) & 0xFF))
    storedZlibRoomList.append(UInt8(rlAdler & 0xFF))

    let liveBag304Zlib = RA2HTWireNetBagReturn(
        mtype: RA2HTOpcode.r2gRoomList,
        databytes: storedZlibRoomList
    )
    let liveBag304RawDatabytes = RA2HTWireNetBagReturn(
        mtype: RA2HTOpcode.r2gRoomList,
        databytes: rawRoomListProtobuf
    )
    let liveBag304AnyFallback = RA2HTWireNetBagReturn(
        mtype: RA2HTOpcode.r2gRoomList,
        anyTypeName: "r2g_roomlist",
        anyPayload: rawRoomListProtobuf
    )
    // Python-generated RFC 1950 zlib vectors (0x78 0x9C level 6 & 0x78 0xDA level 9)
    let pyFixedZlib = Data([
        0x78, 0x9c, 0xf3, 0x08, 0x09, 0xc8, 0x49, 0x2c, 0x49, 0xcb, 0x2f, 0xca, 0x8d, 0xca, 0xc9, 0x4c,
        0x0a, 0x49, 0x2d, 0x2e, 0x51, 0xf4, 0xc0, 0x14, 0x02, 0x00, 0x19, 0x5e, 0x0e, 0x67
    ])
    let inflatedFixedText = String(data: (try? RA2HTZlibDecompressor.inflateZlib(pyFixedZlib)) ?? Data(), encoding: .utf8)

    let pyBestZlib = Data([
        0x78, 0xda, 0x73, 0xa9, 0xcc, 0x4b, 0xcc, 0xcd, 0x4c, 0xf6, 0x28, 0x4d, 0x4b, 0xcb, 0x4d, 0xcc,
        0x0b, 0xca, 0xcf, 0xcf, 0xf5, 0xc9, 0x2c, 0x2e, 0x09, 0x4b, 0x4d, 0x2e, 0xc9, 0x2f, 0xd2, 0x75,
        0x19, 0x95, 0xa4, 0x44, 0x52, 0x41, 0x51, 0x49, 0x59, 0x45, 0x55, 0x4d, 0x5d, 0x43, 0x53, 0x4b,
        0x5b, 0x47, 0x57, 0x4f, 0xdf, 0xc0, 0xd0, 0xc8, 0xd8, 0xc4, 0xd4, 0xcc, 0xdc, 0xc2, 0xd2, 0xca,
        0xda, 0xc6, 0xd6, 0xce, 0xde, 0xc1, 0xd1, 0xc9, 0xd9, 0xc5, 0xd5, 0xcd, 0xdd, 0xc3, 0xd3, 0xcb,
        0xdb, 0xc7, 0xd7, 0xcf, 0x3f, 0x20, 0x30, 0x28, 0x38, 0x24, 0x34, 0x2c, 0x3c, 0x22, 0x32, 0x2a,
        0x3a, 0x26, 0x36, 0x2e, 0x1e, 0x00, 0x0d, 0xc5, 0x98, 0x85
    ])
    var expectedBestBytes = Data()
    for _ in 0..<12 { expectedBestBytes.append(Data("DynamicHuffmanRoomListVector-".utf8)) }
    for b in UInt8(32)..<UInt8(96) { expectedBestBytes.append(b) }
    let inflatedBestBytes = try? RA2HTZlibDecompressor.inflateZlib(pyBestZlib)

    var corruptedAdlerRejected = false
    var badZlib = storedZlibRoomList
    badZlib[badZlib.count - 1] ^= 0xFF
    do {
        _ = try RA2HTZlibDecompressor.inflateZlib(badZlib)
    } catch RA2HTWireError.malformedCompressedPayload {
        corruptedAdlerRejected = true
    } catch {}

    check(
        (try? RA2HTWireRoomList.decodeFromBagReturn(liveBag304Zlib)) == liveRoomList
            && (try? RA2HTWireRoomList.decodeFromBagReturn(liveBag304RawDatabytes)) == liveRoomList
            && (try? RA2HTWireRoomList.decodeFromBagReturn(liveBag304AnyFallback)) == liveRoomList
            && inflatedFixedText == "HTPlatformZlibTest!HTPlatformZlibTest!"
            && inflatedBestBytes == expectedBestBytes
            && corruptedAdlerRejected,
        "RA2HTZlibDecompressor & RA2HTWireRoomList.decodeFromBagReturn inflate RFC 1950 ZLIB databytes, verify Adler-32, and preserve Any fallback"
    )

    let defaultUpd = RA2HTWireUpdateData()
    let defaultCfg = RA2HTPlatformLobbyAdapter.Configuration(keychainStore: RA2HTInMemoryKeychainStore())
    check(
        defaultUpd.version == 50
            && defaultCfg.mapMirrorBaseURLs.first == "https://mapdown.htplat.com/",
        "RA2HTWireUpdateData defaults to protocol version 50 and Configuration prepends https://mapdown.htplat.com/"
    )

    // 2.6 Perspective-rotated MakeSpawn synthesis (dotted IPv4 [Tunnel] Ip + Ares/GongHui guard)
    let gs = RA2HTWireGameStart(
        map: "0123456789abcdef0123456789abcdef01234567",
        seed: 777_888,
        gameMode: 0,
        mapMode: 0,
        tunnel: "47.93.190.3",
        params: RA2HTProtocolDefaults.defaultParams29,
        players: [
            RA2HTWireGameStartPlayer(nick: "AlphaPad", side: 1, color: 0, location: 2, team: 1, isai: -1, port: 28581, uid: 10001),
            RA2HTWireGameStartPlayer(nick: "BravoPC", side: 8, color: 1, location: 5, team: 1, isai: -1, port: 28582, uid: 10002),
            RA2HTWireGameStartPlayer(nick: "HardAI", side: 9, color: 3, location: 7, team: 2, isai: 0, port: 0, uid: 0)
        ],
        playerCount: 2,
        aiPlayers: 1,
        tunnelPort: 50000,
        ares: 0,
        isSinglePlayer: false,
        gameID: 9001,
        oldstyle: 0
    )
    let iniAlpha = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gs, localUid: 10001)
    let iniBravo = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gs, localUid: 10002)
    check(
        iniAlpha.contains("[Tunnel]\r\nIp=47.93.190.3\r\nPort=50000\r\n")
            && iniAlpha.contains("Port=28581\r\n")
            && iniAlpha.contains("[Other1]\r\nName=BravoPC\r\nSide=8\r\nIsSpectator=False\r\nColor=1\r\nIp=0.0.0.0\r\nPort=28582\r\n")
            && iniAlpha.contains("[HouseHandicaps]\r\nMulti3=0\r\n")
            && iniAlpha.contains("[Multi1_Alliances]\r\nHouseAllyOne=1\r\n")
            && iniBravo.contains("[Tunnel]\r\nIp=47.93.190.3\r\nPort=50000\r\n")
            && iniBravo.contains("Port=28582\r\n")
            && iniBravo.contains("[Other1]\r\nName=AlphaPad\r\nSide=1\r\nIsSpectator=False\r\nColor=0\r\nIp=0.0.0.0\r\nPort=28581\r\n")
            && iniBravo.contains("[SpawnLocations]\r\nMulti1=2\r\nMulti2=5\r\nMulti3=7\r\n"),
        "RA2HTSpawnSynthesizer writes dotted-quad [Tunnel] Ip=47.93.190.3 and identical Multi1..Multi3 house indices across peers"
    )

    var aresBlocked = false
    var gongHuiBlocked = false
    var aresGS = gs
    aresGS.ares = 1
    do {
        _ = try RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: aresGS, localUid: 10001)
    } catch RA2LobbyError.invalidConfiguration(let msg) {
        aresBlocked = msg.contains("Ares")
    } catch {}

    var ghGS = gs
    ghGS.mapMode = 2
    do {
        _ = try RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: ghGS, localUid: 10001)
    } catch RA2LobbyError.invalidConfiguration(let msg) {
        gongHuiBlocked = msg.contains("GongHui")
    } catch {}
    check(
        aresBlocked && gongHuiBlocked,
        "RA2HTSpawnSynthesizer blocks Ares!=0 and GongHui MapMode==2 rooms with English invalidConfiguration error"
    )

    // 2.6b Global Color-sorted Multi1..MultiN order (reverse human Color, interleaved AI, random location=-1/20, spectator side=10 -> Side=0, duplicate Color & location checks)
    let gsReverse = RA2HTWireGameStart(
        map: "0123456789abcdef0123456789abcdef01234567",
        seed: 555_666,
        gameMode: 0,
        mapMode: 0,
        tunnel: "39.107.112.123",
        params: RA2HTProtocolDefaults.defaultParams29,
        players: [
            RA2HTWireGameStartPlayer(nick: "HostHi", side: 1, color: 6, location: 4, team: 1, isai: -1, port: 28581, uid: 10001),
            RA2HTWireGameStartPlayer(nick: "NormalAI", side: 7, color: 3, location: 7, team: 2, isai: 1, port: 0, uid: 0),
            RA2HTWireGameStartPlayer(nick: "GuestLow", side: 5, color: 1, location: 20, team: 1, isai: -1, port: 28582, uid: 10002),
            RA2HTWireGameStartPlayer(nick: "ObsZero", side: 10, color: 0, location: 4, team: 1, isai: -1, port: 28583, uid: 10003)
        ],
        playerCount: 3,
        aiPlayers: 1,
        tunnelPort: 50000,
        ares: 0,
        isSinglePlayer: false,
        gameID: 9002,
        oldstyle: 0
    )
    let iniRevHost = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsReverse, localUid: 10001)
    let iniRevGuest = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsReverse, localUid: 10002)
    let iniRevObs = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsReverse, localUid: 10003)
    func htSharedTail(_ ini: String) -> String {
        guard let r = ini.range(of: "[SpawnLocations]\r\n") else { return "" }
        return String(ini[r.lowerBound...])
    }
    // Global Houses[] order:
    //   Multi1 = ObsZero  (Color=0, Spectator side=10 -> Side=0, omitted from SpawnLocations & Alliances)
    //   Multi2 = GuestLow (Color=1, location=20       -> omitted from SpawnLocations, team=1 -> ally 2)
    //   Multi3 = HostHi   (Color=6, location=4        -> Multi3=4, team=1 -> ally 1)
    //   Multi4 = NormalAI (isai=1 -> handicap=1,      -> Multi4=7, HouseHandicaps Multi4=1)
    check(
        !htSharedTail(iniRevHost).isEmpty
            && htSharedTail(iniRevHost) == htSharedTail(iniRevGuest)
            && htSharedTail(iniRevHost) == htSharedTail(iniRevObs)
            && iniRevObs.contains("Side=0\r\nIsSpectator=True\r\n")
            && iniRevHost.contains("[SpawnLocations]\r\nMulti3=4\r\nMulti4=7\r\n\r\n[HouseHandicaps]\r\nMulti4=1\r\n")
            && iniRevHost.contains("[HouseCountries]\r\nMulti4=7\r\n")
            && iniRevHost.contains("[HouseColors]\r\nMulti4=3\r\n")
            && iniRevHost.contains("[Multi2_Alliances]\r\nHouseAllyOne=2\r\n")
            && iniRevHost.contains("[Multi3_Alliances]\r\nHouseAllyOne=1\r\n")
            && !iniRevHost.contains("[Multi1_Alliances]")
            && !iniRevHost.contains("Multi1=")
            && !iniRevHost.contains("Multi2=")
            && !iniRevHost.contains("=20")
            && !iniRevHost.contains("=-1"),
        "RA2HTSpawnSynthesizer orders Multi1..Multi4 by ascending human Color + AI order, omits Location=20/spectator SpawnLocations, and writes Spectator Side=0"
    )

    // All-random (Location=20 / -1) spawn locations omit [SpawnLocations] entirely; duplicate human colors deduplicate deterministically.
    let gsAllRandomDupColor = RA2HTWireGameStart(
        map: "0123456789abcdef0123456789abcdef01234567",
        seed: 123_987,
        gameMode: 0,
        mapMode: 0,
        tunnel: "39.107.112.123",
        params: RA2HTProtocolDefaults.defaultParams29,
        players: [
            RA2HTWireGameStartPlayer(nick: "PeerA", side: 1, color: 2, location: 20, team: 0, isai: -1, port: 28581, uid: 20001),
            RA2HTWireGameStartPlayer(nick: "PeerB", side: 3, color: 2, location: 20, team: 0, isai: -1, port: 28582, uid: 20002)
        ],
        playerCount: 2,
        aiPlayers: 0,
        tunnelPort: 50000,
        ares: 0,
        isSinglePlayer: false,
        gameID: 9003,
        oldstyle: 0
    )
    let iniPeerA = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsAllRandomDupColor, localUid: 20001)
    let iniPeerB = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsAllRandomDupColor, localUid: 20002)
    check(
        !iniPeerA.contains("[SpawnLocations]")
            && !iniPeerB.contains("[SpawnLocations]")
            && iniPeerA.contains("Color=2\r\n")
            && iniPeerA.contains("[Other1]\r\nName=PeerB\r\nSide=3\r\nIsSpectator=False\r\nColor=0\r\n")
            && iniPeerB.contains("Color=0\r\n")
            && iniPeerB.contains("[Other1]\r\nName=PeerA\r\nSide=1\r\nIsSpectator=False\r\nColor=2\r\n"),
        "RA2HTSpawnSynthesizer omits [SpawnLocations] when all locations are random (-1) and deduplicates colliding human Colors"
    )

    var dupHTLocBlocked = false
    var gsDupLoc = gs
    gsDupLoc.players[0].location = 3
    gsDupLoc.players[1].location = 3
    do {
        _ = try RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsDupLoc, localUid: 10001)
    } catch RA2LobbyError.invalidConfiguration(let msg) {
        dupHTLocBlocked = msg.contains("Duplicate starting position 4")
    } catch {}
    check(
        dupHTLocBlocked,
        "RA2HTSpawnSynthesizer rejects duplicate explicit starting locations across active participants"
    )

    // 2.7 Bidirectional side/color/location wire <-> UI mapping & _302RoomInfo incremental datatype=0..7/20/21/22 + closed slots + key=38/43/44 contract
    let sidePairs: [(wire: Int32, ui: Int)] = [
        (20, 0),  // Random
        (21, 21), // Random Allies
        (22, 22), // Random Soviet
        (0, 1),   // America
        (1, 2),   // Korea
        (2, 3),   // France
        (3, 4),   // Germany
        (4, 5),   // Great Britain
        (5, 6),   // Libya
        (6, 7),   // Iraq
        (7, 9),   // Cuba (wire 7 <-> UI 9)
        (8, 8),   // Russia (wire 8 <-> UI 8)
        (9, 10),  // Yuri (wire 9 <-> UI 10)
        (10, 11)  // Spectator (wire 10 <-> UI 11)
    ]
    let allSidesBijective = sidePairs.allSatisfy { pair in
        RA2HTPlatformLobbyAdapter.wireSideToUISide(pair.wire) == pair.ui
            && RA2HTPlatformLobbyAdapter.uiSideToWireSide(pair.ui) == pair.wire
    }
    let allColorsBijective = (0...7).allSatisfy { c in
        RA2HTPlatformLobbyAdapter.wireColorToUIColor(Int32(c)) == c
            && RA2HTPlatformLobbyAdapter.uiColorToWireColor(c) == Int32(c)
    } && RA2HTPlatformLobbyAdapter.wireColorToUIColor(20) == -1
        && RA2HTPlatformLobbyAdapter.uiColorToWireColor(-1) == 20
    let allLocsBijective = (0...7).allSatisfy { loc in
        RA2HTPlatformLobbyAdapter.wireLocationToUIPos(Int32(loc)) == String(loc)
            && RA2HTPlatformLobbyAdapter.uiPosToWireLocation(String(loc)) == Int32(loc)
    } && RA2HTPlatformLobbyAdapter.wireLocationToUIPos(20) == ""
        && RA2HTPlatformLobbyAdapter.uiPosToWireLocation("") == 20
    check(
        allSidesBijective && allColorsBijective && allLocsBijective,
        "wireSide/wireColor/wireLocation map bijectively with UI htPlatformCountries (Cuba=7<->9, Russia=8<->8, Yuri=9<->10, Spectator=10<->11, Random=20<->0/-1/empty)"
    )

    testIncrementalRoomInfoClosedSlotsAnd1Pvs1AIWireContract()
}

private func testIncrementalRoomInfoClosedSlotsAnd1Pvs1AIWireContract() {
    #if canImport(Darwin)
    let listenFD = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let listenFD = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard listenFD >= 0 else {
        check(false, "created loopback listener socket for _302RoomInfo incremental state machine test")
        return
    }
    defer { _ = close(listenFD) }
    var yes: Int32 = 1
    _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
    let bindRC = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindRC == 0, listen(listenFD, 4) == 0 else {
        check(false, "bound loopback listener socket for _302RoomInfo incremental state machine test")
        return
    }
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(listenFD, $0, &boundLen)
        }
    }
    let port = UInt16(bigEndian: addr.sin_port)

    let workDir = makeTempDir("ht-inc302")
    defer { try? FileManager.default.removeItem(at: workDir) }
    let assetsDir = workDir.appendingPathComponent("Assets", isDirectory: true)
    let userDir = workDir.appendingPathComponent("User", isDirectory: true)
    let cacheDir = workDir.appendingPathComponent("Cache", isDirectory: true)
    for d in [assetsDir, userDir, cacheDir] {
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }
    let mapData = Data("[Basic]\r\nName=(2) The Alamo\r\nMaxPlayer=2\r\n".utf8)
    let mapSHA1 = RA2HTCrypto.sha1Hex(mapData)
    try! mapData.write(to: cacheDir.appendingPathComponent("\(mapSHA1).map"))
    try! Data("; Test spawner.xdp\r\n[General]\r\n".utf8).write(to: assetsDir.appendingPathComponent("spawner.xdp"))

    final class Box<T> {
        let lock = NSLock()
        var value: T
        init(_ v: T) { self.value = v }
    }
    let capturedCreate = Box<RA2HTWireCreateRoomRequest?>(nil)
    let capturedMutations = Box<[RA2HTWireChangeParam]>([])

    DispatchQueue.global(qos: .userInitiated).async {
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }
        defer { _ = close(clientFD) }

        let decoder = RA2HTFrameStreamDecoder()
        func sendReturn(_ mtype: Int32, _ typeName: String, _ payload: Data) {
            let ret = RA2HTWireNetBagReturn(mtype: mtype, anyTypeName: typeName, anyPayload: payload)
            guard let frame = try? RA2HTPackFrameCodec.encodeFrame(ret.encode()) else { return }
            _ = frame.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(clientFD, base, raw.count, 0)
            }
        }

        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(clientFD, &buf, buf.count, 0)
            if n <= 0 { break }
            guard let frames = try? decoder.feed(Data(buf[0..<n])) else { break }
            for f in frames {
                guard let bag = try? RA2HTWireNetBag.decode(f) else { continue }
                switch bag.mtype {
                case RA2HTOpcode.c2gLogin:
                    let lr = RA2HTWireLoginReturn(
                        loginres: 1,
                        restext: "OK",
                        tokenBytes: Data("tok".utf8),
                        uid: 50001,
                        nick: "LiveHostPad"
                    )
                    sendReturn(RA2HTOpcode.g2cLoginReturn, "g2c_LoginReturn", lr.encode())

                case RA2HTOpcode.c2gCreateRoom:
                    if let cr = try? RA2HTWireCreateRoomRequest.decode(bag.anyPayload) {
                        capturedCreate.lock.lock()
                        capturedCreate.value = cr
                        capturedCreate.lock.unlock()

                        // Live server 2P room snapshot: Slot 1 Host (side=20, color=20, loc=20, isai=-1),
                        // Slot 2 Open (occupied=0, side=20, color=20, loc=20, isai=-1),
                        // Slots 3..8 Closed (occupied=2, uid=0, isai=-1, side=20, color=20, loc=20).
                        var pList: [RA2HTWireRoomPlayerInfo] = [
                            RA2HTWireRoomPlayerInfo(
                                uid: 50001,
                                nick: "LiveHostPad",
                                delay: 12,
                                side: 20,
                                color: 20,
                                location: 20,
                                team: 0,
                                isready: 1,
                                isai: -1,
                                occupied: 1
                            ),
                            RA2HTWireRoomPlayerInfo(
                                uid: 0,
                                nick: "",
                                side: 20,
                                color: 20,
                                location: 20,
                                team: 0,
                                isready: 0,
                                isai: -1,
                                occupied: 0
                            )
                        ]
                        for slotIdx in 2..<8 {
                            // Mirror live HTPlatform: initial 2P room response may leave slots 2..6 open (occupied=0)
                            // and slot 7 closed (occupied=2), expecting host key=38(closeSlot) to lock excess slots.
                            pList.append(RA2HTWireRoomPlayerInfo(
                                uid: 0,
                                nick: "",
                                side: 20,
                                color: 20,
                                location: 20,
                                team: 0,
                                isready: 0,
                                isai: -1,
                                occupied: (slotIdx == 7) ? 2 : 0
                            ))
                        }
                        let initInfo = RA2HTWireRoomInfo(
                            roomid: 7701,
                            password: cr.password,
                            roomname: cr.roomname,
                            gamemode: cr.gamemode,
                            roomtype: 0,
                            map: mapSHA1,
                            mapname: "(2) The Alamo",
                            maptype: 0,
                            params: cr.params,
                            players: pList,
                            datatype: 20,
                            isInit: true,
                            mapmaxplayers: 2,
                            isPublic: cr.ispublic,
                            isStarted: false,
                            fakeroomid: 97701
                        )
                        sendReturn(RA2HTOpcode.r2gRoomInfo, "r2g_roominfo", initInfo.encode())

                        // Push live-style incremental packets:
                        // 1) datatype = 0 (single-slot delay update, players.count == 1)
                        let incSlot0 = RA2HTWireRoomInfo(
                            roomid: 7701,
                            params: [],
                            players: [
                                RA2HTWireRoomPlayerInfo(
                                    uid: 50001,
                                    nick: "LiveHostPad",
                                    delay: 19,
                                    side: 20,
                                    color: 20,
                                    location: 20,
                                    team: 0,
                                    isready: 1,
                                    isai: -1,
                                    occupied: 1
                                )
                            ],
                            datatype: 0,
                            isInit: false
                        )
                        sendReturn(RA2HTOpcode.r2gRoomInfo, "r2g_roominfo", incSlot0.encode())

                        // 2) datatype = 21 (params-only update with empty players & empty map!)
                        var customParams = RA2HTProtocolDefaults.defaultParams29
                        customParams[27] = 15000
                        let incParams = RA2HTWireRoomInfo(
                            roomid: 7701,
                            params: customParams,
                            players: [],
                            datatype: 21,
                            isInit: false
                        )
                        sendReturn(RA2HTOpcode.r2gRoomInfo, "r2g_roominfo", incParams.encode())

                        // 3) datatype = 22 (map/mode-only update with empty players & empty params!)
                        let incMap = RA2HTWireRoomInfo(
                            roomid: 7701,
                            gamemode: 2,
                            map: mapSHA1,
                            mapname: "(2) The Alamo",
                            params: [],
                            players: [],
                            datatype: 22,
                            isInit: false
                        )
                        sendReturn(RA2HTOpcode.r2gRoomInfo, "r2g_roominfo", incMap.encode())
                    }

                case RA2HTOpcode.c2gChangeParamRoom:
                    if let cp = try? RA2HTWireChangeParam.decode(bag.anyPayload) {
                        capturedMutations.lock.lock()
                        capturedMutations.value.append(cp)
                        capturedMutations.lock.unlock()

                        if cp.key == RA2HTRoomMutationKey.slotAdmin
                            && cp.valint1 == 1
                            && cp.valint2 == RA2HTSlotAdminAction.addAIHard
                        {
                            // Single-slot incremental response (datatype = 1, Hard AI isai = 0, uid = 0)
                            let aiSlot1 = RA2HTWireRoomInfo(
                                roomid: 7701,
                                params: [],
                                players: [
                                    RA2HTWireRoomPlayerInfo(
                                        uid: 0,
                                        nick: "",
                                        side: 20,
                                        color: 20,
                                        location: 20,
                                        team: 0,
                                        isready: 1,
                                        isai: 0,
                                        occupied: 1
                                    )
                                ],
                                datatype: 1,
                                isInit: false
                            )
                            sendReturn(RA2HTOpcode.r2gRoomInfo, "r2g_roominfo", aiSlot1.encode())
                        } else if cp.key == RA2HTRoomMutationKey.startMatch {
                            // Live HTPlatform server behavior: respond to key=43 in 1P+AI room with
                            // mtype=303, eventid=11 (startHandshake), eventint=1 ("Start single-player match?").
                            let hs = RA2HTWireRoomEvent(
                                eventid: RA2HTRoomEventCode.startHandshake,
                                eventint: 1
                            )
                            sendReturn(RA2HTOpcode.r2gRoomEvent, "r2g_roomevent", hs.encode())
                        } else if cp.key == RA2HTRoomMutationKey.startConfirmOrTunnel
                            && cp.valint1 == 0
                            && cp.valint2 == 0
                            && cp.valstr == "0"
                        {
                            let gs = RA2HTWireGameStart(
                                map: mapSHA1,
                                seed: 424_242,
                                gameMode: 0,
                                mapMode: 0,
                                tunnel: "",
                                params: RA2HTProtocolDefaults.defaultParams29,
                                players: [
                                    RA2HTWireGameStartPlayer(nick: "LiveHostPad", side: 0, color: 1, location: 20, team: 0, isai: -1, port: 0, uid: 50001),
                                    RA2HTWireGameStartPlayer(nick: "", side: 8, color: 2, location: 20, team: 0, isai: 0, port: 0, uid: 0)
                                ],
                                playerCount: 1,
                                aiPlayers: 1,
                                tunnelPort: 0,
                                ares: 0,
                                isSinglePlayer: true,
                                gameID: 88001,
                                oldstyle: 0
                            )
                            sendReturn(RA2HTOpcode.r2gGameStart, "r2g_gameStart", gs.encode())
                        }
                    }

                default:
                    break
                }
            }
        }
    }

    let node = RA2HTServerNode(
        id: "local-inc302",
        displayName: "Local Inc302",
        host: "127.0.0.1",
        port: port,
        latencyMs: 5,
        isCustom: false
    )
    let suite = UserDefaults(suiteName: "com.ra2ipad.httest.inc302.\(UUID().uuidString)")!
    let adapter = RA2HTPlatformLobbyAdapter(configuration: .init(
        clientId: "ipad-local-host",
        initialServerNodes: [node],
        initialActiveServerId: node.id,
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: suite,
        assetDirectoriesProvider: { [assetsDir] },
        userDirectoryProvider: { userDir },
        mapCacheDirectoryProvider: { cacheDir },
        mapMirrorBaseURLs: []
    ))

    var loggedIn = false
    adapter.login(with: RA2HTCredentials(username: "u", password: "p", verificationCode: nil, rememberInKeychain: false)) { res in
        if case .success = res { loggedIn = true }
    }
    guard waitUntil(timeout: 3.0, { loggedIn }) else {
        check(false, "logged in to loopback _302RoomInfo server")
        return
    }

    var createdOK = false
    adapter.createRoom(RA2LobbyCreateRoomParams(
        roomName: "Alamo Private",
        hostNickname: "LiveHostPad",
        token: "pw9876"
    )) { res in
        if case .success = res { createdOK = true }
    }
    check(
        waitUntil(timeout: 3.0) {
            createdOK && (adapter.currentRoomSnapshot?.settings.credits == 15000)
        },
        "ingested isInit=true 2P snapshot followed by datatype=0, datatype=21, and datatype=22 incremental _302RoomInfo packets"
    )

    capturedCreate.lock.lock()
    let crReq = capturedCreate.value
    capturedCreate.lock.unlock()

    let postIncSnap = adapter.currentRoomSnapshot
    check(
        crReq?.ispublic == false
            && crReq?.password == "pw9876"
            && crReq?.gamemode == 2
            && adapter.isHosting == true
            && postIncSnap?.requiresToken == true
            && postIncSnap?.hostClientId == "ipad-local-host"
            && postIncSnap?.slots[0].kind == .human
            && postIncSnap?.slots[0].isHost == true
            && postIncSnap?.slots[0].clientId == "ipad-local-host"
            && postIncSnap?.slots[0].side == 0
            && postIncSnap?.slots[0].color == -1
            && postIncSnap?.slots[0].pos == ""
            && postIncSnap?.slots[1].kind == .empty
            && (2..<8).allSatisfy({ postIncSnap?.slots[$0].kind == .closed }),
        "private room keeps isHosting=true, local clientId, Random side=0/color=-1, Slot 2 Open, and Slots 3..8 Closed across incremental 302 packets"
    )

    // Add Hard AI to Slot 2 (difficulty=0 -> key=38 valint1=1 valint2=5)
    var slotsWithAI = postIncSnap!.slots
    slotsWithAI[1] = RA2RoomSlot.aiSlot(number: 2, difficulty: 0, side: 0, color: -1)
    var aiAdded = false
    adapter.updateRoom(RA2LobbyRoomUpdateMutation(slots: slotsWithAI)) { res in
        if case .success = res { aiAdded = true }
    }
    check(
        waitUntil(timeout: 3.0) {
            aiAdded
                && adapter.currentRoomSnapshot?.slots[1].kind == .ai
                && adapter.currentRoomSnapshot?.slots[1].difficulty == 0
                && (2..<8).allSatisfy({ adapter.currentRoomSnapshot?.slots[$0].kind == .closed })
        },
        "adding Hard AI sends key=38 (valint2=5) and merges datatype=1 single-slot AI response without disturbing Slots 1 or 3..8"
    )

    // Start 1P vs 1AI match -> key=43 -> _305GameStart (isSinglePlayer=true, Location=20)
    var launchedCtx: RA2LobbyLaunchContext?
    adapter.onMatchLaunch = { ctx in launchedCtx = ctx }
    var startOK = false
    adapter.startMatch { res in
        if case .success = res { startOK = true }
    }
    check(
        waitUntil(timeout: 3.0) { startOK && launchedCtx != nil },
        "startMatch sends key=43 and commits 1P vs 1AI launch files on _305GameStart with Location=20 random positions"
    )

    capturedMutations.lock.lock()
    let sentCPs = capturedMutations.value
    capturedMutations.lock.unlock()
    let spawn1P1AI = (try? String(contentsOf: userDir.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    check(
        crReq?.playerOpen == 0
            && sentCPs.contains(where: { $0.key == RA2HTRoomMutationKey.slotAdmin && $0.valint1 == 2 && $0.valint2 == RA2HTSlotAdminAction.closeSlot })
            && sentCPs.contains(where: { $0.key == RA2HTRoomMutationKey.slotAdmin && $0.valint1 == 1 && $0.valint2 == 5 })
            && sentCPs.contains(where: { $0.key == RA2HTRoomMutationKey.startMatch && $0.valint1 == 0 })
            && sentCPs.contains(where: {
                $0.key == RA2HTRoomMutationKey.startConfirmOrTunnel
                    && $0.valint1 == 0
                    && $0.valint2 == 0
                    && $0.valstr == "0"
            })
            && spawn1P1AI.contains("PlayerCount=1\r\n")
            && spawn1P1AI.contains("AIPlayers=1\r\n")
            && spawn1P1AI.contains("[HouseHandicaps]\r\nMulti2=0\r\n")
            && !spawn1P1AI.contains("[SpawnLocations]")
            && !spawn1P1AI.contains("[Tunnel]"),
        "1P vs 1AI emits playerOpen=0, excess-slot key=38(closeSlot), key=38(v2=5), key=43 -> eventid=11(eventint=1) -> key=42(valstr=\"0\") -> _305GameStart"
    )

    var loggedOut = false
    adapter.logout { loggedOut = true }
    _ = waitUntil(timeout: 2.0) { loggedOut }

    testMultiplayerTunnelStartHandshakeAndRoomEventMessages(
        assetsDir: assetsDir,
        userDir: userDir,
        cacheDir: cacheDir,
        mapSHA1: mapSHA1
    )
}

private func testMultiplayerTunnelStartHandshakeAndRoomEventMessages(
    assetsDir: URL,
    userDir: URL,
    cacheDir: URL,
    mapSHA1: String
) {
    // 1. Verify pure-English room event translations for eventid = 7, 8, 9, 10, 12, 15, 29
    let eventCodes: [Int32] = [7, 8, 9, 10, 12, 15, 29]
    var allEnglishEventsValid = true
    for code in eventCodes {
        let msg = RA2HTPlatformLobbyAdapter.englishRoomEventMessage(RA2HTWireRoomEvent(eventid: code))
        if msg.isEmpty || msg.hasPrefix("Room event (") {
            allEnglishEventsValid = false
        }
        for scalar in msg.unicodeScalars where scalar.value >= 0x80 {
            allEnglishEventsValid = false
        }
    }
    check(allEnglishEventsValid, "_303RoomEvent eventid 7/8/9/10/12/15/29 map to pure-English messages")

    // 2. Verify multiplayer tunnel URL construction & percent encoding
    let builtURL = RA2HTPlatformLobbyAdapter.buildMultiplayerTunnelRequestURL(
        endpoint: "203.0.113.10:50001",
        clients: 2,
        token: "tk+1/2",
        timestamp: 1_798_846_500,
        uid: 50001,
        r: 7702,
        u: "50001,50002"
    )
    check(
        builtURL?.absoluteString == "http://203.0.113.10:50001/request?clients=2&token=tk%2B1%2F2&timestamp=1798846500&uid=50001&r=7702&u=50001%2C50002",
        "buildMultiplayerTunnelRequestURL formats /request query parameters with RFC 3986 encoding"
    )

    // 3. Verify 2-human multiplayer eventid=11 (eventint=2) primary tunnel failure -> backup tunnel (tag 5, valint2=1) failover -> key=42 -> _305GameStart
    #if canImport(Darwin)
    let sockStreamType = SOCK_STREAM
    #else
    let sockStreamType = Int32(SOCK_STREAM.rawValue)
    #endif
    let listenFD = socket(AF_INET, sockStreamType, 0)
    guard listenFD >= 0 else {
        check(false, "created loopback socket for multiplayer eventid=11 tunnel test")
        return
    }
    var reuse: Int32 = 1
    _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bindRC = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindRC == 0, listen(listenFD, 4) == 0 else {
        close(listenFD)
        check(false, "bound loopback socket for multiplayer eventid=11 tunnel test")
        return
    }
    var bound = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(listenFD, $0, &boundLen)
        }
    }
    let port = UInt16(bigEndian: bound.sin_port)

    final class Box<T> {
        let lock = NSLock()
        var value: T
        init(_ value: T) { self.value = value }
    }
    let capturedTunnelCP = Box<RA2HTWireChangeParam?>(nil)
    let capturedHTTPURLs = Box<[String]>([])

    DispatchQueue.global(qos: .userInitiated).async {
        defer { close(listenFD) }
        var pAddr = sockaddr_in()
        var pLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &pAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                accept(listenFD, $0, &pLen)
            }
        }
        guard clientFD >= 0 else { return }
        defer { close(clientFD) }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        func sendReturn(_ mtype: Int32, _ typeName: String, _ payload: Data) {
            let ret = RA2HTWireNetBagReturn(mtype: mtype, anyTypeName: typeName, anyPayload: payload)
            guard let frame = try? RA2HTPackFrameCodec.encodeFrame(ret.encode()) else { return }
            _ = frame.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(clientFD, base, raw.count, 0)
            }
        }

        let decoder = RA2HTFrameStreamDecoder()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(clientFD, &buf, buf.count, 0)
            if n <= 0 { break }
            guard let frames = try? decoder.feed(Data(buf[0..<n])) else { break }
            for f in frames {
                guard let bag = try? RA2HTWireNetBag.decode(f) else { continue }
                switch bag.mtype {
                case RA2HTOpcode.c2gLogin:
                    let lr = RA2HTWireLoginReturn(
                        loginres: 1,
                        restext: "OK",
                        tokenBytes: Data("tok2p".utf8),
                        uid: 60001,
                        nick: "HostTwoP"
                    )
                    sendReturn(RA2HTOpcode.g2cLoginReturn, "g2c_LoginReturn", lr.encode())

                case RA2HTOpcode.c2gCreateRoom:
                    if let cr = try? RA2HTWireCreateRoomRequest.decode(bag.anyPayload) {
                        var pList: [RA2HTWireRoomPlayerInfo] = [
                            RA2HTWireRoomPlayerInfo(uid: 60001, nick: "HostTwoP", delay: 10, side: 0, color: 0, location: 0, team: 1, isready: 1, isai: -1, occupied: 1),
                            RA2HTWireRoomPlayerInfo(uid: 60002, nick: "GuestTwoP", delay: 14, side: 8, color: 1, location: 1, team: 2, isready: 1, isai: -1, occupied: 1)
                        ]
                        for _ in 2..<8 {
                            pList.append(RA2HTWireRoomPlayerInfo(uid: 0, nick: "", side: 20, color: 20, location: 20, team: 0, isready: 0, isai: -1, occupied: 2))
                        }
                        let initInfo = RA2HTWireRoomInfo(
                            roomid: 7702,
                            password: cr.password,
                            roomname: cr.roomname,
                            gamemode: cr.gamemode,
                            roomtype: 0,
                            map: mapSHA1,
                            mapname: "(2) The Alamo",
                            maptype: 0,
                            params: cr.params,
                            players: pList,
                            datatype: 20,
                            isInit: true,
                            mapmaxplayers: 2,
                            isPublic: cr.ispublic,
                            isStarted: false,
                            fakeroomid: 97702
                        )
                        sendReturn(RA2HTOpcode.r2gRoomInfo, "r2g_roominfo", initInfo.encode())
                    }

                case RA2HTOpcode.c2gChangeParamRoom:
                    if let cp = try? RA2HTWireChangeParam.decode(bag.anyPayload) {
                        if cp.key == RA2HTRoomMutationKey.startMatch {
                            let hs = RA2HTWireRoomEvent(
                                eventid: RA2HTRoomEventCode.startHandshake,
                                eventtext: "198.51.100.10:50000",
                                eventint: 2,
                                eventtext2: "tkn_abc",
                                eventint2: "198.51.100.11:50001",
                                eventint3: 60001,
                                eventint4: 7702,
                                eventlong1: 1_798_846_600,
                                eventtext3: "60001,60002"
                            )
                            sendReturn(RA2HTOpcode.r2gRoomEvent, "r2g_roomevent", hs.encode())
                        } else if cp.key == RA2HTRoomMutationKey.startConfirmOrTunnel {
                            capturedTunnelCP.lock.lock()
                            capturedTunnelCP.value = cp
                            capturedTunnelCP.lock.unlock()

                            let gs = RA2HTWireGameStart(
                                map: mapSHA1,
                                seed: 515_151,
                                gameMode: 0,
                                mapMode: 0,
                                tunnel: "198.51.100.11",
                                params: RA2HTProtocolDefaults.defaultParams29,
                                players: [
                                    RA2HTWireGameStartPlayer(nick: "HostTwoP", side: 0, color: 0, location: 0, team: 1, isai: -1, port: 51201, uid: 60001),
                                    RA2HTWireGameStartPlayer(nick: "GuestTwoP", side: 8, color: 1, location: 1, team: 2, isai: -1, port: 51202, uid: 60002)
                                ],
                                playerCount: 2,
                                aiPlayers: 0,
                                tunnelPort: 50001,
                                ares: 0,
                                isSinglePlayer: false,
                                gameID: 88002,
                                oldstyle: 0
                            )
                            sendReturn(RA2HTOpcode.r2gGameStart, "r2g_gameStart", gs.encode())
                        }
                    }

                default:
                    break
                }
            }
        }
    }

    let node2P = RA2HTServerNode(
        id: "local-mp-tunnel",
        displayName: "Local MP Tunnel",
        host: "127.0.0.1",
        port: port,
        latencyMs: 6,
        isCustom: false
    )
    let suite2P = UserDefaults(suiteName: "com.ra2ipad.httest.mptunnel.\(UUID().uuidString)")!
    let mpUserDir = userDir.appendingPathComponent("mp2p")
    try? FileManager.default.createDirectory(at: mpUserDir, withIntermediateDirectories: true)

    let adapter2P = RA2HTPlatformLobbyAdapter(configuration: .init(
        clientId: "ipad-mp-host",
        initialServerNodes: [node2P],
        initialActiveServerId: node2P.id,
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: suite2P,
        assetDirectoriesProvider: { [assetsDir] },
        userDirectoryProvider: { mpUserDir },
        mapCacheDirectoryProvider: { cacheDir },
        mapMirrorBaseURLs: [],
        httpFetcher: { url in
            capturedHTTPURLs.lock.lock()
            capturedHTTPURLs.value.append(url.absoluteString)
            capturedHTTPURLs.lock.unlock()
            if url.host == "198.51.100.10" {
                // Simulate primary tunnel failure -> triggers backup tunnel (tag 5, valint2=1)
                return .failure(.networkError("Primary tunnel timeout"))
            }
            if url.host == "198.51.100.11" {
                return .success((200, Data("  [51201,51202] \r\n".utf8)))
            }
            return .failure(.invalidEndpoint("Unexpected URL"))
        }
    ))

    var loggedIn2P = false
    adapter2P.login(with: RA2HTCredentials(username: "u2", password: "p2", verificationCode: nil, rememberInKeychain: false)) { res in
        if case .success = res { loggedIn2P = true }
    }
    guard waitUntil(timeout: 3.0, { loggedIn2P }) else {
        check(false, "logged in to loopback multiplayer tunnel test server")
        return
    }

    var created2P = false
    adapter2P.createRoom(RA2LobbyCreateRoomParams(roomName: "MP Tunnel Room", hostNickname: "HostTwoP", token: "mp123")) { res in
        if case .success = res { created2P = true }
    }
    guard waitUntil(timeout: 3.0, { created2P }) else {
        check(false, "created 2P room on loopback multiplayer tunnel test server")
        return
    }

    var mpLaunchedCtx: RA2LobbyLaunchContext?
    adapter2P.onMatchLaunch = { ctx in mpLaunchedCtx = ctx }
    var mpStartOK = false
    adapter2P.startMatch { res in
        if case .success = res { mpStartOK = true }
    }
    check(
        waitUntil(timeout: 3.0) { mpStartOK && mpLaunchedCtx != nil },
        "multiplayer eventid=11 (eventint=2) fails over from primary tag-2 to backup tag-5 tunnel HTTP /request and completes _305GameStart"
    )

    capturedTunnelCP.lock.lock()
    let tunnelCP = capturedTunnelCP.value
    capturedTunnelCP.lock.unlock()
    capturedHTTPURLs.lock.lock()
    let urls = capturedHTTPURLs.value
    capturedHTTPURLs.lock.unlock()

    check(
        urls.count == 2
            && urls[0] == "http://198.51.100.10:50000/request?clients=2&token=tkn_abc&timestamp=1798846600&uid=60001&r=7702&u=60001%2C60002"
            && urls[1] == "http://198.51.100.11:50001/request?clients=2&token=tkn_abc&timestamp=1798846600&uid=60001&r=7702&u=60001%2C60002"
            && tunnelCP?.key == RA2HTRoomMutationKey.startConfirmOrTunnel
            && tunnelCP?.valint1 == 0
            && tunnelCP?.valint2 == 1
            && tunnelCP?.valstr == "[51201,51202]"
            && tunnelCP?.isPublic == false,
        "multiplayer tunnel failover sends key=42 with valint1=0, valint2=1 (backup), and trimmed HTTP response body in valstr"
    )

    var out2P = false
    adapter2P.logout { out2P = true }
    _ = waitUntil(timeout: 2.0) { out2P }
}

// MARK: - 3. Section 5.4 Room Directory Anti-Jitter Store Unit Tests

private func testRoomDirectoryAntiJitterAndFreezeStore() {
    let store = RA2HTRoomDirectoryStore()

    let shard1Initial = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(roomid: 101, roomname: "Alpha Hall", mapname: "Arctic [8]", roomtype: 0, playersNum: 2, maxPlayersNum: 8, fakeroomid: 8101),
            RA2HTWireRoomListItem(roomid: 102, roomname: "InGame Battle", mapname: "Egypt [6]", roomtype: 0x100, playersNum: 6, maxPlayersNum: 6, fakeroomid: 8102),
            RA2HTWireRoomListItem(roomid: 103, roomname: "Bravo Locked", mapname: "Urban [4]", roomtype: 0x200 | 0x01, playersNum: 1, maxPlayersNum: 4, fakeroomid: 8103)
        ],
        roomsvrid: 1,
        dtime: 100
    )
    let shard2Initial = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(roomid: 201, roomname: "Shard2 Defense", mapname: "Fortress [6]", roomtype: 0x02, playersNum: 3, maxPlayersNum: 6, fakeroomid: 8201)
        ],
        roomsvrid: 2,
        dtime: 50
    )

    check(store.ingest(shard1Initial), "ingested shard 1 initial room list (dtime=100)")
    check(store.ingest(shard2Initial), "ingested shard 2 initial room list (dtime=50)")

    // Out-of-order stale dtime on shard 1 must be rejected
    let staleShard1 = RA2HTWireRoomList(rooms: [], roomsvrid: 1, dtime: 99)
    check(!store.ingest(staleShard1), "stale out-of-order dtime=99 packet rejected for shard 1")

    let snap1 = store.emitLiveSnapshot()
    check(
        snap1.totalOnlineRoomsCount == 4
            && snap1.availablePartitions == [1, 2]
            && snap1.rooms.map { $0.displayRoomNumber } == [8101, 8103, 8201],
        "default query (onlyWaiting=true) merges shards [1, 2], hides started rooms, and preserves discovery order"
    )
    check(
        store.resolveWireRoomId(forRoomNumber: 8103) == 103 && store.resolveWireRoomId(forRoomNumber: 99999) == 99999,
        "bidirectional fakeroomid -> roomid index resolves known display numbers and passes through unlisted numbers"
    )

    // Mutate playersNum on 8101 (2 -> 7): row order MUST NOT jump!
    let shard1Churn = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(roomid: 101, roomname: "Alpha Hall", mapname: "Arctic [8]", roomtype: 0, playersNum: 7, maxPlayersNum: 8, fakeroomid: 8101),
            RA2HTWireRoomListItem(roomid: 102, roomname: "InGame Battle", mapname: "Egypt [6]", roomtype: 0x100, playersNum: 6, maxPlayersNum: 6, fakeroomid: 8102),
            RA2HTWireRoomListItem(roomid: 103, roomname: "Bravo Locked", mapname: "Urban [4]", roomtype: 0x200 | 0x01, playersNum: 4, maxPlayersNum: 4, fakeroomid: 8103)
        ],
        roomsvrid: 1,
        dtime: 101
    )
    _ = store.ingest(shard1Churn)
    let snap2 = store.emitLiveSnapshot()
    check(
        snap2.rooms.map { $0.displayRoomNumber } == [8101, 8103, 8201]
            && snap2.rooms.first?.currentPlayers == 7,
        "changing currentPlayers (2 -> 7) updates count without reordering rows (anti-jumping sort)"
    )

    // Freeze on scroll: live shard updates buffer in background without mutating visible rooms
    let frozenSnap = store.setFrozen(true)
    check(frozenSnap.isFrozen && frozenSnap.pendingBufferedUpdatesCount == 0, "entered frozen scroll state")

    let shard1WhileFrozen = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(roomid: 101, roomname: "Alpha Hall", mapname: "Arctic [8]", roomtype: 0, playersNum: 5, maxPlayersNum: 8, fakeroomid: 8101),
            RA2HTWireRoomListItem(roomid: 104, roomname: "Brand New Room", mapname: "Desert [8]", roomtype: 0, playersNum: 1, maxPlayersNum: 8, fakeroomid: 8104)
        ],
        roomsvrid: 1,
        dtime: 102
    )
    _ = store.ingest(shard1WhileFrozen)
    check(
        store.currentSnapshot.isFrozen
            && store.currentSnapshot.pendingBufferedUpdatesCount == 1
            && store.currentSnapshot.rooms.map { $0.displayRoomNumber } == [8101, 8103, 8201],
        "while frozen, incoming _304RoomList increments pendingBufferedUpdatesCount without mutating visible rooms"
    )

    // Instant local search while frozen filters frozenBaseEntries with 0 ms lag
    let searchedFrozen = store.updateQuery(RA2HTRoomQuery(searchText: "8201"))
    check(
        searchedFrozen.isFrozen
            && searchedFrozen.rooms.map { $0.displayRoomNumber } == [8201],
        "updateQuery filters frozen base snapshot immediately while preserving freeze state"
    )

    // Reset search and unfreeze -> flushes live rooms (including 8104, dropping removed 8103)
    _ = store.updateQuery(RA2HTRoomQuery())
    let unfrozen = store.setFrozen(false)
    check(
        !unfrozen.isFrozen
            && unfrozen.pendingBufferedUpdatesCount == 0
            && unfrozen.rooms.map { $0.displayRoomNumber } == [8101, 8201, 8104],
        "setFrozen(false) atomically flushes buffered updates and resets pendingBufferedUpdatesCount to 0"
    )

    // Live server compatibility: consecutive dtime == 0 packets on roomsvrid == 0 must all be ingested
    let liveShard0First = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(roomid: 501, roomname: "Live Room A", mapname: "Arctic [8]", roomtype: 0, playersNum: 2, maxPlayersNum: 8, fakeroomid: 9501)
        ],
        roomsvrid: 0,
        dtime: 0
    )
    let liveShard0Second = RA2HTWireRoomList(
        rooms: [
            RA2HTWireRoomListItem(roomid: 501, roomname: "Live Room A", mapname: "Arctic [8]", roomtype: 0, playersNum: 6, maxPlayersNum: 8, fakeroomid: 9501),
            RA2HTWireRoomListItem(roomid: 502, roomname: "Live Room B", mapname: "Egypt [6]", roomtype: 0, playersNum: 1, maxPlayersNum: 6, fakeroomid: 9502)
        ],
        roomsvrid: 0,
        dtime: 0
    )
    let ingestedLive1 = store.ingest(liveShard0First)
    let ingestedLive2 = store.ingest(liveShard0Second)
    let liveSnap = store.emitLiveSnapshot()
    check(
        ingestedLive1
            && ingestedLive2
            && liveSnap.availablePartitions.contains(0)
            && liveSnap.rooms.contains(where: { $0.displayRoomNumber == 9501 && $0.currentPlayers == 6 })
            && liveSnap.rooms.contains(where: { $0.displayRoomNumber == 9502 }),
        "RA2HTRoomDirectoryStore ingests consecutive dtime==0 roomsvrid==0 live server room snapshots"
    )
}

// MARK: - 4. Cross-Process End-to-End Integration with Python htplatform_mock_server.py

private struct MockClusterManifest {
    let host: String
    let tcpPort: UInt16
    let httpPort: Int32
    let httpBaseURL: String
    let udpTunnelPort: Int32
    let gateways: [RA2HTServerNode]
}

private final class MockPipeAccumulator {
    private let lock = NSLock()
    private var stdoutBuffer = Data()
    private var completedLine: Data?
    private var stderrBuffer = Data()

    func appendStdout(_ chunk: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        stdoutBuffer.append(chunk)
        if completedLine == nil, let newlineIdx = stdoutBuffer.firstIndex(of: UInt8(0x0A)) {
            var line = Data(stdoutBuffer[stdoutBuffer.startIndex..<newlineIdx])
            if line.last == UInt8(0x0D) {
                line.removeLast()
            }
            completedLine = line
            return line
        }
        return nil
    }

    func snapshotCompletedLine() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return completedLine
    }

    func snapshotPartialStdout() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return stdoutBuffer
    }

    func finalizeEOF() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completedLine == nil, !stdoutBuffer.isEmpty {
            completedLine = stdoutBuffer
            return true
        }
        return false
    }

    func appendStderr(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        if stderrBuffer.count < 65536 {
            stderrBuffer.append(chunk)
        }
    }

    func snapshotStderrString() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: stderrBuffer, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

private func readAvailablePipeChunk(from handle: FileHandle) -> Data? {
    let fd = handle.fileDescriptor
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            #if canImport(Darwin)
            return Darwin.read(fd, base, raw.count)
            #else
            return Glibc.read(fd, base, raw.count)
            #endif
        }
        if n > 0 {
            return Data(buf[0..<n])
        }
        if n == 0 {
            return nil
        }
        if errno == EINTR {
            continue
        }
        return nil
    }
}

private final class RunningMockServerProcess {
    let process: Process
    let manifest: MockClusterManifest
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe

    init?(repoRootPath: String) {
        let scriptURL = URL(fileURLWithPath: repoRootPath, isDirectory: true)
            .appendingPathComponent("lobby/htplatform_mock_server.py")
        guard FileManager.default.fileExists(atPath: scriptURL.path) else {
            FileHandle.standardError.write(
                Data("htplatform_mock_server.py missing at \(scriptURL.path)\n".utf8)
            )
            return nil
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [
            "python3",
            "-u",
            scriptURL.path,
            "--print-ready-json",
            "--seed-rooms", "36",
            "--secondary-rtts", "25,65"
        ]
        proc.environment = ProcessInfo.processInfo.environment.merging([
            "PYTHONUNBUFFERED": "1"
        ]) { _, new in new }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let startedAt = Date()
        do {
            try proc.run()
        } catch {
            FileHandle.standardError.write(
                Data("failed to spawn python3 -u htplatform_mock_server.py: \(error)\n".utf8)
            )
            return nil
        }

        let accumulator = MockPipeAccumulator()
        let stderrFH = errPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            while let chunk = readAvailablePipeChunk(from: stderrFH), !chunk.isEmpty {
                accumulator.appendStderr(chunk)
            }
        }

        let stdoutFH = outPipe.fileHandleForReading
        let readySemaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var signaled = false
            while let chunk = readAvailablePipeChunk(from: stdoutFH), !chunk.isEmpty {
                if accumulator.appendStdout(chunk) != nil && !signaled {
                    signaled = true
                    readySemaphore.signal()
                }
            }
            if !signaled {
                _ = accumulator.finalizeEOF()
                readySemaphore.signal()
            }
        }

        if readySemaphore.wait(timeout: .now() + 60.0) == .timedOut {
            if !accumulator.snapshotPartialStdout().isEmpty {
                _ = readySemaphore.wait(timeout: .now() + 5.0)
            }
        }

        let lineData = accumulator.snapshotCompletedLine() ?? Data()
        guard !lineData.isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
              let host = obj["host"] as? String,
              let tcpPortInt = (obj["tcp_port"] as? NSNumber)?.intValue,
              let httpPortInt = (obj["http_port"] as? NSNumber)?.intValue,
              let httpBase = obj["http_base_url"] as? String,
              let udpPortInt = (obj["udp_tunnel_port"] as? NSNumber)?.intValue,
              let rawGateways = obj["gateways"] as? [[String: Any]]
        else {
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(startedAt))
            let partialOut = String(data: accumulator.snapshotPartialStdout(), encoding: .utf8) ?? "<non-utf8>"
            let errText = accumulator.snapshotStderrString()
            let runningState = proc.isRunning ? "running" : "exited(\(proc.terminationStatus))"
            FileHandle.standardError.write(Data(
                "htplatform_mock_server.py ready JSON failed after \(elapsed)s [\(runningState)]: stdout='\(partialOut)' stderr='\(errText)'\n".utf8
            ))
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            return nil
        }

        let parsedGateways: [RA2HTServerNode] = rawGateways.compactMap { g in
            guard let gid = g["id"] as? String,
                  let gname = g["displayName"] as? String,
                  let ghost = g["host"] as? String,
                  let gport = (g["port"] as? NSNumber)?.intValue
            else {
                return nil
            }
            return RA2HTServerNode(
                id: gid,
                displayName: gname,
                host: ghost,
                port: UInt16(gport),
                latencyMs: nil,
                isCustom: false
            )
        }

        self.process = proc
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        self.manifest = MockClusterManifest(
            host: host,
            tcpPort: UInt16(tcpPortInt),
            httpPort: Int32(httpPortInt),
            httpBaseURL: httpBase,
            udpTunnelPort: Int32(udpPortInt),
            gateways: parsedGateways
        )
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }
}

private func testCrossProcessIntegrationWithMockServer() {
    guard let repoRootPath = ProcessInfo.processInfo.environment["RA2_REPO_ROOT_PATH"],
          let server = RunningMockServerProcess(repoRootPath: repoRootPath)
    else {
        check(false, "launched lobby/htplatform_mock_server.py --print-ready-json child process")
        return
    }
    defer { server.stop() }
    check(
        server.manifest.gateways.count == 3 && server.manifest.tcpPort > 0 && server.manifest.httpPort > 0,
        "booted htplatform_mock_server.py cluster (TCP :\(server.manifest.tcpPort), HTTP :\(server.manifest.httpPort), UDP :\(server.manifest.udpTunnelPort))"
    )

    let workDir = makeTempDir("ht-e2e")
    defer { try? FileManager.default.removeItem(at: workDir) }

    let assetsDir = workDir.appendingPathComponent("Assets", isDirectory: true)
    let alphaUserDir = workDir.appendingPathComponent("AlphaUser", isDirectory: true)
    let bravoUserDir = workDir.appendingPathComponent("BravoUser", isDirectory: true)
    let alphaCacheDir = workDir.appendingPathComponent("AlphaCache", isDirectory: true)
    let bravoCacheDir = workDir.appendingPathComponent("BravoCache", isDirectory: true)
    for dir in [assetsDir, alphaUserDir, bravoUserDir, alphaCacheDir, bravoCacheDir] {
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    // Provide spawner.xdp in Assets directory for deterministic launch commit verification
    let syntheticXDP = Data("; YR 1.001 Spawner Rules Test Fixture\r\n[General]\r\nName=YR\r\n".utf8)
    try! syntheticXDP.write(to: assetsDir.appendingPathComponent("spawner.xdp"))

    let suiteAlpha = UserDefaults(suiteName: "com.ra2ipad.httest.alpha.\(UUID().uuidString)")!
    let suiteBravo = UserDefaults(suiteName: "com.ra2ipad.httest.bravo.\(UUID().uuidString)")!
    let keychainAlpha = RA2HTInMemoryKeychainStore()
    let keychainBravo = RA2HTInMemoryKeychainStore()

    func makeAdapter(
        clientId: String,
        keychain: RA2HTInMemoryKeychainStore,
        defaults: UserDefaults,
        userDir: URL,
        cacheDir: URL
    ) -> RA2HTPlatformLobbyAdapter {
        let cfg = RA2HTPlatformLobbyAdapter.Configuration(
            clientId: clientId,
            initialServerNodes: server.manifest.gateways,
            initialActiveServerId: server.manifest.gateways[0].id,
            keychainStore: keychain,
            userDefaults: defaults,
            assetDirectoriesProvider: { [assetsDir] },
            userDirectoryProvider: { userDir },
            mapCacheDirectoryProvider: { cacheDir },
            mapMirrorBaseURLs: ["\(server.manifest.httpBaseURL)/maps/", "\(server.manifest.httpBaseURL)/"],
            roomListCoalesceInterval: 0.25,
            connectTimeoutMs: 3000,
            probeTimeoutMs: 600,
            rpcTimeoutSec: 5.0,
            autoReconnectEnabled: true,
            maxReconnectAttempts: 3,
            reconnectBaseDelaySec: 0.15
        )
        return RA2HTPlatformLobbyAdapter(configuration: cfg)
    }

    // 4.1 Auth failure modes (wrong password, banned, verification challenge) & first-time nickname setup
    let newbieKeychain = RA2HTInMemoryKeychainStore()
    let newbieAdapter = makeAdapter(
        clientId: "ipad-newbie",
        keychain: newbieKeychain,
        defaults: suiteAlpha,
        userDir: alphaUserDir,
        cacheDir: alphaCacheDir
    )

    var badPwdFailedSpecific = false
    newbieAdapter.login(with: RA2HTCredentials(
        username: "commander_alpha",
        password: "wrong-password",
        verificationCode: nil,
        rememberInKeychain: false
    )) { res in
        if case .failure(.invalidConfiguration(let msg)) = res {
            badPwdFailedSpecific = !msg.isEmpty
                && msg != RA2LobbyError.unauthorized.localizedDescription
                && !containsCJKOrFullwidth(msg)
        }
    }
    check(waitUntil { badPwdFailedSpecific }, "loginres==0 wrong password propagates specific English restext instead of generic .unauthorized")

    var bannedFailedEnglish = false
    newbieAdapter.login(with: RA2HTCredentials(
        username: "banned_tester",
        password: "mock-banned-password",
        verificationCode: nil,
        rememberInKeychain: false
    )) { res in
        if case .failure(.invalidConfiguration(let msg)) = res {
            bannedFailedEnglish = !msg.isEmpty && !containsCJKOrFullwidth(msg)
        }
    }
    check(waitUntil { bannedFailedEnglish }, "banned account returns clean English .invalidConfiguration")

    var verifyNeeded = false
    newbieAdapter.login(with: RA2HTCredentials(
        username: "verify_tester",
        password: "mock-verify-password",
        verificationCode: nil,
        rememberInKeychain: false
    )) { res in
        if case .failure(.notReady) = res { verifyNeeded = true }
    }
    check(waitUntil { verifyNeeded }, "account requiring verification code returns .notReady when code omitted")

    var verifySucceeded = false
    newbieAdapter.login(with: RA2HTCredentials(
        username: "verify_tester",
        password: "mock-verify-password",
        verificationCode: "8888",
        rememberInKeychain: false
    )) { res in
        if case .success(let prof) = res, prof.nickname == "VerifyTester" {
            verifySucceeded = true
        }
    }
    check(waitUntil { verifySucceeded }, "account requiring verification code succeeds when valid code supplied")
    var loggedOutVerify = false
    newbieAdapter.logout { loggedOutVerify = true }
    _ = waitUntil { loggedOutVerify }

    // First-time nickname setup flow (`newbie_nonick` -> `.nicknameSetupRequired` -> `submitInitialNickname`)
    var hitNickRequired = false
    newbieAdapter.login(with: RA2HTCredentials(
        username: "newbie_nonick",
        password: "mock-newbie-password",
        verificationCode: nil,
        rememberInKeychain: true
    )) { res in
        if case .failure(.notReady) = res,
           case .nicknameSetupRequired(let uid) = newbieAdapter.connectionPhase,
           uid == 10004
        {
            hitNickRequired = true
        }
    }
    check(waitUntil { hitNickRequired }, "empty-nick account transitions to .nicknameSetupRequired(uid: 10004)")

    var nickCommittedProfile: RA2HTUserProfile?
    newbieAdapter.submitInitialNickname("NewPadHero") { res in
        if case .success(let prof) = res {
            nickCommittedProfile = prof
        }
    }
    check(
        waitUntil { nickCommittedProfile != nil && newbieAdapter.roomDirectorySnapshot.totalOnlineRoomsCount >= 30 }
            && nickCommittedProfile?.nickname == "NewPadHero"
            && newbieAdapter.connectionPhase == .authenticated(nickCommittedProfile!),
        "submitInitialNickname commits nickname (mtype 110/106 key=1) and hydrates lobby room directory"
    )
    var newbieLoggedOut = false
    newbieAdapter.logout { newbieLoggedOut = true }
    _ = waitUntil { newbieLoggedOut }

    // 4.2 Multi-server 3-sample concurrent RTT probing & custom server upsert
    let alphaAdapter = makeAdapter(
        clientId: "ipad-alpha",
        keychain: keychainAlpha,
        defaults: suiteAlpha,
        userDir: alphaUserDir,
        cacheDir: alphaCacheDir
    )
    let bravoAdapter = makeAdapter(
        clientId: "ipad-bravo",
        keychain: keychainBravo,
        defaults: suiteBravo,
        userDir: bravoUserDir,
        cacheDir: bravoCacheDir
    )

    alphaAdapter.upsertCustomServer(RA2HTServerNode(
        id: "custom-dead",
        displayName: "Unreachable Custom Relay",
        host: "127.0.0.1",
        port: 1,
        latencyMs: nil,
        isCustom: true
    ))
    var probedNodes: [RA2HTServerNode] = []
    alphaAdapter.onServerNodesChanged = { nodes, _ in
        probedNodes = nodes
    }
    alphaAdapter.probeServerLatencies()
    check(
        waitUntil {
            probedNodes.count == 4 && probedNodes.allSatisfy { $0.latencyMs != nil }
        },
        "probeServerLatencies completes 3-sample concurrent TCP RTT probes across all configured gateways"
    )
    let liveLatencies = probedNodes.filter { !$0.isCustom }.compactMap { $0.latencyMs }
    let deadLatency = probedNodes.first(where: { $0.id == "custom-dead" })?.latencyMs
    check(
        liveLatencies.count == 3 && liveLatencies.allSatisfy({ $0 >= 0 }) && deadLatency == -1,
        "live mock gateways report non-negative ms latency while unreachable custom relay reports -1"
    )

    // 4.3 Login Alpha & Bravo, verify Keychain persistence, offline chat hydration, and server switching
    var alphaProfile: RA2HTUserProfile?
    alphaAdapter.login(with: RA2HTCredentials(
        username: "commander_alpha",
        password: "mock-alpha-password",
        verificationCode: nil,
        rememberInKeychain: true
    )) { res in
        if case .success(let p) = res { alphaProfile = p }
    }
    var bravoProfile: RA2HTUserProfile?
    bravoAdapter.login(with: RA2HTCredentials(
        username: "commander_bravo",
        password: "mock-bravo-password",
        verificationCode: nil,
        rememberInKeychain: true
    )) { res in
        if case .success(let p) = res { bravoProfile = p }
    }
    check(
        waitUntil {
            alphaProfile != nil
                && bravoProfile != nil
                && alphaAdapter.roomDirectorySnapshot.totalOnlineRoomsCount >= 35
                && !bravoAdapter.friends.isEmpty
        },
        "commander_alpha and commander_bravo authenticated with GB18030 nicknames and hydrated multi-shard room directory"
    )
    check(
        keychainAlpha.readCredentials()?.username == "commander_alpha"
            && keychainAlpha.readSession()?.uid == 10001
            && suiteAlpha.string(forKey: "password") == nil,
        "credentials and bearer token are stored exclusively in Keychain store (0 plaintext secrets in UserDefaults)"
    )
    let bravoOfflineThread = bravoAdapter.chatMessages(forFriendUid: 10001)
    check(
        bravoOfflineThread.count == 1
            && bravoOfflineThread.first?.text == "Offline ping from Alpha"
            && bravoAdapter.friends.first(where: { $0.uid == 10001 })?.unreadMessageCount == 1,
        "Bravo received queued offline private chat and unread badge count on login (_308 MSGType=1)"
    )

    // Switch Alpha to secondary gateway (`direct-line-1`) and verify seamless teardown + re-auth + room hydration
    var switchedNode: RA2HTServerNode?
    alphaAdapter.switchServer(serverId: "direct-line-1") { res in
        if case .success(let n) = res { switchedNode = n }
    }
    check(
        waitUntil {
            switchedNode?.id == "direct-line-1"
                && alphaAdapter.activeServerId == "direct-line-1"
                && alphaAdapter.roomDirectorySnapshot.totalOnlineRoomsCount >= 35
        },
        "switchServer tears down old TCP session (key=22), connects to direct-line-1, re-authenticates, and re-hydrates rooms"
    )

    // 4.4 High-frequency burst (`POST /mock/burst`), freeze-on-scroll & unlisted room-number direct join
    let preFreezeOrder = alphaAdapter.roomDirectorySnapshot.rooms.map { $0.displayRoomNumber }
    alphaAdapter.setRoomDirectoryFrozen(true)
    check(alphaAdapter.roomDirectorySnapshot.isFrozen, "Alpha froze room directory during scroll")

    let burstBody = Data("{\"ticks\":6,\"interval_ms\":10,\"shard_id\":1}".utf8)
    let burstResp = RA2POSIXHTTPClient.request(
        host: server.manifest.host,
        port: server.manifest.httpPort,
        method: "POST",
        pathAndQuery: "/mock/burst",
        body: burstBody
    )
    var burstOK = false
    if case .success(let r) = burstResp, r.statusCode == 200 { burstOK = true }
    pumpMainRunLoop(for: 0.35)
    check(
        burstOK
            && alphaAdapter.roomDirectorySnapshot.isFrozen
            && alphaAdapter.roomDirectorySnapshot.pendingBufferedUpdatesCount >= 1
            && alphaAdapter.roomDirectorySnapshot.rooms.map({ $0.displayRoomNumber }) == preFreezeOrder,
        "high-frequency _304RoomList burst increments pendingBufferedUpdatesCount without mutating frozen rooms"
    )

    // Search while frozen (0 ms lag)
    if let sampleNum = preFreezeOrder.first {
        alphaAdapter.updateRoomQuery(RA2HTRoomQuery(searchText: String(sampleNum)))
        check(
            alphaAdapter.roomDirectorySnapshot.rooms.contains(where: { $0.displayRoomNumber == sampleNum }),
            "updateRoomQuery filters immediately with 0 ms lag while directory is frozen"
        )
    }
    alphaAdapter.updateRoomQuery(RA2HTRoomQuery())
    alphaAdapter.setRoomDirectoryFrozen(false)
    check(
        !alphaAdapter.roomDirectorySnapshot.isFrozen
            && alphaAdapter.roomDirectorySnapshot.pendingBufferedUpdatesCount == 0
            && alphaAdapter.roomDirectorySnapshot.rooms.map({ $0.displayRoomNumber }) == preFreezeOrder,
        "unfreezing flushes live player counts while keeping deterministic anti-jumping row order"
    )

    // Direct join unlisted private room by short display room number (`85001 + 35 = 85036`, password `"secret"`)
    let unlistedFakeRoomNumber: Int32 = 85036
    var wrongPwdJoinRejected = false
    alphaAdapter.joinRoomByNumber(unlistedFakeRoomNumber, password: "wrong") { res in
        if case .failure(.unauthorized) = res { wrongPwdJoinRejected = true }
    }
    check(waitUntil { wrongPwdJoinRejected }, "joinRoomByNumber with wrong password returns .unauthorized")

    var unlistedJoinedSnap: RA2RoomStateSnapshot?
    alphaAdapter.joinRoomByNumber(unlistedFakeRoomNumber, password: "secret") { res in
        if case .success(let snap) = res { unlistedJoinedSnap = snap }
    }
    check(
        waitUntil { unlistedJoinedSnap != nil } && alphaAdapter.isInRoom && unlistedJoinedSnap?.roomId == "85036",
        "joinRoomByNumber joins unlisted private password room by fakeroomid #85036"
    )

    // Verify switchServer guard while inside an active room
    var blockedSwitchWhileInRoom = false
    alphaAdapter.switchServer(serverId: "official-main") { res in
        if case .failure(.invalidConfiguration) = res { blockedSwitchWhileInRoom = true }
    }
    check(waitUntil { blockedSwitchWhileInRoom }, "switchServer rejects server change while inside an active room")

    var leftUnlisted = false
    alphaAdapter.leaveOrCloseRoom { leftUnlisted = true }
    check(waitUntil { leftUnlisted && !alphaAdapter.isInRoom }, "leaveOrCloseRoom exits room cleanly (mtype=104 datatype=1)")

    // 4.5 Create 8-slot room, invite friend, HTTP .ra2mp map sync, mutations, dotted-IPv4 launch & post-match reset
    var createdSnap: RA2RoomStateSnapshot?
    alphaAdapter.createRoom(RA2LobbyCreateRoomParams(
        roomName: "iPad HT E2E Room",
        hostNickname: "Alpha"
    )) { res in
        if case .success(let s) = res { createdSnap = s }
    }
    check(
        waitUntil { createdSnap != nil } && alphaAdapter.isHosting && alphaAdapter.isInRoom,
        "Alpha created 8-slot HTPlatform room and received _302RoomInfo snapshot"
    )

    // Host switches map to custom encrypted `.ra2mp` map `custom_urban_duel`, adds Hard AI in slot 3, sets credits=20000
    var mutatedSlots = alphaAdapter.currentRoomSnapshot!.slots
    mutatedSlots[0].side = 1
    mutatedSlots[0].color = 0
    mutatedSlots[0].pos = "0"
    mutatedSlots[0].team = 1
    mutatedSlots[2] = RA2RoomSlot.aiSlot(number: 3, difficulty: 0, side: 9, color: 4)
    mutatedSlots[2].pos = "3"
    mutatedSlots[2].team = 2

    var mutatedSettings = alphaAdapter.currentRoomSnapshot!.settings
    mutatedSettings.mapName = "custom_urban_duel"
    mutatedSettings.credits = 20000
    mutatedSettings.unitCount = 5

    var updatedHostSnap: RA2RoomStateSnapshot?
    alphaAdapter.updateRoom(RA2LobbyRoomUpdateMutation(
        settings: mutatedSettings,
        slots: mutatedSlots
    )) { res in
        if case .success(let s) = res { updatedHostSnap = s }
    }
    check(
        waitUntil {
            updatedHostSnap != nil
                && alphaAdapter.currentRoomSnapshot?.settings.mapName == "custom_urban_duel"
                && alphaAdapter.currentRoomSnapshot?.settings.credits == 20000
                && alphaAdapter.currentRoomSnapshot?.slots[2].kind == .ai
        },
        "updateRoom dispatches mtype=102 mutations (map key=36, AI slot key=38, credits/units key=39, side/pos/team keys=31..34)"
    )

    // Alpha invites Bravo (`uid=10002`) via 1-on-1 friend invite (`mtype=108, key=7`)
    var receivedInvite: RA2HTRoomInvite?
    bravoAdapter.onRoomInviteReceived = { inv in
        receivedInvite = inv
    }
    var inviteSentOK = false
    alphaAdapter.sendRoomInvite(toFriendUid: 10002) { res in
        if case .success = res { inviteSentOK = true }
    }
    check(
        waitUntil { inviteSentOK && receivedInvite != nil }
            && receivedInvite?.senderUid == 10001,
        "Alpha sent 1-on-1 friend room invite and Bravo received RA2HTRoomInvite (_308 MSGType=6)"
    )

    // Bravo accepts invite -> joins Alpha's room & auto-downloads custom_urban_duel.ra2mp!
    var bravoRoomSnap: RA2RoomStateSnapshot?
    bravoAdapter.acceptRoomInvite(receivedInvite!, password: nil) { res in
        if case .success(let s) = res { bravoRoomSnap = s }
    }
    check(
        waitUntil { bravoRoomSnap != nil && alphaAdapter.currentRoomSnapshot?.humanCount == 2 },
        "Bravo accepted room invite and joined Alpha's room (both adapters show 2 humans + 1 AI)"
    )

    // Bravo marks Ready (`mtype=102, key=40`) — triggers automatic .ra2mp HTTP download & decryption
    var bravoReadySnap: RA2RoomStateSnapshot?
    bravoAdapter.setReady(true) { res in
        if case .success(let s) = res { bravoReadySnap = s }
    }
    check(
        waitUntil {
            bravoReadySnap != nil && alphaAdapter.currentRoomSnapshot?.allGuestsReady == true
        },
        "Bravo downloaded custom_urban_duel.ra2mp and toggled Ready (host sees allGuestsReady == true)"
    )
    let cachedCustomMapURL = bravoCacheDir.appendingPathComponent("custom_urban_duel.map")
    let cachedMapText = (try? String(contentsOf: cachedCustomMapURL, encoding: .utf8)) ?? ""
    check(
        cachedMapText.contains("Name=Custom Urban Duel [4]"),
        "Bravo decrypted and cached custom_urban_duel.ra2mp to HTMaps/custom_urban_duel.map over HTTP"
    )

    // Alpha starts match -> both receive _305GameStart & write launch files with dotted-IPv4 [Tunnel] Ip
    var alphaLaunch: RA2LobbyLaunchContext?
    var bravoLaunch: RA2LobbyLaunchContext?
    alphaAdapter.onMatchLaunch = { ctx in alphaLaunch = ctx }
    bravoAdapter.onMatchLaunch = { ctx in bravoLaunch = ctx }

    var startCallSucceeded = false
    alphaAdapter.startMatch { res in
        if case .success = res { startCallSucceeded = true }
    }
    check(
        waitUntil { startCallSucceeded && alphaLaunch != nil && bravoLaunch != nil },
        "startMatch triggers _305GameStart on both Host and Guest and commits launch files"
    )

    let alphaSpawnText = (try? String(contentsOf: alphaUserDir.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    let bravoSpawnText = (try? String(contentsOf: bravoUserDir.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    let expectedTunnelBlock = "[Tunnel]\r\nIp=\(server.manifest.host)\r\nPort=\(server.manifest.udpTunnelPort)\r\n"
    check(
        alphaSpawnText.contains(expectedTunnelBlock)
            && bravoSpawnText.contains(expectedTunnelBlock)
            && alphaSpawnText.contains("Port=28581\r\n")
            && bravoSpawnText.contains("Port=28582\r\n")
            && alphaSpawnText.contains("Credits=20000\r\n")
            && FileManager.default.fileExists(atPath: alphaUserDir.appendingPathComponent("mp.dat").path)
            && FileManager.default.fileExists(atPath: alphaUserDir.appendingPathComponent("spawner.xdp").path),
        "committed spawn.ini on both peers uses dotted-quad [Tunnel] Ip=\(server.manifest.host), perspective-rotated ports, and mp.dat/spawner.xdp"
    )

    // Post-match return (`reportMatchDone` -> `mtype=102, key=45`)
    var alphaDoneOK = false
    var bravoDoneOK = false
    alphaAdapter.reportMatchDone(jobId: alphaLaunch!.job.jobId, exitCode: 0) { ok in alphaDoneOK = ok }
    bravoAdapter.reportMatchDone(jobId: bravoLaunch!.job.jobId, exitCode: 0) { ok in bravoDoneOK = ok }
    check(
        waitUntil {
            alphaDoneOK && bravoDoneOK && alphaAdapter.currentRoomSnapshot?.status == .waiting
        },
        "reportMatchDone sends mtype=102 key=45 and resets room back to Waiting state"
    )

    // 4.6 1-on-1 GB18030 private chat & unread counter lifecycle
    let chatMsgText = "GG! Rematch on \u{51b0}\u{5929}\u{96ea}\u{5730}?"
    var sentMsgOK = false
    alphaAdapter.sendPrivateMessage(toFriendUid: 10002, text: chatMsgText) { res in
        if case .success = res { sentMsgOK = true }
    }
    check(
        waitUntil {
            sentMsgOK && bravoAdapter.chatMessages(forFriendUid: 10001).contains(where: { $0.text == chatMsgText })
        },
        "1-on-1 GB18030 private chat message delivered from Alpha to Bravo (_308 MSGType=5)"
    )
    bravoAdapter.markChatThreadRead(friendUid: 10001)
    check(
        bravoAdapter.friends.first(where: { $0.uid == 10001 })?.unreadMessageCount == 0,
        "markChatThreadRead zeroes friend unreadMessageCount immediately"
    )

    // 4.7 Transient TCP disconnect -> automatic fast session re-bind (`mtype=106, key=21`)
    // Test direct session re-bind using a fresh adapter pre-seeded with Alpha's active session token:
    // Simulates resuming an existing session via key=21 re-bind on a new TCP socket!
    var sawReconnectingOrRebound = false
    alphaAdapter.onConnectionPhaseChanged = { phase in
        if case .reconnecting = phase {
            sawReconnectingOrRebound = true
        }
    }
    // Force an abrupt server-side drop on Alpha by logging in a temporary raw socket or closing FD:
    // Even simpler: open a raw TCP connection that sends key=21 with Alpha's token to kick Alpha's old socket,
    // which causes the server to close Alpha's old TCP socket -> Alpha automatically detects EOF and re-binds via key=21!
    if let storedSess = keychainAlpha.readSession(),
       let tokData = Data(base64Encoded: storedSess.tokenBase64),
       let activeGw = alphaAdapter.serverNodes.first(where: { $0.id == alphaAdapter.activeServerId }),
       case .success(let probeConn) = RA2HTTCPConnection.connect(host: activeGw.host, port: activeGw.port, timeoutMs: 2000)
    {
        let hijackRebind = RA2HTWireChangeParam(
            key: RA2HTGlobalOpKey.reconnectRebind,
            valint1: storedSess.uid,
            valstrBytes: tokData
        )
        _ = probeConn.sendBag(RA2HTWireNetBag(
            mtype: RA2HTOpcode.c2gGlobalOp,
            uid: storedSess.uid,
            token: tokData,
            anyTypeName: "c2g_ChangeParam",
            anyPayload: hijackRebind.encode()
        ))
        Thread.sleep(forTimeInterval: 0.08)
        probeConn.closeGracefully()

        let recovered = waitUntil(timeout: 5.0) {
            if case .authenticated(let p) = alphaAdapter.connectionPhase {
                return sawReconnectingOrRebound && p.uid == 10001
            }
            return false
        }
        check(
            recovered && alphaAdapter.isInRoom,
            "transient TCP drop triggers automatic .reconnecting -> mtype=106 key=21 fast session re-bind and restores room state"
        )
    } else {
        check(false, "prepared transient TCP drop test fixture for mtype=106 key=21 re-bind")
    }

    // Clean logout on both clients
    var alphaOut = false
    var bravoOut = false
    alphaAdapter.logout { alphaOut = true }
    bravoAdapter.logout { bravoOut = true }
    check(
        waitUntil { alphaOut && bravoOut }
            && alphaAdapter.connectionPhase == .disconnected(reason: nil)
            && bravoAdapter.connectionPhase == .disconnected(reason: nil),
        "graceful logout (mtype=106 key=22) tears down TCP sessions cleanly"
    )
}

func runAllHTPlatformAdapterTests() -> Int32 {
    testSourceBoundaryAndZeroCJKAudit()
    testWireCodecFramingRA2MPAndSpawnSynthesis()
    testRoomDirectoryAntiJitterAndFreezeStore()
    testCrossProcessIntegrationWithMockServer()

    if failureLabels.isEmpty {
        print("ALL \(passCount) HTPLATFORM ADAPTER TESTS PASSED")
        return 0
    } else {
        print("FAILED \(failureLabels.count) TEST(S): \(failureLabels)")
        return 1
    }
}

exit(runAllHTPlatformAdapterTests())
#endif
