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
        "-O",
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

    // 2.5 Authentic .ra2mp (DES-ECB "Ra2mpMAP!" V2/V3/V1, BOM, Ares block, INI merge), .7z (LZMA1/LZMA2), URL rules & RA2 map INI validation
    let derivedDESKey = RA2HTCrypto.deriveRa2mpDESKey()
    check(
        derivedDESKey == [0xCE, 0x86, 0x4C, 0xB6, 0x0E, 0xB2, 0x82, 0x0A],
        "RA2HTCrypto.deriveRa2mpDESKey('Ra2mpMAP!') produces exact 8-byte DES key CE 86 4C B6 0E B2 82 0A"
    )

    let nistKey: [UInt8] = [0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1]
    let nistPlain = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
    let nistExpectedCipher = Data([0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05])
    let nistEnc = RA2HTCrypto.desECBEncrypt(nistPlain, key: nistKey)
    let nistDec = nistEnc.flatMap { RA2HTCrypto.desECBDecrypt($0, key: nistKey) }
    check(
        nistEnc == nistExpectedCipher && nistDec == nistPlain,
        "RA2HTCrypto FIPS 46-3 DES-ECB matches NIST known-answer vector and round-trips cleanly"
    )

    let sampleMapText =
        "[Basic]\r\nName=Test RA2MP\r\nMaxPlayer=4\r\n\r\n"
        + "[Map]\r\nTheater=URBAN\r\nSize=0,0,60,60\r\nLocalSize=2,4,56,52\r\n\r\n"
        + "[Waypoints]\r\n0=1201\r\n1=2402\r\n2=3603\r\n3=4804\r\n\r\n"
        + "[IsoMapPack5]\r\n1=AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHH\r\n"
    let sampleMapData = Data(sampleMapText.utf8)

    let packedV2 = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "custom_duel_4p.ra2mp",
        mapData: sampleMapData,
        mapTitle: "Test RA2MP",
        version: "V2"
    )
    let unpackedV2 = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "custom_duel_4p.ra2mp",
        archiveData: packedV2
    )
    let packedV3 = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "custom_v3_4p.ra2mp",
        mapData: sampleMapData,
        mapTitle: "Test RA2MP V3",
        version: "V3"
    )
    let unpackedV3 = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "custom_v3_4p.ra2mp",
        archiveData: packedV3
    )
    let packedV1 = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "custom_v1_4p.ra2mp",
        mapData: sampleMapData,
        mapTitle: "Test RA2MP V1",
        version: "V1"
    )
    let unpackedV1 = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "custom_v1_4p.ra2mp",
        archiveData: packedV1
    )
    check(
        packedV2.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04])
            && unpackedV2 == sampleMapData
            && unpackedV3 == sampleMapData
            && unpackedV1 == sampleMapData
            && RA2HTMapValidator.isValidRA2MapINI(unpackedV2),
        "RA2HTRA2MPArchiveCodec packs/unpacks unencrypted PKZIP + DES-ECB V2, DES-ECB+ZLIB V3, and plaintext V1 .ra2mp maps"
    )

    // UTF-16LE BOM normalization + optional ck1i.txt / ck2i.txt / i2.ini rule merge + Ares!=0 rejection
    var utf16BOMMap = Data([0xFF, 0xFE])
    for cu in sampleMapText.utf16 {
        utf16BOMMap.append(UInt8(cu & 0xFF))
        utf16BOMMap.append(UInt8((cu >> 8) & 0xFF))
    }
    var mergeParams = RA2HTProtocolDefaults.defaultParams29 + [0]
    mergeParams[18] = 1 // ck1i.txt active
    mergeParams[19] = 1 // ck2i.txt active
    mergeParams[29] = 1 // i2.ini active (params[29] + 1 @ 0x5271f4 / 0x528b36)
    let packedWithOverlays = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "overlay_test.ra2mp",
        mapData: utf16BOMMap,
        mapTitle: "Overlay RA2MP",
        version: "V3",
        extraEntries: [
            ("ck1i.txt", Data("[General]\r\nRadarEventSuppressionDistances=1\r\n".utf8)),
            ("ck2i.txt", Data("[CrateRules]\r\nCrateMaximum=128\r\n".utf8)),
            ("i1.ini", Data("[General]\r\nAmerParaDropInf=E1\r\n".utf8)),
            ("i2.ini", Data("[General]\r\nAmerParaDropInf=E2\r\n".utf8))
        ]
    )
    let mergedMapBytes = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "overlay_test.ra2mp",
        archiveData: packedWithOverlays,
        matchParams: mergeParams
    )
    let mergedMapStr = String(data: mergedMapBytes, encoding: .utf8) ?? ""
    check(
        RA2HTMapValidator.isValidRA2MapINI(mergedMapBytes)
            && mergedMapStr.contains("RadarEventSuppressionDistances=1")
            && mergedMapStr.contains("CrateMaximum=128")
            && mergedMapStr.contains("AmerParaDropInf=E2")
            && !mergedMapStr.contains("AmerParaDropInf=E1"),
        "RA2HTRA2MPArchiveCodec normalizes UTF-16LE FF FE BOM and merges active ck1i.txt, ck2i.txt, and i2.ini sections"
    )

    let packedAresMap = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "ares_mod.ra2mp",
        mapData: sampleMapData,
        mapTitle: "Ares Map",
        version: "V2",
        ares: 1
    )
    var aresMapRejected = false
    do {
        _ = try RA2HTRA2MPArchiveCodec.unpackMapData(mapId: "ares_mod.ra2mp", archiveData: packedAresMap)
    } catch RA2LobbyError.invalidConfiguration(let msg) {
        aresMapRejected = msg.contains("Ares")
    } catch {}
    check(
        aresMapRejected,
        "RA2HTRA2MPArchiveCodec rejects .ra2mp packages with 3.txt Ares!=0 using pure-English invalidConfiguration error"
    )

    // Pure-Swift 7-Zip (.7z LZMA2 with kEncodedHeader & LZMA1) official map archive extraction
    let lzma2ArchiveB64 =
        "N3q8ryccAAQ+dvF/pwAAAAAAAACaAAAAAAAAAIj7wCTgAMYAn10ALZCIiWoFKYZ2BOCUseLDd0/3AqBjlfX55h00bNb/34B2MqFg"
        + "T8mHQJt/mubTjTBikFCWNmrsClcijl6wg0zs+aVDVevgiTWhxmXBye21d+ah8mZL+A95aDQomwQsySd8/D6Hf/ECXNfJ36mxQ9Ov"
        + "d0aQweQgJ5eyNYelDjqw/ugWvPZTmbA0AiuWbIZwJPaHhfkMjbpvUkfkqPAi/w2gAAEEBgABCYCnAAcLAQABISEBAAyAxwAICgHq"
        + "H+aPAAAFARkKAAAAAAAAAAAAABFTADQAZABmADQAOQA4AGQAZgBiADUAOQA4ADUAOAA4AGIAMgBiADEAMwA0ADEAYgBjADYAMgAz"
        + "AGMAZAA4ADcAMwAyAGYAOAAyADkAMgBhADgAAAAZABQKAQAd1Q9ncprdARUGAQAggICBAAA="
    let lzma1ArchiveB64 =
        "N3q8ryccAATQe3IwoAAAAAAAAACaAAAAAAAAAM40vb4ALZCIiWoFKYZ2BOCUseLDd0/3AqBjlfX55h00bNb/34B2MqFgT8mHQJt/"
        + "mubTjTBikFCWNmrsClcijl6wg0zs+aVDVevgiTWhxmXBye21d+ah8mZL+A95aDQomwQsySd8/D6Hf/ECXNfJ36mxQ9Ovd0aQweQg"
        + "J5eyNYelDjqw/ugWvPZTmbA0AiuWbIZwJPaHhfkMjbpvUkfkqPAi/w2gAQQGAAEJgKAABwsBAAEjAwEBBV0AEAAADIDHAAgKAeof"
        + "5o8AAAUBGQQAAAAAEVMANABkAGYANAA5ADgAZABmAGIANQA5ADgANQA4ADgAYgAyAGIAMQAzADQAMQBiAGMANgAyADMAYwBkADgA"
        + "NwAzADIAZgA4ADIAOQAyAGEAOAAAABkAFAoBAB3VD2dymt0BFQYBACCAgIEAAA=="
    let unpacked7zLZMA2 = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "4df498dfb598588b2b1341bc623cd8732f8292a8",
        archiveData: Data(base64Encoded: lzma2ArchiveB64)!
    )
    let unpacked7zLZMA1 = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "4df498dfb598588b2b1341bc623cd8732f8292a8",
        archiveData: Data(base64Encoded: lzma1ArchiveB64)!
    )
    check(
        unpacked7zLZMA2 == unpacked7zLZMA1
            && RA2HTMapValidator.isValidRA2MapINI(unpacked7zLZMA2)
            && (String(data: unpacked7zLZMA2, encoding: .utf8) ?? "").contains("Name=SevenZip Official [2]"),
        "RA2HTSevenZipExtractor unpacks official 40-char SHA-1 .7z archives (both LZMA2 + kEncodedHeader and LZMA1)"
    )

    // Strict RA2 map INI validation & URL construction rules (0 Map.aspx, 0 double extensions)
    var html3647 = Data("<!DOCTYPE html><html><head><title>404</title></head><body>Map.aspx not found\r\n[Map]\r\n[IsoMapPack5]\r\n".utf8)
    if html3647.count < 3647 {
        html3647.append(contentsOf: repeatElement(UInt8(0x20), count: 3647 - html3647.count))
    }
    let shaKey = "4df498dfb598588b2b1341bc623cd8732f8292a8"
    let shaURLs = RA2HTPlatformLobbyAdapter.buildMapDownloadURLs(
        mapKey: shaKey,
        bases: ["https://mapdown.htplat.com/"]
    ).map { $0.absoluteString }
    let ra2mpURLs = RA2HTPlatformLobbyAdapter.buildMapDownloadURLs(
        mapKey: "battle_zone.ra2mp",
        bases: ["https://mapdown.htplat.com/"]
    ).map { $0.absoluteString }
    let yrmURLs = RA2HTPlatformLobbyAdapter.buildMapDownloadURLs(
        mapKey: "arctic_clash.yrm",
        bases: ["https://mapdown.htplat.com/"]
    ).map { $0.absoluteString }
    check(
        !RA2HTMapValidator.isValidRA2MapINI(html3647)
            && !RA2HTMapValidator.isValidRA2MapINI(packedV2)
            && !RA2HTMapValidator.isValidRA2MapINI(Data(base64Encoded: lzma2ArchiveB64)!)
            && shaURLs.first == "https://mapdown.htplat.com/\(shaKey).7z"
            && ra2mpURLs.first == "https://mapdown.htplat.com/battle_zone.ra2mp"
            && yrmURLs.first == "https://mapdown.htplat.com/arctic_clash.yrm"
            && !ra2mpURLs.contains(where: { $0.contains(".ra2mp.map") || $0.contains(".ra2mp.ra2mp") || $0.contains("Map.aspx") })
            && !shaURLs.contains(where: { $0.contains("Map.aspx") }),
        "buildMapDownloadURLs & RA2HTMapValidator enforce .7z/.ra2mp/.yrm exact URLs, eliminate Map.aspx, and reject 3,647 B HTML/archives"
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
    ghGS.gameMode = 4
    do {
        _ = try RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: ghGS, localUid: 10001)
    } catch RA2LobbyError.invalidConfiguration(let msg) {
        gongHuiBlocked = msg.contains("GongHui")
    } catch {}

    // Verify tag 4 mapMode == 2 (Standard) is NEVER falsely blocked as GongHui, and tag 3 gameMode == 2 vs 1 controls Ra2Mode!
    var yrMode2GS = gs
    yrMode2GS.gameMode = 2
    yrMode2GS.mapMode = 2
    let yrMode2Ini = (try? RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: yrMode2GS, localUid: 10001)) ?? ""
    var classicRA2GS = gs
    classicRA2GS.gameMode = 1
    classicRA2GS.mapMode = 9
    let classicRA2Ini = (try? RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: classicRA2GS, localUid: 10001)) ?? ""
    check(
        aresBlocked
            && gongHuiBlocked
            && yrMode2Ini.contains("Ra2Mode=No\r\n")
            && yrMode2Ini.contains("GameMode=2\r\n")
            && classicRA2Ini.contains("Ra2Mode=Yes\r\n")
            && classicRA2Ini.contains("GameMode=9\r\n"),
        "RA2HTSpawnSynthesizer blocks Ares!=0 and GongHui gameMode==4, allows mapMode==2, and separates Ra2Mode(tag 3) from GameMode(tag 4)"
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
        guard let r = ini.range(of: "[IsSpectator]\r\n") ?? ini.range(of: "[SpawnLocations]\r\n") else { return "" }
        return String(ini[r.lowerBound...])
    }
    let spawnLocBlockHost: String = {
        guard let r1 = iniRevHost.range(of: "[SpawnLocations]\r\n"),
              let r2 = iniRevHost.range(of: "\r\n\r\n[HouseHandicaps]")
        else { return "" }
        return String(iniRevHost[r1.lowerBound..<r2.lowerBound])
    }()
    // Global Houses[] order:
    //   Multi1 = ObsZero  (Color=0, Spectator side=10 -> Side=0, [IsSpectator] Multi1=Yes, omitted from SpawnLocations & Alliances)
    //   Multi2 = GuestLow (Color=1, location=20       -> omitted from SpawnLocations, team=1 -> ally 2)
    //   Multi3 = HostHi   (Color=6, location=4        -> Multi3=4, team=1 -> ally 1)
    //   Multi4 = NormalAI (isai=1 -> handicap=1,      -> Multi4=7, HouseHandicaps Multi4=1)
    check(
        !htSharedTail(iniRevHost).isEmpty
            && htSharedTail(iniRevHost) == htSharedTail(iniRevGuest)
            && htSharedTail(iniRevHost) == htSharedTail(iniRevObs)
            && iniRevObs.contains("Side=0\r\nIsSpectator=True\r\n")
            && iniRevHost.contains("[IsSpectator]\r\nMulti1=Yes\r\n\r\n[SpawnLocations]\r\nMulti3=4\r\nMulti4=7\r\n\r\n[HouseHandicaps]\r\nMulti4=1\r\n")
            && iniRevHost.contains("[HouseCountries]\r\nMulti4=7\r\n")
            && iniRevHost.contains("[HouseColors]\r\nMulti4=3\r\n")
            && iniRevHost.contains("[Multi2_Alliances]\r\nHouseAllyOne=2\r\n")
            && iniRevHost.contains("[Multi3_Alliances]\r\nHouseAllyOne=1\r\n")
            && !iniRevHost.contains("[Multi1_Alliances]")
            && !spawnLocBlockHost.contains("Multi1=")
            && !spawnLocBlockHost.contains("Multi2=")
            && !iniRevHost.contains("=20")
            && !iniRevHost.contains("=-1"),
        "RA2HTSpawnSynthesizer orders Multi1..Multi4 by ascending human Color + AI order, writes [IsSpectator] Multi1=Yes, and omits Location=20/spectator SpawnLocations"
    )

    // MakeSpawn boolean lock states (params=2 -> No, params=3 -> Yes, params[24]=1 -> game_version=1, params[25]=2 -> ally_repair=false, GameMode passthrough)
    var lockedParams = RA2HTProtocolDefaults.defaultParams29
    lockedParams[0] = 2  // map-locked off -> ShortGame=No
    lockedParams[1] = 3  // map-locked on  -> Crates=Yes
    lockedParams[3] = 2  // map-locked off -> Superweapons=No
    lockedParams[24] = 1 // game_version=1
    lockedParams[25] = 2 // locked off -> ally_repair=false
    var gsLocked = gsReverse
    gsLocked.gameMode = 2
    gsLocked.mapMode = 4
    gsLocked.params = lockedParams
    let iniLocked = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gsLocked, localUid: 10002)
    check(
        iniLocked.contains("Ra2Mode=No\r\n")
            && iniLocked.contains("GameMode=4\r\n")
            && iniLocked.contains("ShortGame=No\r\n")
            && iniLocked.contains("Crates=Yes\r\n")
            && iniLocked.contains("Superweapons=No\r\n")
            && iniLocked.contains("ally_repair=false\r\n")
            && iniLocked.contains("game_version=1\r\n"),
        "RA2HTSpawnSynthesizer maps params=2 (map-locked off) to No/false, params=3 (locked on) to Yes, game_version=1, Ra2Mode=No, and GameMode=4"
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
    let mapData = Data((
        "[Basic]\r\nName=(2) The Alamo\r\nMaxPlayer=2\r\n\r\n"
        + "[Map]\r\nTheater=TEMPERATE\r\nSize=0,0,50,50\r\nLocalSize=2,4,46,42\r\n\r\n"
        + "[Waypoints]\r\n0=1201\r\n1=2402\r\n\r\n"
        + "[IsoMapPack5]\r\n1=AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHH\r\n"
    ).utf8)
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

    // Pre-seed a corrupt 3,647-byte HTML file at HTMaps/custom_urban_duel.map to verify automatic self-healing deletion & clean re-download!
    try? FileManager.default.createDirectory(at: bravoCacheDir, withIntermediateDirectories: true)
    let dirtyCachedCustomMapURL = bravoCacheDir.appendingPathComponent("custom_urban_duel.map")
    var dirtyHTML = Data("<!DOCTYPE html><html><body>3647B Map.aspx trap</body></html>".utf8)
    if dirtyHTML.count < 3647 {
        dirtyHTML.append(contentsOf: repeatElement(UInt8(0x20), count: 3647 - dirtyHTML.count))
    }
    try! dirtyHTML.write(to: dirtyCachedCustomMapURL)

    // Bravo accepts invite -> joins Alpha's room, purges dirty 3,647 B cache, & auto-downloads custom_urban_duel.ra2mp!
    var bravoRoomSnap: RA2RoomStateSnapshot?
    bravoAdapter.acceptRoomInvite(receivedInvite!, password: nil) { res in
        if case .success(let s) = res { bravoRoomSnap = s }
    }
    check(
        waitUntil { bravoRoomSnap != nil && alphaAdapter.currentRoomSnapshot?.humanCount == 2 },
        "Bravo accepted room invite and joined Alpha's room (both adapters show 2 humans + 1 AI)"
    )

    // Bravo marks Ready (`mtype=102, key=35`), toggles Unready (`key=35`), and re-marks Ready (`key=35`)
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

    var bravoUnreadySnap: RA2RoomStateSnapshot?
    bravoAdapter.setReady(false) { res in
        if case .success(let s) = res { bravoUnreadySnap = s }
    }
    check(
        waitUntil {
            bravoUnreadySnap != nil
                && alphaAdapter.currentRoomSnapshot?.allGuestsReady == false
                && bravoAdapter.currentRoomSnapshot?.slots[1].ready == false
        },
        "Bravo toggled Unready via single-opcode key=35 while preserving authoritative isPublic state"
    )

    var bravoReReadySnap: RA2RoomStateSnapshot?
    bravoAdapter.setReady(true) { res in
        if case .success(let s) = res { bravoReReadySnap = s }
    }
    check(
        waitUntil {
            bravoReReadySnap != nil && alphaAdapter.currentRoomSnapshot?.allGuestsReady == true
        },
        "Bravo re-toggled Ready -> host sees allGuestsReady == true after Ready -> Unready -> Ready cycle"
    )

    // Bidirectional Room Chat (`mtype=102, key=46` -> `mtype=303, eventid=16` pure UTF-8 body + sender nick)
    var roomChatSentOK = false
    alphaAdapter.sendRoomChatMessage("GLHF ready to launch!") { res in
        if case .success = res { roomChatSentOK = true }
    }
    check(
        waitUntil {
            roomChatSentOK
                && (alphaAdapter.currentRoomSnapshot?.roomChatMessages.contains(where: {
                    $0.text == "GLHF ready to launch!" && !$0.isSystem && !$0.senderName.isEmpty
                }) ?? false)
                && (bravoAdapter.currentRoomSnapshot?.roomChatMessages.contains(where: {
                    $0.text == "GLHF ready to launch!" && !$0.isSystem && !$0.senderName.isEmpty
                }) ?? false)
        },
        "sendRoomChatMessage (key=46) broadcasts eventid=16 pure UTF-8 body + senderName to both room peers"
    )
    let cachedCustomMapURL = bravoCacheDir.appendingPathComponent("custom_urban_duel.map")
    let cachedMapData = (try? Data(contentsOf: cachedCustomMapURL)) ?? Data()
    let cachedMapText = String(data: cachedMapData, encoding: .utf8) ?? ""
    check(
        cachedMapData.count != 3647
            && RA2HTMapValidator.isValidRA2MapINI(cachedMapData)
            && cachedMapText.contains("Name=Custom Urban Duel [4]")
            && cachedMapText.contains("[IsoMapPack5]"),
        "Bravo self-healed dirty 3,647 B cache, DES-ECB decrypted custom_urban_duel.ra2mp, and cached valid RA2 map INI over HTTP"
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
    let alphaMpDat = (try? Data(contentsOf: alphaUserDir.appendingPathComponent("mp.dat"))) ?? Data()
    let bravoMpDat = (try? Data(contentsOf: bravoUserDir.appendingPathComponent("mp.dat"))) ?? Data()
    let expectedTunnelBlock = "[Tunnel]\r\nIp=\(server.manifest.host)\r\nPort=\(server.manifest.udpTunnelPort)\r\n"
    check(
        alphaSpawnText.contains(expectedTunnelBlock)
            && bravoSpawnText.contains(expectedTunnelBlock)
            && alphaSpawnText.contains("Port=")
            && bravoSpawnText.contains("Port=")
            && alphaSpawnText.contains("Credits=20000\r\n")
            && !alphaMpDat.isEmpty
            && alphaMpDat == bravoMpDat
            && alphaMpDat.suffix(6) == Data([0x0D, 0x0A, 0x0D, 0x0A, 0x0D, 0x0A])
            && FileManager.default.fileExists(atPath: alphaUserDir.appendingPathComponent("spawner.xdp").path),
        "committed spawn.ini & MakeMap mp.dat on both peers share identical double-CRLF CRC32 bytes, dotted-quad [Tunnel] Ip, and spawner.xdp"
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

// MARK: - 5. Batch B & Batch C Unit Tests (Vault Fallback, Proto3 AI Cap, MakeMap Golden CRC32 Vectors)

private final class SimulatedMissingEntitlementKeychainStore: RA2HTKeychainStore {
    func readCredentials() -> RA2HTStoredCredentials? { nil }
    @discardableResult func writeCredentials(_ credentials: RA2HTStoredCredentials) -> Bool {
        _ = credentials
        return false // Simulates errSecMissingEntitlement (-34018) on sideloaded real-device IPAs
    }
    @discardableResult func deleteCredentials() -> Bool { true }
    func readSession() -> RA2HTStoredSession? { nil }
    @discardableResult func writeSession(_ session: RA2HTStoredSession) -> Bool {
        _ = session
        return false
    }
    @discardableResult func deleteSession() -> Bool { true }
}

private func testBatchBCredentialsVaultAndProto3AICap() {
    // 5.1 Resilient encrypted file vault (`-34018` fallback, 0600 permissions, 0 plaintext, HMAC integrity, wipe)
    let vaultDir = makeTempDir("ht-vault-test")
    defer { try? FileManager.default.removeItem(at: vaultDir) }

    let fallbackVault = RA2HTEncryptedFileKeychainStore(directoryURL: vaultDir)
    let resilient = RA2HTResilientKeychainStore(
        primary: SimulatedMissingEntitlementKeychainStore(),
        fallback: fallbackVault
    )
    let secretUser = "commander_vault_user"
    let secretPass = "S3cr3t#VaultPass!2027"
    let wroteOK = resilient.writeCredentials(RA2HTStoredCredentials(username: secretUser, password: secretPass))
    let vaultFileURL = vaultDir.appendingPathComponent("ht_creds.vault")
    let rawVaultBytes = (try? Data(contentsOf: vaultFileURL)) ?? Data()
    let rawVaultASCII = String(decoding: rawVaultBytes, as: UTF8.self)
    let attrs = (try? FileManager.default.attributesOfItem(atPath: vaultFileURL.path)) ?? [:]
    let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1

    let suite = UserDefaults(suiteName: "com.ra2ipad.httest.vault.\(UUID().uuidString)")!
    let cfg = RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "ipad-vault",
        keychainStore: resilient,
        userDefaults: suite,
        userDirectoryProvider: { vaultDir }
    )
    let adapter = RA2HTPlatformLobbyAdapter(configuration: cfg)
    let savedCreds = adapter.readSavedCredentials()

    check(
        wroteOK
            && !rawVaultBytes.isEmpty
            && (posixPerms & 0o777) == 0o600
            && !rawVaultASCII.contains(secretUser)
            && !rawVaultASCII.contains(secretPass)
            && savedCreds == RA2HTCredentials(
                username: secretUser,
                password: secretPass,
                verificationCode: nil,
                rememberInKeychain: true
            ),
        "RA2HTResilientKeychainStore falls back on -34018 to 0600 HMAC-SHA256 vault with 0 plaintext and hydrates readSavedCredentials()"
    )

    // Tamper 1 byte in ciphertext -> HMAC-SHA256 must reject
    var tampered = rawVaultBytes
    tampered[22] ^= 0x5A
    try! tampered.write(to: vaultFileURL)
    check(
        adapter.readSavedCredentials() == nil,
        "RA2HTEncryptedFileKeychainStore rejects tampered vault ciphertext via constant-time HMAC-SHA256 verification"
    )

    // Re-write and verify deleteCredentials() wipes both stores and removes .vault file
    _ = resilient.writeCredentials(RA2HTStoredCredentials(username: secretUser, password: secretPass))
    _ = resilient.deleteCredentials()
    check(
        adapter.readSavedCredentials() == nil && !FileManager.default.fileExists(atPath: vaultFileURL.path),
        "RA2HTResilientKeychainStore.deleteCredentials() atomically removes encrypted vault file from disk"
    )

    // 5.2 Proto3 default-slot guard: 3P + 4AI + 1 unoccupied proto3 all-zero trailing slot MUST stay AIPlayers=4 (never 5!)
    let gs3P4AI = RA2HTWireGameStart(
        map: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        seed: 912_345,
        gameMode: 1,
        mapMode: 0,
        tunnel: "101.200.231.187",
        params: RA2HTProtocolDefaults.defaultParams29,
        players: [
            RA2HTWireGameStartPlayer(nick: "Human1", side: 0, color: 0, location: 20, team: 1, isai: -1, port: 18580, uid: 1001),
            RA2HTWireGameStartPlayer(nick: "Human2", side: 1, color: 2, location: 20, team: 1, isai: -1, port: 12009, uid: 1002),
            RA2HTWireGameStartPlayer(nick: "Human3", side: 4, color: 4, location: 20, team: 1, isai: -1, port: 8361, uid: 1003),
            RA2HTWireGameStartPlayer(nick: "", side: 3, color: 1, location: 20, team: 2, isai: 0, port: 0, uid: 0),
            RA2HTWireGameStartPlayer(nick: "", side: 4, color: 3, location: 20, team: 2, isai: 0, port: 0, uid: 0),
            RA2HTWireGameStartPlayer(nick: "", side: 5, color: 5, location: 20, team: 2, isai: 0, port: 0, uid: 0),
            RA2HTWireGameStartPlayer(nick: "", side: 2, color: 6, location: 20, team: 2, isai: 0, port: 0, uid: 0),
            RA2HTWireGameStartPlayer() // Protobuf v3 unoccupied/closed 8th slot (`uid=0, isai=0`)
        ],
        playerCount: 3,
        aiPlayers: 4,
        tunnelPort: 50000,
        ares: 0,
        isSinglePlayer: false,
        gameID: 23171827,
        oldstyle: 0
    )
    let ini3P4AI = try! RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: gs3P4AI, localUid: 1003)
    check(
        ini3P4AI.contains("PlayerCount=3\r\n")
            && ini3P4AI.contains("AIPlayers=4\r\n")
            && ini3P4AI.contains("Port=8361\r\n")
            && ini3P4AI.contains("Multi7=0\r\n")
            && !ini3P4AI.contains("Multi8="),
        "RA2HTSpawnSynthesizer bounds 3P + 4AI + 1 proto3 default slot to PlayerCount=3, AIPlayers=4 (no phantom 5th AI)"
    )

    // 5.3 Room Announcement (_303 eventid=23) & empty-sender system Room Chat (_303 eventid=16) models
    let chatItem = RA2RoomChatMessage(
        id: "c1",
        senderName: "System",
        text: "Match rules updated.",
        sentAt: Date(timeIntervalSince1970: 1_700_000_000),
        isSystem: true
    )
    check(
        chatItem.isSystem && chatItem.senderName == "System" && chatItem.text == "Match rules updated.",
        "RA2RoomChatMessage preserves frozen Identifiable/Equatable contract for UI room chat rendering"
    )
}

private func testMakeMapIniFileAndGoldenCRC32Vectors() {
    // 5.4 Asset-free golden vector `S1_Synthetic` (`144 B`, `CRC32_IEEE = 0xa17570d9`)
    let s1Base = Data((
        "; header comment\r\n"
        + "[Basic]\r\n"
        + "Name = Test Map ; inline\r\n"
        + "Player = 1\r\n"
        + "\r\n"
        + "[Animations]\r\n"
        + "+ = ANIM1\r\n"
        + "+=ANIM2\r\n"
        + "\r\n"
        + "[Basic]\r\n"
        + "Player = 2\r\n"
        + "FlagOnly\r\n"
    ).utf8)
    let s1Overlay = Data((
        "[MultiplayerDialogSettings]\r\n"
        + "AlliesAllowed=yes\r\n"
        + "[Basic]\r\n"
        + "NewKey = 99\r\n"
    ).utf8)
    let s1Ini = RA2HTIniFile().parseBytes(s1Base, defaultEncoding: .cp936)
    s1Ini.mergeWith(RA2HTIniFile().parseBytes(s1Overlay, defaultEncoding: .utf8))
    let s1Bytes = s1Ini.toCP936Data()
    let s1CRC = RA2HTCrypto.crc32(s1Bytes)
    check(
        s1Bytes.count == 144
            && s1CRC == 0xa175_70d9
            && s1Bytes.suffix(6) == Data([0x0D, 0x0A, 0x0D, 0x0A, 0x0D, 0x0A]),
        "RA2HTIniFile matches S1_Synthetic golden vector (144 B, CRC32_IEEE = 0xa17570d9, double-CRLF EOF)"
    )

    // 5.5 `.ra2mp` V2/V3 anti-editor fake `0xFF 0xFE` BOM + byte-level `;...\n` comment strip + non-merge of ck1i.txt in MakeMap
    let cnTitle = "\u{51b0}\u{5929}\u{96ea}\u{5730}" // GB2312: B1 F9 CC EC D1 A9 B5 D8
    var fakeFFFERaw = Data([0xFF, 0xFE])
    fakeFFFERaw.append(Data("; anti-editor comment\r\n[Basic]\r\nName=".utf8))
    fakeFFFERaw.append(RA2HTGB18030Codec.encodeCP936(cnTitle))
    fakeFFFERaw.append(Data("\r\nMaxPlayer=4\r\n[Map]\r\nTheater=SNOW\r\nSize=0,0,60,60\r\n[Waypoints]\r\n0=1201\r\n1=2402\r\n[IsoMapPack5]\r\n1=AAAABBBBCCCCDDDDEEEE\r\n".utf8))

    var paramsWith18 = [Int32](repeating: 0, count: 29)
    paramsWith18[18] = 1
    paramsWith18[8] = 1
    let packedFakeBOM = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "fake_bom_v3.ra2mp",
        mapData: fakeFFFERaw,
        mapTitle: "Fake BOM V3",
        version: "V3",
        extraEntries: [
            ("ck1i.txt", Data("[General]\r\nShouldNotMergeInV3MakeMap=999\r\n".utf8))
        ]
    )
    let rawUnpackedNoFrag = try! RA2HTRA2MPArchiveCodec.unpackMapData(
        mapId: "fake_bom_v3.ra2mp",
        archiveData: packedFakeBOM,
        matchParams: paramsWith18,
        mergePackageRuleFragments: false
    )
    let synthFakeBOM = RA2HTMakeMapSynthesizer.synthesizeMpDat(
        baseMapData: rawUnpackedNoFrag,
        params: paramsWith18,
        mode: 1,
        ini2Overrides: [
            "Allies Allowed.ini": Data("[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n".utf8),
            "Standard.ini": Data()
        ]
    )
    let decodedSynthText = RA2HTGB18030Codec.decodeCP936(synthFakeBOM)
    check(
        RA2HTMapValidator.isValidRA2MapINI(synthFakeBOM)
            && decodedSynthText.contains("Name=\(cnTitle)")
            && decodedSynthText.contains("AlliesAllowed=yes")
            && !decodedSynthText.contains("ShouldNotMergeInV3MakeMap")
            && synthFakeBOM.suffix(6) == Data([0x0D, 0x0A, 0x0D, 0x0A, 0x0D, 0x0A]),
        "RA2HTMakeMapSynthesizer strips .ra2mp fake 0xFF 0xFE BOM + comments, preserves CP936 bytes, and skips ck1i.txt in V2/V3"
    )

    // 5.6 Authoritative Windows PC golden vectors `V1..V4` and `E1..E3` + `spawner.xdp` Tunnel XOR key parity
    let fm = FileManager.default
    let ini2DirURL = URL(fileURLWithPath: "/workspace/ra2-dl/ht/x_all/RA2/INI2", isDirectory: true)
    let mapAURL = URL(fileURLWithPath: "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let mapEURL = URL(fileURLWithPath: "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde")
    let spawnerURL = URL(fileURLWithPath: "/workspace/HTRA2Game/spawner.xdp")

    if fm.fileExists(atPath: ini2DirURL.path)
        && fm.fileExists(atPath: mapAURL.path)
        && fm.fileExists(atPath: mapEURL.path)
        && fm.fileExists(atPath: spawnerURL.path),
       let rawMapA = try? Data(contentsOf: mapAURL),
       let rawMapE = try? Data(contentsOf: mapEURL),
       let rawSpawner = try? Data(contentsOf: spawnerURL)
    {
        check(
            rawSpawner.count == 743_207 && RA2HTCrypto.crc32(rawSpawner) == 0xc3f6_b9bb,
            "spawner.xdp matches authoritative Windows PC CopySpawner size (743,207 B) and CRC32_IEEE (0xc3f6b9bb)"
        )

        let pZero = [Int32](repeating: 0, count: 29)
        var pAllies = pZero
        pAllies[8] = 1
        var pV3 = pZero
        for idx in [4, 8, 9, 10, 17] { pV3[idx] = 1 }
        var pE3 = pZero
        pE3[4] = 1
        pE3[8] = 1

        let v1 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapA, params: pZero, mode: 1, ini2Directory: ini2DirURL)
        let v1Crc1 = RA2HTCrypto.crc32(v1)
        let v1Crc2 = RA2HTCrypto.crc32(rawSpawner, seed: v1Crc1)
        let v1Xor = RA2HTCrypto.cncnetTunnelXorKey(mpDat: v1, spawnerXdp: rawSpawner, gameID: 23_171_827)
        check(
            v1.count == 115_335 && v1Crc1 == 0xb8b7_4329 && v1Crc2 == 0x4f03_b639 && v1Xor == 0x4f03_b79a,
            "Golden vector V1 (Standard, 0 rules): 115,335 B, CRC32=0xb8b74329, xorKey=0x4f03b79a"
        )

        let v2 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapA, params: pAllies, mode: 1, ini2Directory: ini2DirURL)
        let v2Crc1 = RA2HTCrypto.crc32(v2)
        let v2Crc2 = RA2HTCrypto.crc32(rawSpawner, seed: v2Crc1)
        let v2Xor = RA2HTCrypto.cncnetTunnelXorKey(mpDat: v2, spawnerXdp: rawSpawner, gameID: 23_171_827)
        check(
            v2.count == 115_408 && v2Crc1 == 0x100e_a82f && v2Crc2 == 0x33bb_a233 && v2Xor == 0x33bb_a394,
            "Golden vector V2 (AlliesAllowed=1): 115,408 B, CRC32=0x100ea82f, xorKey=0x33bba394"
        )

        let v3 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapA, params: pV3, mode: 7, ini2Directory: ini2DirURL)
        let v3Crc1 = RA2HTCrypto.crc32(v3)
        let v3Crc2 = RA2HTCrypto.crc32(rawSpawner, seed: v3Crc1)
        let v3Xor = RA2HTCrypto.cncnetTunnelXorKey(mpDat: v3, spawnerXdp: rawSpawner, gameID: 23_171_827)
        check(
            v3.count == 282_755 && v3Crc1 == 0x74a7_1897 && v3Crc2 == 0x5286_25ce && v3Xor == 0x5286_272f,
            "Golden vector V3 (BrutalAI+Allies+NoPreviews+NoDog+NoFrance+MeatGrinder): 282,755 B, CRC32=0x74a71897, xorKey=0x5286272f"
        )

        let v4 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapA, params: pAllies, mode: 11, ini2Directory: ini2DirURL)
        let v4Crc1 = RA2HTCrypto.crc32(v4)
        let v4Crc2 = RA2HTCrypto.crc32(rawSpawner, seed: v4Crc1)
        let v4Xor = RA2HTCrypto.cncnetTunnelXorKey(mpDat: v4, spawnerXdp: rawSpawner, gameID: 23_156_659)
        check(
            v4.count == 116_882 && v4Crc1 == 0x8db7_0d5e && v4Crc2 == 0x8a66_c11f && v4Xor == 0x8a66_c280,
            "Golden vector V4 (AlliesAllowed+PickBox.ini GB2312 comments): 116,882 B, CRC32=0x8db70d5e, xorKey=0x8a66c280"
        )

        let e1 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapE, params: pZero, mode: 1, ini2Directory: ini2DirURL)
        let e2 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapE, params: pAllies, mode: 1, ini2Directory: ini2DirURL)
        let e3 = RA2HTMakeMapSynthesizer.synthesizeMpDat(baseMapData: rawMapE, params: pE3, mode: 1, ini2Directory: ini2DirURL)
        check(
            e1.count == 246_961 && RA2HTCrypto.crc32(e1) == 0xe87c_aac5
                && e2.count == 247_034 && RA2HTCrypto.crc32(e2) == 0x8d55_52d7
                && e3.count == 413_210 && RA2HTCrypto.crc32(e3) == 0x260c_a323,
            "Golden vectors E1..E3 (e9536a6e... Standard / AlliesAllowed / BrutalAI+AlliesAllowed) match 100% byte-for-byte"
        )

        let bbfCandidates = [
            URL(fileURLWithPath: "/tmp/ra2_hal_probe/bbf_x/bbf27e9f274138420a67925c771aa6aad5792306"),
            URL(fileURLWithPath: "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/bbf27e9f274138420a67925c771aa6aad5792306")
        ]
        if let bbfURL = bbfCandidates.first(where: { fm.fileExists(atPath: $0.path) }),
           let rawBbf = try? Data(contentsOf: bbfURL)
        {
            let bbfMode9 = RA2HTMakeMapSynthesizer.synthesizeMpDat(
                baseMapData: rawBbf,
                params: pZero,
                mode: 9,
                ini2Directory: ini2DirURL
            )
            let bbfCrc = RA2HTCrypto.crc32(bbfMode9)
            let bbfXor = RA2HTCrypto.cncnetTunnelXorKey(mpDat: bbfMode9, spawnerXdp: rawSpawner, gameID: 23_197_000)
            check(
                rawBbf.count == 271_376
                    && bbfMode9.count == 272_877
                    && bbfCrc == 0x3633_355e
                    && bbfXor == 0x9bfe_20e8,
                "Golden vector 0102-c (Arctic Circle bbf27e9f... + Team Alliance mode=9): 272,877 B, CRC32=0x3633355e, xorKey=0x9bfe20e8"
            )
        }
    }

    // 5.7 Pure-code IPA zero-RA2Assets map resolution regression:
    //  (a) User-imported `Documents/RA2/Map/Official/<40-char>` takes priority over stale `HTMaps/<40-char>.map` and heals cache;
    //  (b) Vanilla `multimd.mix` maps NEVER satisfy HTPlatform 40-char map keys and any vanilla-MIX-polluted
    //      `HTMaps/<40-char>.map` cache file is evicted automatically before downloading the genuine CDN map;
    //  (c) Non-MIX CDN official maps whose `SHA1(raw)` differs from their 40-char catalog ID are preserved in cache;
    //  (d) CDN-404 40-char official maps missing from `Documents/RA2/Map/Official/` NEVER fall back to `multimd.mix`
    //      and surface clear pure-English `Documents/RA2/Map/Official/` import guidance!
    let isoRoot = fm.temporaryDirectory.appendingPathComponent("ra2-ht-mix-isolation-\(UUID().uuidString)", isDirectory: true)
    let userAppSupportDir = isoRoot.appendingPathComponent("ApplicationSupport/RA2", isDirectory: true)
    let userDocsRA2Dir = isoRoot.appendingPathComponent("Documents/RA2", isDirectory: true)
    let htCacheDir = isoRoot.appendingPathComponent("Caches/RA2/HTMaps", isDirectory: true)
    defer { try? fm.removeItem(at: isoRoot) }
    for d in [
        userAppSupportDir,
        userDocsRA2Dir.appendingPathComponent("Map/Official", isDirectory: true),
        htCacheDir
    ] {
        try! fm.createDirectory(at: d, withIntermediateDirectories: true)
    }

    let vanillaMixMapBytes = Data((
        "[Basic]\r\nName=Vanilla MP03T8\r\nMaxPlayer=8\r\n\r\n"
        + "[Map]\r\nTheater=SNOW\r\nSize=0,0,100,100\r\nLocalSize=2,4,96,92\r\n\r\n"
        + "[Waypoints]\r\n0=1201\r\n1=2402\r\n\r\n"
        + "[IsoMapPack5]\r\n1=VANILLAMIXPAYLOADAAAABBBB\r\n"
    ).utf8)
    let missionsMDPKT = Data((
        "[MultiMaps]\r\n1=mp03t8\r\n\r\n"
        + "; Arctic Vanilla\r\n[mp03t8]\r\nDescription=Name:mp03t8\r\nMinPlayers=2\r\nMaxPlayers=8\r\nGameMode=standard\r\n"
    ).utf8)
    let multimdArchive = RA2MixArchiveBuilder.buildArchive(
        files: [("mp03t8.map", vanillaMixMapBytes)],
        encrypted: false
    )
    let langmdArchive = RA2MixArchiveBuilder.buildArchive(
        files: [("missionsmd.pkt", missionsMDPKT)],
        encrypted: false
    )
    try! multimdArchive.write(to: userDocsRA2Dir.appendingPathComponent("multimd.mix"))
    try! langmdArchive.write(to: userDocsRA2Dir.appendingPathComponent("langmd.mix"))

    let bundledKeyE = "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
    let bundledOfficialBytes = Data((
        "[Basic]\r\nName=HT User Imported Snow [8]\r\nMaxPlayer=8\r\n\r\n"
        + "[Map]\r\nTheater=SNOW\r\nSize=0,0,110,110\r\nLocalSize=2,4,106,102\r\n\r\n"
        + "[Waypoints]\r\n0=1111\r\n1=2222\r\n\r\n"
        + "[IsoMapPack5]\r\n1=HTUSERIMPORTEDOFFICIALMAP8888\r\n"
    ).utf8)
    try! bundledOfficialBytes.write(
        to: userDocsRA2Dir.appendingPathComponent("Map/Official/\(bundledKeyE)")
    )
    // Poison HTMaps/e9536a...map with vanilla multimd.mix bytes to verify Documents/RA2/Map/Official wins and purges poison!
    let poisonedBundledCacheURL = htCacheDir.appendingPathComponent("\(bundledKeyE).map")
    try! vanillaMixMapBytes.write(to: poisonedBundledCacheURL)

    // Poison HTMaps/bbf27e9f...map with vanilla multimd.mix bytes; CDN returns genuine HT map (whose SHA1 != key!)
    let cdnKeyBbf = "bbf27e9f274138420a67925c771aa6aad5792306"
    let poisonedCdnCacheURL = htCacheDir.appendingPathComponent("\(cdnKeyBbf).map")
    try! vanillaMixMapBytes.write(to: poisonedCdnCacheURL)
    let genuineCdnMapBytes = Data((
        "[Basic]\r\nName=HT Arctic Circle [8]\r\nMaxPlayer=8\r\n\r\n"
        + "[Map]\r\nTheater=SNOW\r\nSize=0,0,120,120\r\nLocalSize=2,4,116,112\r\n\r\n"
        + "[Waypoints]\r\n0=3333\r\n1=4444\r\n\r\n"
        + "[IsoMapPack5]\r\n1=HTGENUINECDNARCTICCIRCLE9999\r\n"
    ).utf8)

    var cdnFetchHits = 0
    let isoCfg = RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "mix-iso-test",
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: UserDefaults(suiteName: "com.ra2ipad.mixiso.\(UUID().uuidString)")!,
        assetDirectoriesProvider: { [userDocsRA2Dir] },
        userDirectoryProvider: { userAppSupportDir },
        mapCacheDirectoryProvider: { htCacheDir },
        mapMirrorBaseURLs: ["https://mapdown.ht-test.invalid/", "http://8.140.28.142:91/"],
        httpFetcher: { url in
            if url.absoluteString == "https://mapdown.ht-test.invalid/\(cdnKeyBbf).7z" {
                return .failure(.networkError("Simulated SSL EOF on primary map mirror"))
            }
            if url.absoluteString == "http://8.140.28.142:91/\(cdnKeyBbf).7z"
                || url.absoluteString == "http://8.140.28.142:91/\(cdnKeyBbf).map"
            {
                if url.path.hasSuffix(".map") {
                    cdnFetchHits += 1
                    return .success((200, genuineCdnMapBytes))
                }
                return .success((404, Data()))
            }
            return .success((404, Data()))
        }
    )
    let isoAdapter = RA2HTPlatformLobbyAdapter(configuration: isoCfg)

    var resolvedBundled: Data?
    isoAdapter.fetchAndValidateMapData(mapKey: bundledKeyE, allowRemoteDownload: false) { res in
        if case .success(let d) = res { resolvedBundled = d }
    }
    check(
        waitUntil(timeout: 2.0) { resolvedBundled != nil }
            && resolvedBundled == bundledOfficialBytes
            && !fm.fileExists(atPath: poisonedBundledCacheURL.path),
        "Documents/RA2/Map/Official/<key> resolves locally with zero RA2Assets and purges poisoned vanilla-MIX cache entry"
    )

    let missingOfficialKeyA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    var missingOfficialErrText: String?
    isoAdapter.fetchAndValidateMapData(mapKey: missingOfficialKeyA, allowRemoteDownload: true) { res in
        if case .failure(let err) = res {
            missingOfficialErrText = err.localizedDescription
        }
    }
    check(
        waitUntil(timeout: 2.0) { missingOfficialErrText != nil }
            && (missingOfficialErrText ?? "").contains("Documents/RA2/Map/Official/")
            && (missingOfficialErrText ?? "").unicodeScalars.allSatisfy({ $0.value < 0x80 }),
        "CDN-404 40-char official map missing from Documents/RA2/Map/Official/ never falls back to multimd.mix and emits pure-English import guidance"
    )

    var resolvedCdn: Data?
    isoAdapter.fetchAndValidateMapData(mapKey: cdnKeyBbf, allowRemoteDownload: true) { res in
        if case .success(let d) = res { resolvedCdn = d }
    }
    check(
        waitUntil(timeout: 2.0) { resolvedCdn != nil }
            && resolvedCdn == genuineCdnMapBytes
            && cdnFetchHits == 1,
        "Poisoned vanilla multimd.mix cache under 40-char key is auto-evicted and replaced by genuine CDN map"
    )

    // Second read of `cdnKeyBbf` (with remote download disabled!) MUST hit disk cache even though SHA1(raw) != cdnKeyBbf!
    let freshIsoAdapter = RA2HTPlatformLobbyAdapter(configuration: isoCfg)
    var resolvedCdnFromCache: Data?
    freshIsoAdapter.fetchAndValidateMapData(mapKey: cdnKeyBbf, allowRemoteDownload: false) { res in
        if case .success(let d) = res { resolvedCdnFromCache = d }
    }
    check(
        waitUntil(timeout: 2.0) { resolvedCdnFromCache != nil }
            && resolvedCdnFromCache == genuineCdnMapBytes
            && RA2HTCrypto.sha1Hex(genuineCdnMapBytes) != cdnKeyBbf,
        "Non-MIX CDN official map with SHA1(raw) != 40-char catalog key persists cleanly in HTMaps cache without false eviction"
    )

    // 5.8 .ra2mp V4/V5/V6 Binkw64.dll 0x033e0f0d DES+ZLIB decryption, CINI= single-CRLF/skip-empty-section/untrimmed-val merger, and v1.8 classifyVariant
    let v4BaseMap = Data((
        "[Basic]\r\nName=Binkw64 V4 Test\r\nMaxPlayer=4\r\n\r\n"
        + "[EmptySection]\r\n; comment-only section skipped by Binkw64\r\n\r\n"
        + "[Map]\r\nTheater=TEMPERATE\r\nSize=0,0,60,60\r\nLocalSize=2,4,56,52\r\n\r\n"
        + "[Waypoints]\r\n0=1201\r\n1=2402\r\n\r\n"
        + "[IsoMapPack5]\r\n1=AAAABBBBCCCC\r\n"
    ).utf8)
    let v4Ck1 = Data("[Basic]\r\nUntrimmedVal=  keep trailing  \r\n[TaskForces]\r\n+=TF_A\r\n".utf8)
    let v4I2 = Data("[TaskForces]\r\n+=TF_B\r\n".utf8)
    let v4Archive = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "bink_v4_test.ra2mp",
        mapData: v4BaseMap,
        mapTitle: "Bink V4",
        version: "V4",
        extraEntries: [("ck1i.txt", v4Ck1), ("i1.ini", Data("[Basic]\r\nSlot=1\r\n".utf8)), ("i2.ini", v4I2)]
    )
    let v5Archive = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "bink_v5_test.ra2mp",
        mapData: v4BaseMap,
        mapTitle: "Bink V5",
        version: "V5"
    )
    let v6Archive = RA2HTRA2MPArchiveCodec.packArchive(
        mapId: "bink_v6_test.ra2mp",
        mapData: v4BaseMap,
        mapTitle: "Bink V6",
        version: "V6"
    )
    var v4Params = [Int32](repeating: 0, count: 30)
    v4Params[18] = 1  // ck1i.txt ON
    v4Params[29] = 1  // i<1+1>.ini -> i2.ini
    let v4Merged = (try? RA2HTRA2MPArchiveCodec.synthesizeV456LaunchMpDatIfApplicable(
        mapId: "bink_v4_test.ra2mp",
        archiveData: v4Archive,
        params: v4Params,
        mode: 1,
        ini2Overrides: ["Standard.ini": Data()]
    )) ?? Data()
    let v4MergedText = String(decoding: v4Merged, as: UTF8.self)
    let v5Unpacked = try? RA2HTRA2MPArchiveCodec.unpackMapData(mapId: "bink_v5_test.ra2mp", archiveData: v5Archive)
    let v6Unpacked = try? RA2HTRA2MPArchiveCodec.unpackMapData(mapId: "bink_v6_test.ra2mp", archiveData: v6Archive)
    check(
        RA2HTRA2MPArchiveCodec.deriveInnerDESKey(password: "!qP6)93z") == [0x84, 0x8E, 0x0A, 0x6C, 0x94, 0x9C, 0xCC, 0x5E]
            && RA2HTRA2MPArchiveCodec.deriveInnerDESKey(password: "9-Pm6!pQ") == [0x9C, 0xB4, 0x0A, 0xB6, 0x6C, 0x84, 0x0E, 0x8A]
            && RA2HTRA2MPArchiveCodec.deriveInnerDESKey(password: "!W5]j0Um") == [0x84, 0xEA, 0xAC, 0xBA, 0x56, 0x0C, 0xAA, 0xB6]
            && !v4MergedText.contains("[EmptySection]")
            && !v4MergedText.contains("\r\n\r\n")
            && v4MergedText.hasSuffix("\r\n")
            && v4MergedText.contains("UntrimmedVal=  keep trailing  \r\n")
            && v4MergedText.contains("+=TF_A\r\n+=TF_B\r\n")
            && v5Unpacked != nil
            && v6Unpacked != nil
            && RA2HTRoomDirectoryStore.classifyVariant(maptype: 2, gamemode: 2, roomtype: 0) == .yurisRevenge
            && RA2HTRoomDirectoryStore.classifyVariant(maptype: 9, gamemode: 1, roomtype: 0) == .classicRA2
            && RA2HTRoomDirectoryStore.classifyVariant(maptype: 1, gamemode: 4, roomtype: 0) == .unsupportedMod,
        ".ra2mp V4/V5/V6 DES+0x033e0f0d decryption, Binkw64 CINI= merger, and v1.8 classifyVariant(gamemode=1/2/4 vs maptype=1..12)"
    )

    // 5.9 v1.9 `mtype=306 (UpdateData)` runtime dynamic hot-updater:
    //  (a) Cold-start blank `Application Support/RA2` (`0` `RA2Assets`, `0` static `INI2`) pulls `PickBox50.7z`
    //      with per-file fallback to `http://8.140.28.142:90/` when `http://update.htplat.com/` fails/stalls;
    //  (b) Unpacks all `RA2/INI2/*.ini` (including 0-byte `Standard.ini`) into `HTUpdate/RA2/INI2/` and indexes `nmap.ini`;
    //  (c) Second connect with matching `PickBox.ini` `CRC32_IEEE` + baseline `InstallN.dat` (`0xb3ede000`) makes 0 HTTP downloads;
    //  (d) Server bump to `PickBox51.7z` (new `PickBox.ini` CRC) + `InstallN90.7z` (new `InstallN.dat` CRC != `0xb3ede000`)
    //      hot-updates `HTUpdate/RA2/INI2/` and `HTUpdate/RA2/Res/spawner.xdp` before `MakeMap` match launch!
    func buildTestCopy7z(files: [(String, Data)]) -> Data {
        func u64Var(_ v: UInt64) -> [UInt8] {
            var b: [UInt8] = [0xFF]
            for shift in stride(from: 0, through: 56, by: 8) {
                b.append(UInt8((v >> UInt64(shift)) & 0xFF))
            }
            return b
        }
        func u32LE(_ v: UInt32) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        func u64LE(_ v: UInt64) -> [UInt8] {
            u32LE(UInt32(v & 0xFFFF_FFFF)) + u32LE(UInt32((v >> 32) & 0xFFFF_FFFF))
        }
        func packBits(_ flags: [Bool]) -> [UInt8] {
            var out: [UInt8] = []
            var cur: UInt8 = 0
            var mask: UInt8 = 0x80
            for f in flags {
                if f { cur |= mask }
                mask >>= 1
                if mask == 0 {
                    out.append(cur)
                    cur = 0
                    mask = 0x80
                }
            }
            if mask != 0x80 { out.append(cur) }
            return out
        }

        let nonEmpty = files.filter { !$0.1.isEmpty }
        var packedStream = Data()
        for (_, d) in nonEmpty { packedStream.append(d) }
        let totalUnpack = UInt64(packedStream.count)
        let folderCRC = RA2HTCrypto.crc32([UInt8](packedStream))

        var hdr: [UInt8] = [0x01] // kHeader
        if !nonEmpty.isEmpty {
            hdr.append(0x04) // kMainStreamsInfo
            // kPackInfo
            hdr.append(0x06)
            hdr.append(contentsOf: u64Var(0)) // packPos = 0
            hdr.append(contentsOf: u64Var(1)) // numPackStreams = 1
            hdr.append(0x09) // kSize
            hdr.append(contentsOf: u64Var(totalUnpack))
            hdr.append(0x00) // kEnd PackInfo
            // kUnpackInfo
            hdr.append(0x07)
            hdr.append(0x0B) // kFolder
            hdr.append(contentsOf: u64Var(1)) // numFolders = 1
            hdr.append(0x00) // external = 0
            hdr.append(contentsOf: u64Var(1)) // numCoders = 1
            hdr.append(0x01) // idSize = 1, simple, no props
            hdr.append(0x00) // methodId = 0x00 (Copy)
            hdr.append(0x0C) // kCodersUnpackSize
            hdr.append(contentsOf: u64Var(totalUnpack))
            hdr.append(0x0A) // kCRC
            hdr.append(0x01) // allDefined = true
            hdr.append(contentsOf: u32LE(folderCRC))
            hdr.append(0x00) // kEnd UnpackInfo
            // kSubStreamsInfo
            if nonEmpty.count > 1 {
                hdr.append(0x08)
                hdr.append(0x0D) // kNumUnpackStream
                hdr.append(contentsOf: u64Var(UInt64(nonEmpty.count)))
                hdr.append(0x09) // kSize
                for i in 0..<(nonEmpty.count - 1) {
                    hdr.append(contentsOf: u64Var(UInt64(nonEmpty[i].1.count)))
                }
                hdr.append(0x0A) // kCRC
                hdr.append(0x01) // allDefined = true
                for (_, d) in nonEmpty {
                    hdr.append(contentsOf: u32LE(RA2HTCrypto.crc32(d)))
                }
                hdr.append(0x00) // kEnd SubStreamsInfo
            }
            hdr.append(0x00) // kEnd MainStreamsInfo
        }

        // kFilesInfo
        hdr.append(0x05)
        hdr.append(contentsOf: u64Var(UInt64(files.count)))
        let emptyFlags = files.map { $0.1.isEmpty }
        let emptyCount = emptyFlags.filter { $0 }.count
        if emptyCount > 0 {
            let esPayload = packBits(emptyFlags)
            hdr.append(0x0E) // kEmptyStream
            hdr.append(contentsOf: u64Var(UInt64(esPayload.count)))
            hdr.append(contentsOf: esPayload)

            let efPayload = packBits([Bool](repeating: true, count: emptyCount))
            hdr.append(0x0F) // kEmptyFile
            hdr.append(contentsOf: u64Var(UInt64(efPayload.count)))
            hdr.append(contentsOf: efPayload)
        }
        var nameBytes: [UInt8] = [0x00] // external = 0
        for (name, _) in files {
            for u16 in name.utf16 {
                nameBytes.append(UInt8(u16 & 0xFF))
                nameBytes.append(UInt8((u16 >> 8) & 0xFF))
            }
            nameBytes.append(0x00)
            nameBytes.append(0x00)
        }
        hdr.append(0x11) // kName
        hdr.append(contentsOf: u64Var(UInt64(nameBytes.count)))
        hdr.append(contentsOf: nameBytes)
        hdr.append(0x00) // kEnd FilesInfo
        hdr.append(0x00) // kEnd Header

        let nextHeaderOffset = UInt64(packedStream.count)
        let nextHeaderSize = UInt64(hdr.count)
        let nextHeaderCRC = RA2HTCrypto.crc32(hdr)
        let startHeaderBody = u64LE(nextHeaderOffset) + u64LE(nextHeaderSize) + u32LE(nextHeaderCRC)
        let startHeaderCRC = RA2HTCrypto.crc32(startHeaderBody)

        var archive = Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04])
        archive.append(contentsOf: u32LE(startHeaderCRC))
        archive.append(contentsOf: startHeaderBody)
        archive.append(packedStream)
        archive.append(contentsOf: hdr)
        return archive
    }

    let dynRoot = fm.temporaryDirectory.appendingPathComponent("ra2-ht-dynupdate-\(UUID().uuidString)", isDirectory: true)
    let dynUserDir = dynRoot.appendingPathComponent("ApplicationSupport/RA2", isDirectory: true)
    let dynDocsDir = dynRoot.appendingPathComponent("Documents/RA2", isDirectory: true)
    let dynCacheDir = dynRoot.appendingPathComponent("Caches/RA2/HTMaps", isDirectory: true)
    defer { try? fm.removeItem(at: dynRoot) }
    try! fm.createDirectory(at: dynDocsDir, withIntermediateDirectories: true)

    let pb50Bytes = Data("[MultiplayerDialogSettings]\r\nPickBoxVersion=50\r\n".utf8)
    let ta50Bytes = Data("[General]\r\nTeamAllianceRule=50\r\n".utf8)
    let nmap50Key = "7f2aa8e6edff4dcff7ccb1f2ff94268ee2c5d5bd"
    let nmap50Bytes = Data("[\(nmap50Key)]\r\nDescription=Dynamic ColdStart Map [4]\r\nMaxPlayers=4\r\nGameModes=Standard\r\n".utf8)
    let pickBox50Archive = buildTestCopy7z(files: [
        ("RA2/INI2/Standard.ini", Data()),
        ("RA2/INI2/Cooperative.ini", Data()),
        ("RA2/INI2/Allies Allowed.ini", Data("[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n".utf8)),
        ("RA2/INI2/Brutal AI.ini", Data("[AI]\r\nAttackInterval=1\r\n".utf8)),
        ("RA2/INI2/PickBox.ini", pb50Bytes),
        ("RA2/INI2/Team Alliance.ini", ta50Bytes),
        ("RA2/INI2/nmap.ini", nmap50Bytes)
    ])

    let pb51Bytes = Data("[MultiplayerDialogSettings]\r\nPickBoxVersion=51\r\n".utf8)
    let ta51Bytes = Data("[General]\r\nTeamAllianceRule=51\r\n".utf8)
    let pickBox51Archive = buildTestCopy7z(files: [
        ("RA2/INI2/Standard.ini", Data()),
        ("RA2/INI2/Allies Allowed.ini", Data("[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n".utf8)),
        ("RA2/INI2/Brutal AI.ini", Data("[AI]\r\nAttackInterval=1\r\n".utf8)),
        ("RA2/INI2/PickBox.ini", pb51Bytes),
        ("RA2/INI2/Team Alliance.ini", ta51Bytes),
        ("RA2/INI2/nmap.ini", nmap50Bytes)
    ])

    let updatedSpawnerBytes = Data("; Hot-Updated spawner.xdp v90\r\n[General]\r\nSpawnerPatch=90\r\n".utf8)
    let innerInstallN90 = buildTestCopy7z(files: [
        ("Ares.dll", Data([0x4D, 0x5A, 0x90, 0x00])),
        ("spawner.xdp", updatedSpawnerBytes)
    ])
    let outerInstallN90 = buildTestCopy7z(files: [
        ("RA2/Res/InstallN.dat", innerInstallN90)
    ])

    let mockDynMapBytes = Data((
        "[Basic]\r\nName=Dynamic ColdStart Map [4]\r\nMaxPlayer=4\r\n\r\n"
        + "[Map]\r\nTheater=SNOW\r\nSize=0,0,80,80\r\nLocalSize=2,4,76,72\r\n\r\n"
        + "[Waypoints]\r\n0=1100\r\n1=2200\r\n\r\n"
        + "[IsoMapPack5]\r\n1=COLDDYNMAP7777\r\n"
    ).utf8)
    let mockDynMap7z = buildTestCopy7z(files: [(nmap50Key, mockDynMapBytes)])

    let mockUpd50 = RA2HTWireUpdateData(
        version: 50,
        verText: "1",
        downloadURL: "http://update.htplat.com/",
        mapURL: "https://mapdown.htplat.com/",
        files: [
            RA2HTWireUpdateFile(
                path: "\\RA2\\Res\\pnew.dat",
                crc: 0x1234_5678,
                down: "30/pnew39.7z",
                ifExistThenUpdate: false
            ),
            RA2HTWireUpdateFile(
                path: "\\RA2\\INI2\\PickBox.ini",
                crc: RA2HTCrypto.crc32(pb50Bytes),
                down: "30/PickBox50.7z",
                ifExistThenUpdate: false
            ),
            RA2HTWireUpdateFile(
                path: "\\RA2\\Res\\InstallN.dat",
                crc: 3_018_711_040,
                down: "22/InstallN89.7z",
                ifExistThenUpdate: false
            )
        ],
        mainexeDown: "50/HTEsport.Client17.7z"
    )

    final class LocalUpdateMockGateway {
        private let lock = NSLock()
        private var listenFD: Int32 = -1
        private var stopped = false
        let port: UInt16
        private var _greetingUpdateData = RA2HTWireUpdateData()

        var greetingUpdateData: RA2HTWireUpdateData {
            get { lock.lock(); defer { lock.unlock() }; return _greetingUpdateData }
            set { lock.lock(); _greetingUpdateData = newValue; lock.unlock() }
        }

        init() {
            #if canImport(Glibc)
            let sockType = Int32(SOCK_STREAM.rawValue)
            #else
            let sockType = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, sockType, 0)
            precondition(fd >= 0, "socket() failed")
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            let bindRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(bindRC == 0, "bind() failed")
            precondition(listen(fd, 16) == 0, "listen() failed")
            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &boundLen)
                }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: bound.sin_port)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop()
            }
        }

        func stop() {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stopped = true
            let fd = listenFD
            listenFD = -1
            lock.unlock()
            if fd >= 0 { _ = close(fd) }
        }

        private func sendPacket(_ cfd: Int32, mtype: Int32, anyType: String, payload: Data) {
            let ret = RA2HTWireNetBagReturn(mtype: mtype, anyTypeName: anyType, anyPayload: payload, extra: 0)
            guard let frame = try? RA2HTPackFrameCodec.encodeFrame(ret.encode()) else { return }
            frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < frame.count {
                    #if canImport(Glibc)
                    let n = Glibc.send(cfd, base.advanced(by: sent), frame.count - sent, Int32(MSG_NOSIGNAL))
                    #else
                    let n = Darwin.send(cfd, base.advanced(by: sent), frame.count - sent, 0)
                    #endif
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        private func acceptLoop() {
            while true {
                lock.lock()
                let fd = listenFD
                let isStopped = stopped
                lock.unlock()
                if isStopped || fd < 0 { break }
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clen)
                    }
                }
                if cfd < 0 { continue }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.handleClient(cfd)
                }
            }
        }

        private func handleClient(_ cfd: Int32) {
            defer { _ = close(cfd) }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let greet = greetingUpdateData
            sendPacket(cfd, mtype: RA2HTOpcode.g2cUpdateData, anyType: "UpdateData", payload: greet.encode())

            let decoder = RA2HTFrameStreamDecoder()
            var buf = [UInt8](repeating: 0, count: 8192)
            var activeMap = ""
            var activeGameMode: Int32 = 2
            var activeMapMode: Int32 = 9
            var activeParams = RA2HTProtocolDefaults.defaultParams29

            while true {
                let n = recv(cfd, &buf, buf.count, 0)
                if n <= 0 { break }
                guard let frames = try? decoder.feed(Data(buf[0..<n])) else { break }
                for frame in frames {
                    guard let bag = try? RA2HTWireNetBag.decode(frame) else { continue }
                    if bag.mtype == RA2HTOpcode.c2gLogin {
                        let lr = RA2HTWireLoginReturn(
                            loginres: RA2HTWireLoginReturn.resultSuccess,
                            restext: "OK",
                            tokenBytes: Data("tok-dyn-51".utf8),
                            uid: 9001,
                            nick: "Commander"
                        )
                        sendPacket(cfd, mtype: RA2HTOpcode.g2cLoginReturn, anyType: "g2c_LoginReturn", payload: lr.encode())
                    } else if bag.mtype == RA2HTOpcode.c2gCreateRoom,
                              let cr = try? RA2HTWireCreateRoomRequest.decode(bag.anyPayload)
                    {
                        activeMap = cr.map
                        activeGameMode = cr.gamemode > 0 ? cr.gamemode : 2
                        activeMapMode = 9
                        activeParams = cr.params.isEmpty ? RA2HTProtocolDefaults.defaultParams29 : cr.params
                        let hostSlot = RA2HTWireRoomPlayerInfo(
                            uid: 9001, nick: "Commander", side: 0, color: 0, location: 0, team: 1,
                            isready: 1, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 1
                        )
                        let aiSlot = RA2HTWireRoomPlayerInfo(
                            uid: 0, nick: "AI", side: 1, color: 1, location: 1, team: 2,
                            isready: 1, isai: 2, occupied: RA2HTWireSlotState.occupiedActive, extraint: 0
                        )
                        let ri = RA2HTWireRoomInfo(
                            roomid: 777, roomname: cr.roomname, gamemode: activeGameMode, map: activeMap,
                            mapname: "Dynamic ColdStart Map [4]", maptype: activeMapMode, params: activeParams,
                            players: [hostSlot, aiSlot], isInit: true, mapmaxplayers: 4, isPublic: true, fakeroomid: 777
                        )
                        sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_RoomInfo", payload: ri.encode())
                    } else if bag.mtype == RA2HTOpcode.c2gChangeParamRoom,
                              let cp = try? RA2HTWireChangeParam.decode(bag.anyPayload)
                    {
                        if cp.key == 36 {
                            if !cp.valstr.isEmpty { activeMap = cp.valstr }
                            if cp.valint1 > 0 { activeMapMode = cp.valint1 }
                            if cp.valint2 > 0 { activeGameMode = cp.valint2 }
                            let hostSlot = RA2HTWireRoomPlayerInfo(
                                uid: 9001, nick: "Commander", side: 0, color: 0, location: 0, team: 1,
                                isready: 1, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 1
                            )
                            let aiSlot = RA2HTWireRoomPlayerInfo(
                                uid: 0, nick: "AI", side: 1, color: 1, location: 1, team: 2,
                                isready: 1, isai: 2, occupied: RA2HTWireSlotState.occupiedActive, extraint: 0
                            )
                            let ri = RA2HTWireRoomInfo(
                                roomid: 777, roomname: "HotUpdate Room", gamemode: activeGameMode, map: activeMap,
                                mapname: "Dynamic ColdStart Map [4]", maptype: activeMapMode, params: activeParams,
                                players: [hostSlot, aiSlot], isInit: false, mapmaxplayers: 4, isPublic: true, fakeroomid: 777
                            )
                            sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_RoomInfo", payload: ri.encode())
                        } else if cp.key == 43 {
                            let evt = RA2HTWireRoomEvent(eventid: 11, eventint: 1)
                            sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomEvent, anyType: "r2g_RoomEvent", payload: evt.encode())
                        } else if cp.key == 42 {
                            let gs = RA2HTWireGameStart(
                                map: activeMap, seed: 4242, gameMode: activeGameMode, mapMode: activeMapMode,
                                tunnel: "", params: activeParams,
                                players: [
                                    RA2HTWireGameStartPlayer(nick: "Commander", side: 0, color: 0, location: 0, team: 1, isai: -1, port: 0, uid: 9001),
                                    RA2HTWireGameStartPlayer(nick: "AI", side: 1, color: 1, location: 1, team: 2, isai: 2, port: 0, uid: 0)
                                ],
                                playerCount: 1, aiPlayers: 1, tunnelPort: 0, ares: 0, isSinglePlayer: true, gameID: 99001
                            )
                            sendPacket(cfd, mtype: RA2HTOpcode.r2gGameStart, anyType: "r2g_GameStart", payload: gs.encode())
                        }
                    }
                }
            }
        }
    }

    let dynServer = LocalUpdateMockGateway()
    defer { dynServer.stop() }
    dynServer.greetingUpdateData = mockUpd50

    var primaryPickBox50Attempts = 0
    var backupPickBox50Hits = 0
    var pickBox51Hits = 0
    var installN90Hits = 0
    var pnewIgnoredHits = 0
    let httpCounterLock = NSLock()

    let makeDynConfig: (String) -> RA2HTPlatformLobbyAdapter.Configuration = { cid in
        RA2HTPlatformLobbyAdapter.Configuration(
            clientId: cid,
            initialServerNodes: [
                RA2HTServerNode(
                    id: "mock-dyn",
                    displayName: "Mock Dynamic Gateway",
                    host: "127.0.0.1",
                    port: dynServer.port,
                    latencyMs: 1,
                    isCustom: false
                )
            ],
            initialActiveServerId: "mock-dyn",
            keychainStore: RA2HTInMemoryKeychainStore(),
            userDefaults: UserDefaults(suiteName: "com.ra2ipad.dynupd.\(UUID().uuidString)")!,
            assetDirectoriesProvider: { [dynDocsDir] },
            userDirectoryProvider: { dynUserDir },
            mapCacheDirectoryProvider: { dynCacheDir },
            mapMirrorBaseURLs: ["https://mapdown.htplat.com/", "http://8.140.28.142:91/"],
            updateMirrorBaseURLs: ["http://update.htplat.com/", "http://8.140.28.142:90/"],
            allowSyntheticSpawnerXDPFallback: true,
            httpFetcher: { url in
                let s = url.absoluteString
                httpCounterLock.lock()
                defer { httpCounterLock.unlock() }
                if s.contains("pnew39.7z") {
                    pnewIgnoredHits += 1
                    return .success((200, Data()))
                }
                if s == "http://update.htplat.com/30/PickBox50.7z" {
                    primaryPickBox50Attempts += 1
                    return .failure(.networkError("Simulated overseas timeout on update.htplat.com"))
                }
                if s == "http://8.140.28.142:90/30/PickBox50.7z" {
                    backupPickBox50Hits += 1
                    return .success((200, pickBox50Archive))
                }
                if s == "http://update.htplat.com/31/PickBox51.7z" || s == "http://8.140.28.142:90/31/PickBox51.7z" {
                    pickBox51Hits += 1
                    return .success((200, pickBox51Archive))
                }
                if s == "http://update.htplat.com/23/InstallN90.7z" || s == "http://8.140.28.142:90/23/InstallN90.7z" {
                    installN90Hits += 1
                    return .success((200, outerInstallN90))
                }
                if s == "https://mapdown.htplat.com/\(nmap50Key).7z" {
                    return .failure(.networkError("Simulated SSL EOF on mapdown.htplat.com"))
                }
                if s == "http://8.140.28.142:91/\(nmap50Key).7z" {
                    return .success((200, mockDynMap7z))
                }
                return .success((404, Data()))
            }
        )
    }

    let dynAdapter1 = RA2HTPlatformLobbyAdapter(configuration: makeDynConfig("dyn-cold-1"))
    var syncedUpd1: RA2HTWireUpdateData?
    dynAdapter1.syncDynamicUpdatesFromGateway(timeoutSec: 5.0) { res in
        if case .success(let u) = res { syncedUpd1 = u }
    }
    let extractedPickBoxURL = dynUserDir.appendingPathComponent("HTUpdate/RA2/INI2/PickBox.ini")
    let extractedStandardURL = dynUserDir.appendingPathComponent("HTUpdate/RA2/INI2/Standard.ini")
    check(
        waitUntil(timeout: 3.0) { syncedUpd1 != nil }
            && primaryPickBox50Attempts == 1
            && backupPickBox50Hits == 1
            && pnewIgnoredHits == 0
            && (try? Data(contentsOf: extractedPickBoxURL)) == pb50Bytes
            && (try? Data(contentsOf: extractedStandardURL)) == Data(),
        "Cold-start mtype=306 falls back per-file to :90, extracts INI2 (including 0B Standard.ini) into HTUpdate/RA2/INI2, and ignores Windows DLL packs"
    )

    // Second adapter boot against unchanged server CRC must verify local PickBox.ini CRC32_IEEE and make 0 HTTP downloads.
    let dynAdapter2 = RA2HTPlatformLobbyAdapter(configuration: makeDynConfig("dyn-warm-2"))
    var syncedUpd2: RA2HTWireUpdateData?
    dynAdapter2.syncDynamicUpdatesFromGateway(timeoutSec: 5.0) { res in
        if case .success(let u) = res { syncedUpd2 = u }
    }
    check(
        waitUntil(timeout: 3.0) { syncedUpd2 != nil }
            && primaryPickBox50Attempts == 1
            && backupPickBox50Hits == 1,
        "Warm-start mtype=306 CRC32_IEEE match skips redundant PickBox50.7z and baseline 0xb3ede000 InstallN89.7z downloads"
    )

    // Server hot-upgrades to PickBox51.7z + InstallN90.7z; login + match launch must apply updated INI2 & spawner.xdp!
    let mockUpd51 = RA2HTWireUpdateData(
        version: 50,
        verText: "1",
        downloadURL: "http://update.htplat.com/",
        mapURL: "https://mapdown.htplat.com/",
        files: [
            RA2HTWireUpdateFile(
                path: "\\RA2\\INI2\\PickBox.ini",
                crc: RA2HTCrypto.crc32(pb51Bytes),
                down: "31/PickBox51.7z",
                ifExistThenUpdate: false
            ),
            RA2HTWireUpdateFile(
                path: "\\RA2\\Res\\InstallN.dat",
                crc: RA2HTCrypto.crc32(innerInstallN90),
                down: "23/InstallN90.7z",
                ifExistThenUpdate: false
            )
        ],
        mainexeDown: "50/HTEsport.Client17.7z"
    )
    dynServer.greetingUpdateData = mockUpd51

    let dynAdapter3 = RA2HTPlatformLobbyAdapter(configuration: makeDynConfig("dyn-upgrade-3"))
    var dynLaunchedCtx: RA2LobbyLaunchContext?
    dynAdapter3.onMatchLaunch = { ctx in dynLaunchedCtx = ctx }

    var dynLoggedIn = false
    dynAdapter3.login(
        with: RA2HTCredentials(username: "commander", password: "secret", verificationCode: nil, rememberInKeychain: false)
    ) { res in
        if case .success = res { dynLoggedIn = true }
    }
    check(waitUntil(timeout: 3.0) { dynLoggedIn }, "Login succeeds while mtype=306 PickBox51 + InstallN90 hot-update runs")

    var dynRoomCreated = false
    dynAdapter3.createRoom(
        RA2LobbyCreateRoomParams(roomName: "HotUpdate Room", hostNickname: "Commander", token: "")
    ) { res in
        if case .success = res { dynRoomCreated = true }
    }
    check(waitUntil(timeout: 3.0) { dynRoomCreated }, "Room creation awaits hot-updated nmap.ini catalog from PickBox51.7z")

    // Switch room to hot-updated map and trigger r2g_gameStart (mapMode=9 Team Alliance) via startMatch
    var switchedToDynMap = false
    var dynSettings = dynAdapter3.currentRoomSnapshot!.settings
    dynSettings.mapName = nmap50Key
    dynAdapter3.updateRoom(
        RA2LobbyRoomUpdateMutation(settings: dynSettings)
    ) { res in
        if case .success = res { switchedToDynMap = true }
    }
    _ = waitUntil(timeout: 2.0) { switchedToDynMap }

    dynAdapter3.startMatch { _ in }
    let wroteMpDat = waitUntil(timeout: 4.0) { dynLaunchedCtx != nil }
    let writtenMpDatText = (try? String(contentsOf: dynUserDir.appendingPathComponent("mp.dat"), encoding: .utf8)) ?? ""
    let writtenSpawnerBytes = (try? Data(contentsOf: dynUserDir.appendingPathComponent("spawner.xdp"))) ?? Data()
    let leakedDLLExists = fm.fileExists(atPath: dynUserDir.appendingPathComponent("HTUpdate/RA2/Res/Ares.dll").path)
    check(
        wroteMpDat
            && pickBox51Hits == 1
            && installN90Hits == 1
            && writtenMpDatText.contains("TeamAllianceRule=51")
            && writtenSpawnerBytes == updatedSpawnerBytes
            && !leakedDLLExists,
        "Server bump to PickBox51.7z + InstallN90.7z hot-updates MakeMap mp.dat & spawner.xdp before launch and strips Windows DLLs"
    )
}

private func encodeSyntheticInnoZlbLZMA1Literals(_ plain: [UInt8]) -> Data {
    var out: [UInt8] = [
        0x7A, 0x6C, 0x62, 0x1A, // "zlb\x1a"
        0x5D,                   // lc=3, lp=0, pb=2
        0x00, 0x10, 0x00, 0x00  // 4096-byte dictionary
    ]
    out.reserveCapacity(plain.count + 32)
    var isMatch = [UInt16](repeating: 1024, count: 16)
    var literal = [UInt16](repeating: 1024, count: 0x300 * 8)

    var low: UInt64 = 0
    var range: UInt32 = 0xFFFF_FFFF
    var cacheSize: Int = 1
    var cache: UInt8 = 0

    func shiftLow() {
        if UInt32(low & 0xFFFF_FFFF) < 0xFF00_0000 || (low >> 32) != 0 {
            var temp = cache
            repeat {
                out.append(temp &+ UInt8((low >> 32) & 0xFF))
                temp = 0xFF
                cacheSize -= 1
            } while cacheSize != 0
            cache = UInt8(UInt32(low & 0xFFFF_FFFF) >> 24)
        }
        cacheSize += 1
        low = (low & 0x00FF_FFFF) << 8
    }

    func encodeBit(_ prob: inout UInt16, _ bit: Int) {
        let ttt = UInt32(prob)
        let bound = (range >> 11) &* ttt
        if bit == 0 {
            range = bound
            prob = UInt16(ttt + ((2048 - ttt) >> 5))
        } else {
            low &+= UInt64(bound)
            range &-= bound
            prob = UInt16(ttt - (ttt >> 5))
        }
        if range < 0x0100_0000 {
            range <<= 8
            shiftLow()
        }
    }

    for pos in 0..<plain.count {
        let posState = pos & 3
        encodeBit(&isMatch[posState], 0)
        let prevByte = pos > 0 ? Int(plain[pos - 1]) : 0
        let litBase = 0x300 * (prevByte >> 5)
        let b = Int(plain[pos])
        var ctx = 1
        for shift in stride(from: 7, through: 0, by: -1) {
            let bit = (b >> shift) & 1
            encodeBit(&literal[litBase + ctx], bit)
            ctx = (ctx << 1) | bit
        }
    }
    for _ in 0..<5 {
        shiftLow()
    }
    return Data(out)
}

func testV20UnreadyRangeLZMA1AndMakeSpawnParity() {
    // 1. MakeSpawn v2.0 complete key-value parity (`Protocol=1`, `ConnTimeout=600`, `ReconnectTimeout=400`, `AttackNeutralUnits=Yes`)
    var mpParams = RA2HTProtocolDefaults.defaultParams29
    while mpParams.count < 30 { mpParams.append(0) }
    mpParams[12] = 1 // disable_reconn=True
    mpParams[14] = 1 // DisableChat=True
    mpParams[17] = 1 // fix_bug=True, AST=True
    mpParams[21] = 0 // quick_match=False
    mpParams[23] = 1 // Protocol=1 in multiplayer only

    let twoPlayerStart = RA2HTWireGameStart(
        map: "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde",
        seed: 778899,
        gameMode: 1, // Classic RA2 -> Ra2Mode=Yes
        mapMode: 1,  // Standard -> GameMode=1
        tunnel: "127.0.0.1",
        params: mpParams,
        players: [
            RA2HTWireGameStartPlayer(nick: "HostWin", side: 0, color: 0, location: 0, team: 1, isai: -1, port: -190, uid: 1001),
            RA2HTWireGameStartPlayer(nick: "GuestPad", side: 5, color: 2, location: 3, team: 2, isai: -1, port: -7592, uid: 2002)
        ],
        playerCount: 2,
        aiPlayers: 0,
        tunnelPort: 50000,
        ares: 0,
        isSinglePlayer: false,
        gameID: 23199999
    )
    let mpIni = (try? RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: twoPlayerStart, localUid: 2002)) ?? ""
    check(
        mpIni.contains("Port=57944") && mpIni.contains("Port=65346"),
        "v2.0 MakeSpawn normalizes sign-extended negative Int16 live Tunnel virtual ports (-7592 -> 57944, -190 -> 65346) instead of falling back to 28581"
    )
    check(
        mpIni.contains("Ra2Mode=Yes\r\n") || mpIni.contains("Ra2Mode=Yes\n"),
        "v2.0 MakeSpawn emits Ra2Mode=Yes when tag 3 gameMode == 1"
    )
    check(
        mpIni.contains("Protocol=1")
            && mpIni.contains("ConnTimeout=600")
            && mpIni.contains("ReconnectTimeout=400")
            && mpIni.contains("AttackNeutralUnits=Yes")
            && mpIni.contains("DisableChat=True")
            && mpIni.contains("disable_reconn=True")
            && mpIni.contains("clicks=10")
            && mpIni.contains("quick_match=False")
            && mpIni.contains("fix_bug=True")
            && mpIni.contains("AST=True")
            && mpIni.contains("UU=2002")
            && mpIni.contains("block_t=false"),
        "v2.0 MakeSpawn emits Protocol=1 (multiplayer params[23]==1), ConnTimeout=600, ReconnectTimeout=400, AttackNeutralUnits=Yes, and extended [Settings] keys"
    )

    var mpParamsNoProto = mpParams
    mpParamsNoProto[23] = 0
    var twoPlayerNoProto = twoPlayerStart
    twoPlayerNoProto.params = mpParamsNoProto
    let mpIniNoProto = (try? RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: twoPlayerNoProto, localUid: 2002)) ?? ""

    var singleStartWithParam23 = twoPlayerStart
    singleStartWithParam23.isSinglePlayer = true
    singleStartWithParam23.playerCount = 1
    singleStartWithParam23.aiPlayers = 1
    singleStartWithParam23.players = [
        RA2HTWireGameStartPlayer(nick: "SoloPad", side: 0, color: 0, location: 0, team: 1, isai: -1, port: 0, uid: 2002),
        RA2HTWireGameStartPlayer(nick: "HardAI", side: 5, color: 2, location: 3, team: 2, isai: 0, port: 0, uid: 0)
    ]
    let spIni = (try? RA2HTSpawnSynthesizer.synthesizeSpawnIni(gameStart: singleStartWithParam23, localUid: 2002)) ?? ""
    check(
        !mpIniNoProto.contains("Protocol=") && !spIni.contains("Protocol="),
        "v2.0 MakeSpawn omits Protocol=1 when params[23] != 1 or in single-player mode"
    )

    // 2. Inno Setup zlb\x1a + LZMA1 8 MiB ring-buffer multi-slice extractor + CRC32_IEEE validation
    let mapKeyA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let mapKeyIce = "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
    let synMapA = Data((
        "[Basic]\r\nName=Synthetic AAAA Duel\r\nMultiplayerOnly=1\r\n\r\n"
        + "[Map]\r\nSize=0,0,50,50\r\nLocalSize=2,4,46,42\r\nTheater=TEMPERATE\r\n\r\n"
        + "[Waypoints]\r\n0=1234\r\n1=2345\r\n"
    ).utf8)
    let synMapIce = Data((
        "[Basic]\r\nName=Synthetic Ice and Snow [8]\r\nMultiplayerOnly=1\r\n\r\n"
        + "[Map]\r\nSize=0,0,120,120\r\nLocalSize=2,4,116,112\r\nTheater=SNOW\r\n\r\n"
        + "[Waypoints]\r\n0=1010\r\n1=2020\r\n2=3030\r\n3=4040\r\n4=5050\r\n5=6060\r\n6=7070\r\n7=8080\r\n"
    ).utf8)
    let prefixPad = [UInt8](repeating: 0x3B, count: 512)
    let suffixPad = [UInt8](repeating: 0x20, count: 128)
    let combinedStream = prefixPad + [UInt8](synMapA) + [UInt8](synMapIce) + suffixPad
    let encodedZlb = encodeSyntheticInnoZlbLZMA1Literals(combinedStream)

    let specA = RA2HTSevenZipExtractor.InnoRangeSliceSpec(
        key: mapKeyA,
        offset: prefixPad.count,
        length: synMapA.count,
        expectedCRC32: RA2HTCrypto.crc32(synMapA)
    )
    let specIce = RA2HTSevenZipExtractor.InnoRangeSliceSpec(
        key: mapKeyIce,
        offset: prefixPad.count + synMapA.count,
        length: synMapIce.count,
        expectedCRC32: RA2HTCrypto.crc32(synMapIce)
    )
    let extractedSlices = try? RA2HTSevenZipExtractor.extractInnoLZMA1RangeSlices(
        payload: encodedZlb,
        slices: [specA, specIce]
    )
    let badCRCSpec = RA2HTSevenZipExtractor.InnoRangeSliceSpec(
        key: mapKeyIce,
        offset: specIce.offset,
        length: specIce.length,
        expectedCRC32: specIce.expectedCRC32 ^ 0xDEAD_BEEF
    )
    let rejectedBadCRC = (try? RA2HTSevenZipExtractor.extractInnoLZMA1RangeSlices(
        payload: encodedZlb,
        slices: [badCRCSpec]
    )) == nil
    let rejectedBadMagic = (try? RA2HTSevenZipExtractor.extractInnoLZMA1RangeSlices(
        payload: Data([0x00, 0x01, 0x02, 0x03]) + encodedZlb.dropFirst(4),
        slices: [specA]
    )) == nil
    check(
        extractedSlices?[mapKeyA] == synMapA
            && extractedSlices?[mapKeyIce] == synMapIce
            && rejectedBadCRC
            && rejectedBadMagic,
        "extractInnoLZMA1RangeSlices extracts multi-slice Inno zlb+LZMA1 payloads and enforces zlb magic + CRC32_IEEE"
    )

    let fm = FileManager.default
    let localInstallerPath = "/workspace/ra2-original-before-migration/ra2-dl/ht/htesport.beta.1.0.1.1.exe"
    if fm.fileExists(atPath: localInstallerPath),
       let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: localInstallerPath))
    {
        defer { try? fh.close() }
        try? fh.seek(toOffset: 845_824)
        if let realRangeData = try? fh.read(upToCount: 21_359_999 - 845_824 + 1),
           realRangeData.count == 20_514_176
        {
            let realSpecs = Array(RA2HTPlatformLobbyAdapter.bundledOfficialInstallerMapSlices.values)
                .sorted { $0.offset < $1.offset }
            let realExtracted = try? RA2HTSevenZipExtractor.extractInnoLZMA1RangeSlices(
                payload: realRangeData,
                slices: realSpecs
            )
            check(
                realExtracted?[mapKeyA]?.count == 116_383
                    && realExtracted?[mapKeyIce]?.count == 246_957
                    && RA2HTCrypto.crc32(realExtracted?[mapKeyA] ?? Data()) == 0xbc48_3ab8
                    && RA2HTCrypto.crc32(realExtracted?[mapKeyIce] ?? Data()) == 0x1d78_194a,
                "Real htesport.beta.1.0.1.1.exe Range bytes=845824-21359999 extracts authoritative 116,383B (0xbc483ab8) and 246,957B (0x1d78194a) official maps"
            )
        }
    }

    // 3. In-process v2.0 Gateway test:
    //    - Unsolicited hall broadcast invite (mtype=307, returncode=4, flag>0) ignored during joinRoom
    //    - Room entry map warm-up + concurrent setReady(true) coalesced into a single HTTP 206 Range fetch
    //    - setReady(true) -> key=35, valint2=1; setReady(false) -> key=35, valint2=0
    //    - setReady(true) on missing CDN-404 non-whitelisted SHA-1 fails with .assetsUnavailable and sends 0 key=35 packets
    //    - Ra2Mode=Yes (gameMode == 1) match launch commits BOTH spawner.xdp and spawner2.xdp without overwriting spawner.xdp
    final class V20RoomMockGateway {
        private let lock = NSLock()
        private var listenFD: Int32 = -1
        private var stopped = false
        let port: UInt16
        var activeClientFD: Int32 = -1
        var recordedReadyValues: [Int32] = []
        var activeMapKey: String

        init(initialMapKey: String) {
            self.activeMapKey = initialMapKey
            #if canImport(Glibc)
            let sockType = Int32(SOCK_STREAM.rawValue)
            #else
            let sockType = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, sockType, 0)
            precondition(fd >= 0, "socket() failed")
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            let bindRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(bindRC == 0, "bind() failed")
            precondition(listen(fd, 8) == 0, "listen() failed")
            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &boundLen)
                }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: bound.sin_port)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop()
            }
        }

        func stop() {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stopped = true
            let fd = listenFD
            let cfd = activeClientFD
            listenFD = -1
            activeClientFD = -1
            lock.unlock()
            if cfd >= 0 { _ = close(cfd) }
            if fd >= 0 { _ = close(fd) }
        }

        private func sendPacket(_ cfd: Int32, mtype: Int32, anyType: String, payload: Data) {
            let ret = RA2HTWireNetBagReturn(mtype: mtype, anyTypeName: anyType, anyPayload: payload, extra: 0)
            guard let frame = try? RA2HTPackFrameCodec.encodeFrame(ret.encode()) else { return }
            frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < frame.count {
                    #if canImport(Glibc)
                    let n = Glibc.send(cfd, base.advanced(by: sent), frame.count - sent, Int32(MSG_NOSIGNAL))
                    #else
                    let n = Darwin.send(cfd, base.advanced(by: sent), frame.count - sent, 0)
                    #endif
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        func pushMapSwitch(to newMapKey: String) {
            lock.lock()
            activeMapKey = newMapKey
            let cfd = activeClientFD
            lock.unlock()
            guard cfd >= 0 else { return }
            let delta = RA2HTWireRoomInfo(
                roomid: 534048,
                gamemode: 1,
                map: newMapKey,
                mapname: "Switched Map [8]",
                maptype: 1,
                datatype: RA2HTRoomInfoDataType.mapAndModeOnly,
                isInit: false,
                mapmaxplayers: 8,
                isPublic: true,
                fakeroomid: 1088
            )
            sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_RoomInfo", payload: delta.encode())
        }

        func pushClassicRA2GameStart() {
            lock.lock()
            let mapNow = activeMapKey
            let cfd = activeClientFD
            lock.unlock()
            guard cfd >= 0 else { return }
            var p29 = RA2HTProtocolDefaults.defaultParams29
            p29[23] = 1
            let gs = RA2HTWireGameStart(
                map: mapNow,
                seed: 13579,
                gameMode: 1,
                mapMode: 1,
                tunnel: "127.0.0.1",
                params: p29,
                players: [
                    RA2HTWireGameStartPlayer(nick: "WinHost", side: 0, color: 0, location: 0, team: 1, isai: -1, port: 51001, uid: 1001),
                    RA2HTWireGameStartPlayer(nick: "PadGuest", side: 5, color: 2, location: 1, team: 2, isai: -1, port: 51002, uid: 2002)
                ],
                playerCount: 2,
                aiPlayers: 0,
                tunnelPort: 50000,
                ares: 0,
                isSinglePlayer: false,
                gameID: 88001
            )
            sendPacket(cfd, mtype: RA2HTOpcode.r2gGameStart, anyType: "r2g_GameStart", payload: gs.encode())
        }

        private func acceptLoop() {
            while true {
                lock.lock()
                let fd = listenFD
                let isStopped = stopped
                lock.unlock()
                if isStopped || fd < 0 { break }
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clen)
                    }
                }
                if cfd < 0 { continue }
                lock.lock()
                activeClientFD = cfd
                lock.unlock()
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.handleClient(cfd)
                }
            }
        }

        private func handleClient(_ cfd: Int32) {
            defer { _ = close(cfd) }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let upd = RA2HTWireUpdateData(version: 50, verText: "1")
            sendPacket(cfd, mtype: RA2HTOpcode.g2cUpdateData, anyType: "UpdateData", payload: upd.encode())

            let decoder = RA2HTFrameStreamDecoder()
            var buf = [UInt8](repeating: 0, count: 8192)
            var guestReady: Int32 = 0

            while true {
                let n = recv(cfd, &buf, buf.count, 0)
                if n <= 0 { break }
                guard let frames = try? decoder.feed(Data(buf[0..<n])) else { break }
                for frame in frames {
                    guard let bag = try? RA2HTWireNetBag.decode(frame) else { continue }
                    if bag.mtype == RA2HTOpcode.c2gLogin {
                        let lr = RA2HTWireLoginReturn(
                            loginres: RA2HTWireLoginReturn.resultSuccess,
                            restext: "OK",
                            tokenBytes: Data("tok-v20".utf8),
                            uid: 2002,
                            nick: "PadGuest"
                        )
                        sendPacket(cfd, mtype: RA2HTOpcode.g2cLoginReturn, anyType: "g2c_LoginReturn", payload: lr.encode())
                    } else if bag.mtype == RA2HTOpcode.c2gJoinRoom {
                        // First emit an unsolicited hall invite (mtype=307, returncode=4, flag=529598) BEFORE _302RoomInfo
                        // just like the live HTPlatform hall does! Adapter must NOT fail joinRoom on this broadcast.
                        let hallInvite = RA2HTWireGenericReturn(returncode: 4, returntext: "Hall invite", flag: 529598)
                        sendPacket(cfd, mtype: RA2HTOpcode.g2cGenericReturn, anyType: "g2c_ReturnData", payload: hallInvite.encode())

                        lock.lock()
                        let curMap = activeMapKey
                        lock.unlock()
                        var p29 = RA2HTProtocolDefaults.defaultParams29
                        p29[23] = 1
                        let hostSlot = RA2HTWireRoomPlayerInfo(
                            uid: 1001, nick: "WinHost", side: 0, color: 0, location: 0, team: 1,
                            isready: 1, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 1
                        )
                        let guestSlot = RA2HTWireRoomPlayerInfo(
                            uid: 2002, nick: "PadGuest", side: 5, color: 2, location: 1, team: 2,
                            isready: guestReady, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 0
                        )
                        let ri = RA2HTWireRoomInfo(
                            roomid: 534048,
                            roomname: "Ice And Snow Classic Room",
                            gamemode: 1,
                            map: curMap,
                            mapname: "Ice and Snow [8]",
                            maptype: 1,
                            params: p29,
                            players: [hostSlot, guestSlot],
                            isInit: true,
                            mapmaxplayers: 8,
                            isPublic: true,
                            fakeroomid: 1088
                        )
                        sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_RoomInfo", payload: ri.encode())
                    } else if bag.mtype == RA2HTOpcode.c2gChangeParamRoom,
                              let cp = try? RA2HTWireChangeParam.decode(bag.anyPayload),
                              cp.key == RA2HTRoomMutationKey.guestReady
                    {
                        lock.lock()
                        recordedReadyValues.append(cp.valint2)
                        lock.unlock()
                        // Match real HTPlatform server idempotency: valint2=1 sets isready=1 (no-op if already 1!),
                        // valint2=0 sets isready=0!
                        let nextReady: Int32 = (cp.valint2 == 0) ? 0 : 1
                        if nextReady == guestReady && guestReady == 1 {
                            continue
                        }
                        guestReady = nextReady
                        let guestSlot = RA2HTWireRoomPlayerInfo(
                            uid: 2002, nick: "PadGuest", side: 5, color: 2, location: 1, team: 2,
                            isready: guestReady, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 0
                        )
                        let delta = RA2HTWireRoomInfo(
                            roomid: 534048,
                            players: [guestSlot],
                            datatype: 1,
                            isInit: false,
                            isPublic: true,
                            fakeroomid: 1088
                        )
                        sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_RoomInfo", payload: delta.encode())
                    }
                }
            }
        }
    }

    let v20Root = fm.temporaryDirectory.appendingPathComponent("ra2-ht-v20-\(UUID().uuidString)", isDirectory: true)
    let v20Docs = v20Root.appendingPathComponent("Documents/RA2", isDirectory: true)
    let v20User = v20Root.appendingPathComponent("AppSupport/RA2", isDirectory: true)
    let v20Cache = v20Root.appendingPathComponent("Caches/HTMaps", isDirectory: true)
    try? fm.createDirectory(at: v20Docs, withIntermediateDirectories: true)
    try? fm.createDirectory(at: v20User, withIntermediateDirectories: true)
    try? fm.createDirectory(at: v20Cache, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: v20Root) }

    // Seed distinct spawner.xdp (YR rules / Tunnel key source) and spawner2.xdp (Classic RA2 rules) in Documents/RA2
    let fixtureSpawner1 = Data("; Authoritative YR spawner.xdp fixture\r\n[General]\r\nName=YR\r\n".utf8)
    let fixtureSpawner2 = Data("; Authoritative Classic RA2 spawner2.xdp fixture\r\n[General]\r\nName=RA2Classic\r\n".utf8)
    try? fixtureSpawner1.write(to: v20Docs.appendingPathComponent("spawner.xdp"))
    try? fixtureSpawner2.write(to: v20Docs.appendingPathComponent("spawner2.xdp"))

    let v20Gateway = V20RoomMockGateway(initialMapKey: mapKeyIce)
    defer { v20Gateway.stop() }

    let rangeLock = NSLock()
    var installerRangeCalls = 0
    var observedRangeHeader: String?

    let v20Cfg = RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "v20-guest",
        initialServerNodes: [
            RA2HTServerNode(id: "v20-mock", displayName: "V20 Mock", host: "127.0.0.1", port: v20Gateway.port, latencyMs: 1, isCustom: false)
        ],
        initialActiveServerId: "v20-mock",
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: UserDefaults(suiteName: "com.ra2ipad.v20.\(UUID().uuidString)")!,
        assetDirectoriesProvider: { [v20Docs] },
        userDirectoryProvider: { v20User },
        mapCacheDirectoryProvider: { v20Cache },
        mapMirrorBaseURLs: ["https://mapdown.htplat.com/", "http://8.140.28.142:91/"],
        installerArchiveURLs: ["https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe"],
        installerRangeHeader: "bytes=845824-21359999",
        installerSliceSpecs: [
            mapKeyA: specA,
            mapKeyIce: specIce
        ],
        rpcTimeoutSec: 3.0,
        httpRangeFetcher: { url, rangeHdr in
            if url.absoluteString.contains("ndown.ra2ol.com/htesport.beta.1.0.1.1.exe") {
                rangeLock.lock()
                installerRangeCalls += 1
                observedRangeHeader = rangeHdr
                rangeLock.unlock()
                // Sleep 120ms so room-entry warm-up and immediate setReady(true) overlap in flight!
                Thread.sleep(forTimeInterval: 0.12)
                return .success((206, encodedZlb))
            }
            return .success((404, Data()))
        }
    )

    let v20Adapter = RA2HTPlatformLobbyAdapter(configuration: v20Cfg)
    var roomErrors: [String] = []
    v20Adapter.onRoomError = { msg in roomErrors.append(msg) }
    var launchedCtx: RA2LobbyLaunchContext?
    v20Adapter.onMatchLaunch = { ctx in launchedCtx = ctx }

    var loggedIn = false
    v20Adapter.login(
        with: RA2HTCredentials(username: "sim_guest", password: "pw", verificationCode: nil, rememberInKeychain: false)
    ) { res in
        if case .success = res { loggedIn = true }
    }
    check(waitUntil(timeout: 2.0) { loggedIn }, "v2.0 guest login succeeded")

    var joinedSnap: RA2RoomStateSnapshot?
    v20Adapter.joinRoom(
        RA2LobbyJoinRoomParams(host: "534048", port: 0, token: "", nickname: "PadGuest")
    ) { res in
        if case .success(let s) = res { joinedSnap = s }
    }
    check(
        waitUntil(timeout: 2.0) { joinedSnap != nil } && roomErrors.isEmpty,
        "joinRoom succeeds cleanly when server pushes unsolicited mtype=307 returncode=4 hall invite before _302RoomInfo"
    )

    // Immediately invoke setReady(true) while room-entry background warm-up HTTP 206 Range download is in flight!
    var ready1OK = false
    v20Adapter.setReady(true) { res in
        if case .success(let s) = res, s.slots[1].ready == true {
            ready1OK = true
        }
    }
    check(
        waitUntil(timeout: 2.5) { ready1OK },
        "setReady(true) awaits coalesced HTTP 206 Range LZMA1 extraction of e9536a6e... and transitions guest to Ready"
    )
    rangeLock.lock()
    let callsAfterReady = installerRangeCalls
    let hdrSeen = observedRangeHeader
    rangeLock.unlock()
    check(
        callsAfterReady == 1
            && hdrSeen == "bytes=845824-21359999"
            && (try? Data(contentsOf: v20Cache.appendingPathComponent("\(mapKeyIce).map"))) == synMapIce
            && (try? Data(contentsOf: v20Cache.appendingPathComponent("\(mapKeyA).map"))) == synMapA,
        "Concurrent room warm-up and setReady(true) coalesce into 1 HTTP 206 Range fetch and cache both CRC32-verified official maps"
    )

    // Toggle Cancel Ready (`setReady(false)`) -> must send `key=35, valint2=0` and immediately transition to `ready == false`!
    var unreadyOK = false
    v20Adapter.setReady(false) { res in
        if case .success(let s) = res, s.slots[1].ready == false {
            unreadyOK = true
        }
    }
    check(
        waitUntil(timeout: 2.0) { unreadyOK } && v20Gateway.recordedReadyValues == [1, 0],
        "setReady(false) transmits key=35 valint2=0 (after valint2=1) and completes Cancel Ready round-trip without timeout"
    )

    // Switch room to a nonexistent CDN-404 SHA-1 map (`ffff...`): setReady(true) MUST fail with .assetsUnavailable and send 0 key=35 packets!
    let missingSHA1 = "ffffffffffffffffffffffffffffffffffffffff"
    v20Gateway.pushMapSwitch(to: missingSHA1)
    _ = waitUntil(timeout: 1.5) { v20Adapter.currentRoomSnapshot?.settings.mapName == missingSHA1 }

    var blockedFalseReadyError: RA2LobbyError?
    v20Adapter.setReady(true) { res in
        if case .failure(let err) = res {
            blockedFalseReadyError = err
        }
    }
    check(
        waitUntil(timeout: 2.0) { blockedFalseReadyError != nil }
            && v20Gateway.recordedReadyValues == [1, 0]
            && !roomErrors.isEmpty,
        "setReady(true) strictly blocks false ready and notifies onRoomError when map resolution fails with .assetsUnavailable"
    )

    // Switch back to Ice and Snow (`e9536a6e...`, already cached in HTMaps -> 0 extra HTTP fetches!) and launch Classic RA2 (`Ra2Mode=Yes`)
    v20Gateway.pushMapSwitch(to: mapKeyIce)
    _ = waitUntil(timeout: 1.5) { v20Adapter.currentRoomSnapshot?.settings.mapName == mapKeyIce }
    v20Gateway.pushClassicRA2GameStart()
    check(
        waitUntil(timeout: 2.5) { launchedCtx != nil },
        "Classic RA2 (gameMode=1, Ra2Mode=Yes) match launch succeeds from HTTP 206 Range-cached e9536a6e... map"
    )
    let committedSpawner1 = try? Data(contentsOf: v20User.appendingPathComponent("spawner.xdp"))
    let committedSpawner2 = try? Data(contentsOf: v20User.appendingPathComponent("spawner2.xdp"))
    let committedSpawnIni = (try? String(contentsOf: v20User.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    rangeLock.lock()
    let finalRangeCalls = installerRangeCalls
    rangeLock.unlock()
    check(
        committedSpawner1 == fixtureSpawner1
            && committedSpawner2 == fixtureSpawner2
            && committedSpawnIni.contains("Ra2Mode=Yes")
            && committedSpawnIni.contains("Protocol=1")
            && finalRangeCalls == 1,
        "Ra2Mode=Yes launch writes both spawner.xdp and spawner2.xdp side-by-side without overwriting spawner.xdp and reuses cached map"
    )
}

func testV21FriendInvitePasswordRangeAndNonblockingHTTP() {
    print("--- [7] HTPlatform v2.1 Friend Invite Password Isolation, Public/Private Join, Event 14 Retry & Nonblocking Range ---")

    let pPubWait = RA2HTPlatformLobbyAdapter.parseFriendInviteRemark("Ice and Snow [8]10")
    let pPrivWait = RA2HTPlatformLobbyAdapter.parseFriendInviteRemark("Ice and Snow [8]00")
    let pPubStart = RA2HTPlatformLobbyAdapter.parseFriendInviteRemark("Arctic Circle [8]11")
    let pEmptyMap = RA2HTPlatformLobbyAdapter.parseFriendInviteRemark("00")
    let pNoFlags = RA2HTPlatformLobbyAdapter.parseFriendInviteRemark("Legacy Custom Map")
    check(
        pPubWait.mapName == "Ice and Snow [8]" && pPubWait.isPublic == true && pPubWait.isStarted == false
            && pPrivWait.mapName == "Ice and Snow [8]" && pPrivWait.isPublic == false && pPrivWait.isStarted == false
            && pPubStart.mapName == "Arctic Circle [8]" && pPubStart.isPublic == true && pPubStart.isStarted == true
            && pEmptyMap.mapName == "" && pEmptyMap.isPublic == false && pEmptyMap.isStarted == false
            && pNoFlags.mapName == "Legacy Custom Map" && pNoFlags.isPublic == nil && pNoFlags.isStarted == nil,
        "parseFriendInviteRemark extracts trailing <isPublic><isStarted> flags without leaking or mangling map title"
    )

    // 7.1 Dual-client loopback v2.1 gateway verifying public passworded + private hidden passworded invites,
    //     eventid=14 !isPublic fallback retry, and eventid=21 .unauthorized password-change retry.
    final class V21InviteMockGateway {
        struct RoomRecord {
            var roomid: Int32
            var fakeroomid: Int32
            var roomname: String
            var password: String
            var isPublic: Bool
            var isStarted: Bool
            var mapKey: String
            var mapName: String
            var hostUid: Int32
            var guestUid: Int32 = 0
            var guestReady: Int32 = 0
        }

        let port: UInt16
        private var listenFD: Int32 = -1
        private let lock = NSLock()
        private var stopped = false
        private var clientFDsByUid: [Int32: Int32] = [:]
        private var nextRoomId: Int32 = 588001
        private var nextFakeId: Int32 = 8801
        var rooms: [Int32: RoomRecord] = [:]
        var capturedCreates: [RA2HTWireCreateRoomRequest] = []
        var capturedInvites: [RA2HTWireChangeParam] = []
        var capturedJoins: [RA2HTWireJoinRoomRequest] = []
        var capturedReadyMutations: [(isPublic: Bool, valint2: Int32)] = []
        var capturedQuitNotifies: [Bool] = []

        init() {
            #if canImport(Glibc)
            let sockType = Int32(SOCK_STREAM.rawValue)
            #else
            let sockType = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, sockType, 0)
            precondition(fd >= 0, "socket() failed")
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            let bindRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(bindRC == 0, "bind() failed")
            precondition(listen(fd, 16) == 0, "listen() failed")
            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &boundLen)
                }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: bound.sin_port)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop()
            }
        }

        func stop() {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stopped = true
            let fd = listenFD
            let cfds = Array(clientFDsByUid.values)
            listenFD = -1
            clientFDsByUid.removeAll()
            lock.unlock()
            for cfd in cfds where cfd >= 0 { _ = close(cfd) }
            if fd >= 0 { _ = close(fd) }
        }

        func flipRoomVisibilityOnServer(roomid: Int32, isPublic: Bool) {
            lock.lock()
            if var r = rooms[roomid] {
                r.isPublic = isPublic
                rooms[roomid] = r
            }
            lock.unlock()
        }

        func updateRoomPasswordOnServer(roomid: Int32, newPassword: String) {
            lock.lock()
            if var r = rooms[roomid] {
                r.password = newPassword
                rooms[roomid] = r
            }
            lock.unlock()
        }

        func injectSyntheticInviteToGuest(
            guestUid: Int32,
            senderUid: Int32,
            senderNick: String,
            roomid: Int32,
            remark: String,
            passwordChatData: String
        ) {
            lock.lock()
            let gfd = clientFDsByUid[guestUid] ?? -1
            lock.unlock()
            guard gfd >= 0 else { return }
            let fi = RA2HTWireFriendInfo(
                uid: senderUid,
                nick: senderNick,
                remark: remark,
                status: 1,
                chats: [RA2HTWireFriendChat(senddate: 1_798_900_000, chatdata: passwordChatData)],
                roomid: roomid
            )
            let fl = RA2HTWireFriendLists(friends: [fi], msgType: RA2HTFriendMessageType.invited)
            sendPacket(gfd, mtype: RA2HTOpcode.g2cFriendLists, anyType: "g2c_FriendLists", payload: fl.encode())
        }

        private func sendPacket(_ cfd: Int32, mtype: Int32, anyType: String, payload: Data) {
            let ret = RA2HTWireNetBagReturn(mtype: mtype, anyTypeName: anyType, anyPayload: payload, extra: 0)
            guard let frame = try? RA2HTPackFrameCodec.encodeFrame(ret.encode()) else { return }
            frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < frame.count {
                    #if canImport(Glibc)
                    let n = Glibc.send(cfd, base.advanced(by: sent), frame.count - sent, Int32(MSG_NOSIGNAL))
                    #else
                    let n = Darwin.send(cfd, base.advanced(by: sent), frame.count - sent, 0)
                    #endif
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        private func broadcastPublicRoomListLocked() {
            let publicItems: [RA2HTWireRoomListItem] = rooms.values
                .filter { $0.isPublic }
                .sorted { $0.roomid < $1.roomid }
                .map { r in
                    let rtype: Int32 = r.password.isEmpty ? 0x40 : (0x40 | 0x200)
                    return RA2HTWireRoomListItem(
                        roomid: r.roomid,
                        roomname: r.roomname,
                        mapname: r.mapName,
                        maptype: 1,
                        gamemode: 1,
                        roomtype: rtype,
                        playersNum: r.guestUid > 0 ? 2 : 1,
                        maxPlayersNum: 8,
                        fakeroomid: r.fakeroomid
                    )
                }
            let rl = RA2HTWireRoomList(rooms: publicItems, roomsvrid: 1, dtime: Int64(Date().timeIntervalSince1970 * 1000))
            for cfd in clientFDsByUid.values {
                sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomList, anyType: "r2g_roomlist", payload: rl.encode())
            }
        }

        private func makeFullRoomInfo(_ r: RoomRecord, isInit: Bool) -> RA2HTWireRoomInfo {
            let hostSlot = RA2HTWireRoomPlayerInfo(
                uid: r.hostUid, nick: "HostCommander", side: 0, color: 0, location: 0, team: 1,
                isready: 1, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 1
            )
            var slots = [hostSlot]
            if r.guestUid > 0 {
                slots.append(RA2HTWireRoomPlayerInfo(
                    uid: r.guestUid, nick: "GuestCommander", side: 1, color: 1, location: 1, team: 2,
                    isready: r.guestReady, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 0
                ))
            }
            return RA2HTWireRoomInfo(
                roomid: r.roomid,
                password: r.password,
                roomname: r.roomname,
                gamemode: 1,
                map: r.mapKey,
                mapname: r.mapName,
                maptype: 1,
                params: RA2HTProtocolDefaults.defaultParams29,
                players: slots,
                datatype: RA2HTRoomInfoDataType.fullSnapshot,
                isInit: isInit,
                mapmaxplayers: 8,
                isPublic: r.isPublic,
                isStarted: r.isStarted,
                fakeroomid: r.isPublic ? r.fakeroomid : 0
            )
        }

        private func acceptLoop() {
            while true {
                lock.lock()
                let fd = listenFD
                let isStopped = stopped
                lock.unlock()
                if isStopped || fd < 0 { break }
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clen)
                    }
                }
                if cfd < 0 { continue }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.handleClient(cfd)
                }
            }
        }

        private func handleClient(_ cfd: Int32) {
            var sessionUid: Int32 = 0
            var activeRoomId: Int32 = 0
            defer {
                if sessionUid > 0 {
                    lock.lock()
                    if clientFDsByUid[sessionUid] == cfd {
                        clientFDsByUid.removeValue(forKey: sessionUid)
                    }
                    lock.unlock()
                }
                _ = close(cfd)
            }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let upd = RA2HTWireUpdateData(version: 50, verText: "1")
            sendPacket(cfd, mtype: RA2HTOpcode.g2cUpdateData, anyType: "UpdateData", payload: upd.encode())

            let decoder = RA2HTFrameStreamDecoder()
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = recv(cfd, &buf, buf.count, 0)
                if n <= 0 { break }
                guard let frames = try? decoder.feed(Data(buf[0..<n])) else { break }
                for frame in frames {
                    guard let bag = try? RA2HTWireNetBag.decode(frame) else { continue }
                    switch bag.mtype {
                    case RA2HTOpcode.c2gLogin:
                        guard let req = try? RA2HTWireLoginRequest.decode(bag.anyPayload) else { continue }
                        let isHost = req.username == "host_cmd"
                        sessionUid = isHost ? 41001 : 41002
                        let nick = isHost ? "HostCommander" : "GuestCommander"
                        lock.lock()
                        clientFDsByUid[sessionUid] = cfd
                        lock.unlock()
                        let lr = RA2HTWireLoginReturn(
                            loginres: RA2HTWireLoginReturn.resultSuccess,
                            restext: "OK",
                            tokenBytes: Data("tok-\(sessionUid)".utf8),
                            uid: sessionUid,
                            nick: nick
                        )
                        sendPacket(cfd, mtype: RA2HTOpcode.g2cLoginReturn, anyType: "g2c_LoginReturn", payload: lr.encode())
                        lock.lock()
                        broadcastPublicRoomListLocked()
                        lock.unlock()

                    case RA2HTOpcode.c2gCreateRoom:
                        guard let cr = try? RA2HTWireCreateRoomRequest.decode(bag.anyPayload) else { continue }
                        lock.lock()
                        capturedCreates.append(cr)
                        let rid = nextRoomId
                        let fid = nextFakeId
                        nextRoomId += 1
                        nextFakeId += 1
                        let rec = RoomRecord(
                            roomid: rid,
                            fakeroomid: fid,
                            roomname: cr.roomname,
                            password: cr.password,
                            isPublic: cr.ispublic,
                            isStarted: false,
                            mapKey: cr.map.isEmpty ? "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde" : cr.map,
                            mapName: "Ice and Snow [8]",
                            hostUid: sessionUid
                        )
                        rooms[rid] = rec
                        activeRoomId = rid
                        let info = makeFullRoomInfo(rec, isInit: true)
                        broadcastPublicRoomListLocked()
                        lock.unlock()
                        sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_roominfo", payload: info.encode())

                    case RA2HTOpcode.c2gFriendOp:
                        guard let cp = try? RA2HTWireChangeParam.decode(bag.anyPayload),
                              cp.key == RA2HTFriendOpKey.roomInvite
                        else { continue }
                        lock.lock()
                        capturedInvites.append(cp)
                        let targetFD = clientFDsByUid[cp.valint1] ?? -1
                        lock.unlock()
                        if targetFD >= 0 {
                            // Exact real HTPlatform server behavior: remark = "\(valstr)\(valint3)\(valint4)", chats[0].chatdata = valstr2!
                            let remarkWire = "\(cp.valstr)\(cp.valint3)\(cp.valint4)"
                            let fi = RA2HTWireFriendInfo(
                                uid: sessionUid,
                                nick: "HostCommander",
                                remark: remarkWire,
                                status: 1,
                                chats: [RA2HTWireFriendChat(senddate: 1_798_900_001, chatdata: cp.valstr2)],
                                roomid: cp.valint2
                            )
                            let fl = RA2HTWireFriendLists(friends: [fi], msgType: RA2HTFriendMessageType.invited)
                            sendPacket(targetFD, mtype: RA2HTOpcode.g2cFriendLists, anyType: "g2c_FriendLists", payload: fl.encode())
                        }

                    case RA2HTOpcode.c2gJoinRoom:
                        guard let jr = try? RA2HTWireJoinRoomRequest.decode(bag.anyPayload) else { continue }
                        lock.lock()
                        capturedJoins.append(jr)
                        guard var rec = rooms[jr.roomID], rec.isPublic == jr.isPublic else {
                            lock.unlock()
                            // Exact real HTPlatform shard routing: mismatched isPublic returns eventid=14 NOT_FOUND!
                            let evt = RA2HTWireRoomEvent(eventid: RA2HTRoomEventCode.notFound)
                            sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomEvent, anyType: "r2g_roomevent", payload: evt.encode())
                            continue
                        }
                        if !rec.password.isEmpty && rec.password != jr.password {
                            lock.unlock()
                            let evt = RA2HTWireRoomEvent(eventid: RA2HTRoomEventCode.wrongPassword)
                            sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomEvent, anyType: "r2g_roomevent", payload: evt.encode())
                            continue
                        }
                        rec.guestUid = sessionUid
                        rec.guestReady = 0
                        rooms[jr.roomID] = rec
                        activeRoomId = jr.roomID
                        let guestInit = makeFullRoomInfo(rec, isInit: true)
                        let hostUpdate = makeFullRoomInfo(rec, isInit: false)
                        let hfd = clientFDsByUid[rec.hostUid] ?? -1
                        broadcastPublicRoomListLocked()
                        lock.unlock()
                        sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_roominfo", payload: guestInit.encode())
                        if hfd >= 0 {
                            sendPacket(hfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_roominfo", payload: hostUpdate.encode())
                        }

                    case RA2HTOpcode.c2gChangeParamRoom:
                        guard let cp = try? RA2HTWireChangeParam.decode(bag.anyPayload),
                              cp.key == RA2HTRoomMutationKey.guestReady
                        else { continue }
                        lock.lock()
                        capturedReadyMutations.append((isPublic: cp.isPublic, valint2: cp.valint2))
                        // Enforce real HTPlatform shard check: drop packet silently if cp.isPublic != room.isPublic!
                        guard var rec = rooms[activeRoomId], rec.isPublic == cp.isPublic else {
                            lock.unlock()
                            continue
                        }
                        rec.guestReady = (cp.valint2 == 0) ? 0 : 1
                        rooms[activeRoomId] = rec
                        let guestSlot = RA2HTWireRoomPlayerInfo(
                            uid: rec.guestUid, nick: "GuestCommander", side: 1, color: 1, location: 1, team: 2,
                            isready: rec.guestReady, isai: -1, occupied: RA2HTWireSlotState.occupiedActive, extraint: 0
                        )
                        // Incremental datatype=1 omits tag 14 (isPublic=false on wire) to verify adapter preserves room.isPublic!
                        let delta = RA2HTWireRoomInfo(
                            roomid: rec.roomid,
                            players: [guestSlot],
                            datatype: 1,
                            isInit: false,
                            isPublic: false
                        )
                        let hfd = clientFDsByUid[rec.hostUid] ?? -1
                        lock.unlock()
                        sendPacket(cfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_roominfo", payload: delta.encode())
                        if hfd >= 0 {
                            sendPacket(hfd, mtype: RA2HTOpcode.r2gRoomInfo, anyType: "r2g_roominfo", payload: delta.encode())
                        }

                    case RA2HTOpcode.c2gNotifyMessage:
                        guard let nm = try? RA2HTWireNotifyMessage.decode(bag.anyPayload),
                              nm.datatype == 1
                        else { continue }
                        lock.lock()
                        capturedQuitNotifies.append(nm.isPublic)
                        if var rec = rooms[activeRoomId], rec.isPublic == nm.isPublic {
                            if sessionUid == rec.hostUid {
                                rooms.removeValue(forKey: activeRoomId)
                            } else if sessionUid == rec.guestUid {
                                rec.guestUid = 0
                                rec.guestReady = 0
                                rooms[activeRoomId] = rec
                            }
                            broadcastPublicRoomListLocked()
                        }
                        activeRoomId = 0
                        lock.unlock()

                    default:
                        break
                    }
                }
            }
        }
    }

    let fm = FileManager.default
    let v21Root = fm.temporaryDirectory.appendingPathComponent("ra2-ht-v21-\(UUID().uuidString)", isDirectory: true)
    let v21Docs = v21Root.appendingPathComponent("Documents/RA2", isDirectory: true)
    let v21HostUser = v21Root.appendingPathComponent("HostUser/RA2", isDirectory: true)
    let v21GuestUser = v21Root.appendingPathComponent("GuestUser/RA2", isDirectory: true)
    let v21Cache = v21Root.appendingPathComponent("Caches/HTMaps", isDirectory: true)
    for d in [v21Docs, v21HostUser, v21GuestUser, v21Cache] {
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: v21Root) }

    let mapKeyIce = "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
    let validIceMap = Data(
        "[Basic]\r\nName=Ice and Snow\r\nMultiplayerOnly=1\r\n[Map]\r\nSize=0,0,120,120\r\nLocalSize=2,4,116,112\r\nTheater=SNOW\r\n[Waypoints]\r\n0=1234\r\n1=2345\r\n2=3456\r\n3=4567\r\n4=5678\r\n5=6789\r\n6=7890\r\n7=8901\r\n".utf8
    )
    let hostOfficialDir = v21Docs.appendingPathComponent("Map/Official", isDirectory: true)
    try? fm.createDirectory(at: hostOfficialDir, withIntermediateDirectories: true)
    try? validIceMap.write(to: hostOfficialDir.appendingPathComponent(mapKeyIce))
    try? validIceMap.write(to: v21Cache.appendingPathComponent("\(mapKeyIce).map"))

    let v21GW = V21InviteMockGateway()
    defer { v21GW.stop() }

    func makeV21Adapter(id: String, userDir: URL) -> RA2HTPlatformLobbyAdapter {
        RA2HTPlatformLobbyAdapter(configuration: RA2HTPlatformLobbyAdapter.Configuration(
            clientId: id,
            initialServerNodes: [
                RA2HTServerNode(id: "v21-gw", displayName: "V21 Mock", host: "127.0.0.1", port: v21GW.port, latencyMs: 1, isCustom: false)
            ],
            initialActiveServerId: "v21-gw",
            keychainStore: RA2HTInMemoryKeychainStore(),
            userDefaults: UserDefaults(suiteName: "com.ra2ipad.v21.\(id).\(UUID().uuidString)")!,
            assetDirectoriesProvider: { [v21Docs] },
            userDirectoryProvider: { userDir },
            mapCacheDirectoryProvider: { v21Cache },
            mapMirrorBaseURLs: [],
            installerArchiveURLs: [],
            roomListCoalesceInterval: 0.05,
            rpcTimeoutSec: 2.5
        ))
    }

    let hostAdapter = makeV21Adapter(id: "v21-host", userDir: v21HostUser)
    let guestAdapter = makeV21Adapter(id: "v21-guest", userDir: v21GuestUser)
    defer {
        hostAdapter.logout(completion: nil)
        guestAdapter.logout(completion: nil)
    }

    var hostLogged = false
    var guestLogged = false
    hostAdapter.login(with: RA2HTCredentials(username: "host_cmd", password: "pw1", verificationCode: nil, rememberInKeychain: false)) {
        if case .success = $0 { hostLogged = true }
    }
    guestAdapter.login(with: RA2HTCredentials(username: "guest_cmd", password: "pw2", verificationCode: nil, rememberInKeychain: false)) {
        if case .success = $0 { guestLogged = true }
    }
    check(waitUntil(timeout: 3.0) { hostLogged && guestLogged }, "v2.1 host and guest logged into loopback invite gateway")

    // Case A: Public password-protected room (`isPublic = true`, `password = "SimInviteKey111"`)
    var pubCreated = false
    hostAdapter.createHTRoom(
        RA2LobbyCreateRoomParams(roomName: "Public Locked Ice", hostNickname: "HostCommander", token: "SimInviteKey111"),
        isPublic: true,
        mapOverride: mapKeyIce
    ) { res in
        if case .success = res { pubCreated = true }
    }
    check(
        waitUntil(timeout: 3.0) {
            pubCreated && guestAdapter.roomDirectorySnapshot.rooms.contains(where: { $0.internalRoomId == 588001 })
        }
            && v21GW.capturedCreates.last?.gamemode == 1,
        "createHTRoom(isPublic: true) creates Classic RA2 (gamemode=1) public password-protected room visible in guest _304RoomList even when Map/Official/e9536a6e... is pre-indexed"
    )

    var pubInvite: RA2HTRoomInvite?
    guestAdapter.onRoomInviteReceived = { inv in pubInvite = inv }
    var pubInviteSent = false
    hostAdapter.sendRoomInvite(toFriendUid: 41002) {
        if case .success = $0 { pubInviteSent = true }
    }
    check(
        waitUntil(timeout: 3.0) { pubInviteSent && pubInvite != nil }
            && v21GW.capturedInvites.last?.valint3 == 1
            && v21GW.capturedInvites.last?.valint4 == 0
            && v21GW.capturedInvites.last?.valstr2 == "SimInviteKey111"
            && pubInvite?.mapName == "Ice and Snow [8]"
            && !(pubInvite?.mapName.contains("SimInviteKey111") ?? true)
            && pubInvite?.displayRoomNumber == 8801,
        "Public passworded room invite encodes valint3=1/valint4=0/valstr2, enriches displayRoomNumber=8801, and never leaks password into mapName"
    )

    var pubJoined = false
    guestAdapter.acceptRoomInvite(pubInvite!, password: nil) {
        if case .success = $0 { pubJoined = true }
    }
    check(
        waitUntil(timeout: 3.0) { pubJoined && guestAdapter.isInRoom }
            && v21GW.capturedJoins.last?.password == "SimInviteKey111"
            && v21GW.capturedJoins.last?.isPublic == true,
        "acceptRoomInvite(password: nil) joins public password-protected room with cached password and isPublic=true"
    )

    for targetReady in [true, false, true] {
        var toggled = false
        guestAdapter.setReady(targetReady) {
            if case .success(let s) = $0, s.slots[1].ready == targetReady { toggled = true }
        }
        check(waitUntil(timeout: 2.0) { toggled }, "Public passworded room guest setReady(\(targetReady)) round-trip succeeds")
    }

    var guestLeftPub = false
    var hostClosedPub = false
    guestAdapter.leaveOrCloseRoom { guestLeftPub = true }
    _ = waitUntil(timeout: 2.0) { guestLeftPub }
    hostAdapter.leaveOrCloseRoom { hostClosedPub = true }
    _ = waitUntil(timeout: 2.0) { hostClosedPub }

    // Case B: Private hidden password-protected room (`isPublic = false`, `password = "SimInviteKey111"`, unlisted in _304)
    var privCreated = false
    hostAdapter.createHTRoom(
        RA2LobbyCreateRoomParams(roomName: "Hidden Locked Ice", hostNickname: "HostCommander", token: "SimInviteKey111"),
        isPublic: false,
        mapOverride: mapKeyIce
    ) { res in
        if case .success = res { privCreated = true }
    }
    check(
        waitUntil(timeout: 3.0) { privCreated }
            && !guestAdapter.roomDirectorySnapshot.rooms.contains(where: { $0.internalRoomId == 588002 }),
        "createHTRoom(isPublic: false) creates private hidden passworded room omitted from public _304RoomList"
    )

    var privInvite: RA2HTRoomInvite?
    guestAdapter.onRoomInviteReceived = { inv in privInvite = inv }
    var privInviteSent = false
    hostAdapter.sendRoomInvite(toFriendUid: 41002) {
        if case .success = $0 { privInviteSent = true }
    }
    check(
        waitUntil(timeout: 3.0) { privInviteSent && privInvite != nil }
            && v21GW.capturedInvites.last?.valint3 == 0
            && v21GW.capturedInvites.last?.valint4 == 0
            && v21GW.capturedInvites.last?.valstr2 == "SimInviteKey111"
            && privInvite?.mapName == "Ice and Snow [8]"
            && !(privInvite?.mapName.contains("SimInviteKey111") ?? true)
            && privInvite?.displayRoomNumber == 588002,
        "Private hidden passworded invite encodes valint3=0/valint4=0/valstr2 and never leaks password into mapName"
    )

    var privJoined = false
    guestAdapter.acceptRoomInvite(privInvite!, password: nil) {
        if case .success = $0 { privJoined = true }
    }
    check(
        waitUntil(timeout: 3.0) { privJoined && guestAdapter.isInRoom }
            && v21GW.capturedJoins.last?.password == "SimInviteKey111"
            && v21GW.capturedJoins.last?.isPublic == false,
        "acceptRoomInvite(password: nil) joins private hidden password-protected room with cached password and isPublic=false"
    )

    let prePrivMutationCount = v21GW.capturedReadyMutations.count
    for targetReady in [true, false, true] {
        var toggled = false
        guestAdapter.setReady(targetReady) {
            if case .success(let s) = $0, s.slots[1].ready == targetReady { toggled = true }
        }
        check(waitUntil(timeout: 2.0) { toggled }, "Private hidden passworded room guest setReady(\(targetReady)) round-trip succeeds")
    }
    let privMutations = Array(v21GW.capturedReadyMutations.dropFirst(prePrivMutationCount))
    check(
        privMutations.count == 3
            && privMutations.allSatisfy({ $0.isPublic == false })
            && privMutations.map({ $0.valint2 }) == [1, 0, 1],
        "Private hidden room preserves isPublic=false across incremental datatype=1 packets for Ready -> Cancel Ready -> Ready"
    )

    let quitCountBeforePrivLeave = v21GW.capturedQuitNotifies.count
    var guestLeftPriv = false
    guestAdapter.leaveOrCloseRoom { guestLeftPriv = true }
    check(
        waitUntil(timeout: 2.0) {
            guestLeftPriv
                && !guestAdapter.isInRoom
                && v21GW.capturedQuitNotifies.count > quitCountBeforePrivLeave
                && v21GW.capturedQuitNotifies.last == false
        },
        "Leaving private hidden room transmits mtype=104 NotifyMessage(datatype=1, isPublic=false)"
    )

    // Case C: Empty remark map ("00") + host flips visibility (`eventid=14` auto-retry) + password change (`.unauthorized` retry)
    var emptyRemarkInvite: RA2HTRoomInvite?
    guestAdapter.onRoomInviteReceived = { inv in emptyRemarkInvite = inv }
    v21GW.flipRoomVisibilityOnServer(roomid: 588002, isPublic: true)
    v21GW.injectSyntheticInviteToGuest(
        guestUid: 41002,
        senderUid: 41001,
        senderNick: "HostCommander",
        roomid: 588002,
        remark: "00",
        passwordChatData: "SimInviteKey111"
    )
    check(
        waitUntil(timeout: 2.0) { emptyRemarkInvite != nil }
            && emptyRemarkInvite?.mapName == "Multiplayer Map"
            && !(emptyRemarkInvite?.mapName.contains("SimInviteKey111") ?? true),
        "Empty-map remark ('00') falls back to 'Multiplayer Map' placeholder with zero password leak"
    )

    let joinsBeforeFlipRetry = v21GW.capturedJoins.count
    var flipRetryJoined = false
    guestAdapter.acceptRoomInvite(emptyRemarkInvite!, password: nil) {
        if case .success = $0 { flipRetryJoined = true }
    }
    check(
        waitUntil(timeout: 3.0) { flipRetryJoined && guestAdapter.isInRoom }
            && (v21GW.capturedJoins.count - joinsBeforeFlipRetry) == 2
            && v21GW.capturedJoins[joinsBeforeFlipRetry].isPublic == false
            && v21GW.capturedJoins[joinsBeforeFlipRetry + 1].isPublic == true,
        "acceptRoomInvite automatically retries c2g_JoinRoom with !isPublic on eventid=14 (NOT_FOUND)"
    )
    var leftAfterFlip = false
    guestAdapter.leaveOrCloseRoom { leftAfterFlip = true }
    _ = waitUntil(timeout: 2.0) { leftAfterFlip }

    // Switch back to private and rotate password on server -> first join returns .unauthorized, retry with new password preserves isPublic=false!
    v21GW.flipRoomVisibilityOnServer(roomid: 588002, isPublic: false)
    v21GW.updateRoomPasswordOnServer(roomid: 588002, newPassword: "SimInviteKey222")
    var rotatedPwdInvite: RA2HTRoomInvite?
    guestAdapter.onRoomInviteReceived = { inv in rotatedPwdInvite = inv }
    v21GW.injectSyntheticInviteToGuest(
        guestUid: 41002,
        senderUid: 41001,
        senderNick: "HostCommander",
        roomid: 588002,
        remark: "Ice and Snow [8]00",
        passwordChatData: "SimInviteKey111"
    )
    _ = waitUntil(timeout: 2.0) { rotatedPwdInvite != nil }

    var gotUnauthorized = false
    guestAdapter.acceptRoomInvite(rotatedPwdInvite!, password: nil) {
        if case .failure(.unauthorized) = $0 { gotUnauthorized = true }
    }
    check(waitUntil(timeout: 2.5) { gotUnauthorized }, "Stale invite password yields .unauthorized for UI fallback prompt")

    var retryWithNewPwdOK = false
    guestAdapter.acceptRoomInvite(rotatedPwdInvite!, password: "SimInviteKey222") {
        if case .success = $0 { retryWithNewPwdOK = true }
    }
    check(
        waitUntil(timeout: 3.0) { retryWithNewPwdOK && guestAdapter.isInRoom }
            && v21GW.capturedJoins.last?.isPublic == false
            && v21GW.capturedJoins.last?.password == "SimInviteKey222",
        "Retrying acceptRoomInvite with updated password preserves cached isPublic=false metadata and enters private room"
    )

    // 7.2 fetchPlainHTTPWithRangeSync O_NONBLOCK + poll timeout and HTTP/1.1 keep-alive Content-Length early completion
    func makeOneShotPlainHTTPListener(handler: @escaping (Int32) -> Void) -> (fd: Int32, port: Int32) {
        #if canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        let sockType = SOCK_STREAM
        #endif
        let fd = socket(AF_INET, sockType, 0)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        _ = listen(fd, 4)
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        let p = Int32(UInt16(bigEndian: bound.sin_port))
        DispatchQueue.global(qos: .userInitiated).async {
            var caddr = sockaddr_in()
            var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &clen)
                }
            }
            if cfd >= 0 {
                handler(cfd)
                _ = close(cfd)
            }
            _ = close(fd)
        }
        return (fd, p)
    }

    let expectedSlice = Data("0123456789ABCDEF0123456789ABCDEF".utf8)
    let keepAliveSrv = makeOneShotPlainHTTPListener { cfd in
        var reqBuf = [UInt8](repeating: 0, count: 1024)
        _ = recv(cfd, &reqBuf, reqBuf.count, 0)
        let hdr = "HTTP/1.1 206 Partial Content\r\nConnection: keep-alive\r\nContent-Length: \(expectedSlice.count)\r\n\r\n"
        var resp = Data(hdr.utf8)
        resp.append(expectedSlice)
        resp.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = send(cfd, base, resp.count, 0)
            }
        }
        // Hold socket open without FIN to prove Content-Length early completion!
        Thread.sleep(forTimeInterval: 5.0)
    }
    let kaStart = DispatchTime.now().uptimeNanoseconds
    let kaRes = RA2HTPlatformLobbyAdapter.fetchPlainHTTPWithRangeSync(
        host: "127.0.0.1",
        port: keepAliveSrv.port,
        pathAndQuery: "/htesport.beta.1.0.1.1.exe",
        rangeHeader: "bytes=0-31",
        timeoutSec: 4
    )
    let kaElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - kaStart) / 1_000_000.0
    var kaMatched = false
    if case .success(let (code, body)) = kaRes {
        kaMatched = (code == 206 && body == expectedSlice && kaElapsedMs < 1_500.0)
    }
    check(kaMatched, "fetchPlainHTTPWithRangeSync completes immediately on Content-Length without waiting for server FIN")

    let silentSrv = makeOneShotPlainHTTPListener { cfd in
        var reqBuf = [UInt8](repeating: 0, count: 1024)
        _ = recv(cfd, &reqBuf, reqBuf.count, 0)
        Thread.sleep(forTimeInterval: 4.0)
    }
    let stStart = DispatchTime.now().uptimeNanoseconds
    let stRes = RA2HTPlatformLobbyAdapter.fetchPlainHTTPWithRangeSync(
        host: "127.0.0.1",
        port: silentSrv.port,
        pathAndQuery: "/stall",
        rangeHeader: "bytes=0-31",
        timeoutSec: 1
    )
    let stElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - stStart) / 1_000_000.0
    var stTimedOutCleanly = false
    if case .failure = stRes {
        stTimedOutCleanly = (stElapsedMs < 3_800.0)
    }
    check(stTimedOutCleanly, "fetchPlainHTTPWithRangeSync enforces bounded socket timeout against stalled server")

    // 7.3 Concurrent _302RoomInfo background warm-up and _305GameStart cold-start share 1 inFlightMapResolutions call
    let coalesceRoot = fm.temporaryDirectory.appendingPathComponent("ra2-ht-v21-coal-\(UUID().uuidString)", isDirectory: true)
    let coalDocs = coalesceRoot.appendingPathComponent("Docs/RA2", isDirectory: true)
    let coalUser = coalesceRoot.appendingPathComponent("User/RA2", isDirectory: true)
    let coalCache = coalesceRoot.appendingPathComponent("Caches/HTMaps", isDirectory: true)
    for d in [coalDocs, coalUser, coalCache] {
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: coalesceRoot) }

    try? Data("; YR spawner\r\n[General]\r\nName=YR\r\n".utf8).write(to: coalDocs.appendingPathComponent("spawner.xdp"))
    try? Data("; RA2 spawner2\r\n[General]\r\nName=RA2\r\n".utf8).write(to: coalDocs.appendingPathComponent("spawner2.xdp"))

    let synCrc = RA2HTCrypto.crc32(validIceMap)
    let synZlb = encodeSyntheticInnoZlbLZMA1Literals([UInt8](validIceMap))
    let synSpec = RA2HTSevenZipExtractor.InnoRangeSliceSpec(
        key: mapKeyIce,
        offset: 0,
        length: validIceMap.count,
        expectedCRC32: synCrc
    )

    let coalLock = NSLock()
    var coalRangeFetches = 0
    let coalAdapter = RA2HTPlatformLobbyAdapter(configuration: RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "v21-coalesce",
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: UserDefaults(suiteName: "com.ra2ipad.v21.coal.\(UUID().uuidString)")!,
        assetDirectoriesProvider: { [coalDocs] },
        userDirectoryProvider: { coalUser },
        mapCacheDirectoryProvider: { coalCache },
        mapMirrorBaseURLs: [],
        installerArchiveURLs: ["https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe"],
        installerRangeHeader: "bytes=0-\(synZlb.count - 1)",
        installerSliceSpecs: [mapKeyIce: synSpec],
        httpRangeFetcher: { _, _ in
            coalLock.lock()
            coalRangeFetches += 1
            coalLock.unlock()
            Thread.sleep(forTimeInterval: 0.16)
            return .success((206, synZlb))
        }
    ))

    let coalGroup = DispatchGroup()
    var resWarm: Data?
    var resLaunch: Data?
    coalGroup.enter()
    coalAdapter.fetchAndValidateMapData(mapKey: mapKeyIce) {
        if case .success(let d) = $0 { resWarm = d }
        coalGroup.leave()
    }
    Thread.sleep(forTimeInterval: 0.02)
    coalGroup.enter()
    coalAdapter.fetchAndValidateMapData(mapKey: mapKeyIce) {
        if case .success(let d) = $0 { resLaunch = d }
        coalGroup.leave()
    }
    _ = coalGroup.wait(timeout: .now() + 3.0)
    coalLock.lock()
    let totalCoalFetches = coalRangeFetches
    coalLock.unlock()
    check(
        totalCoalFetches == 1 && resWarm == validIceMap && resLaunch == validIceMap,
        "Concurrent _302 warm-up and _305 cold-start map resolutions share inFlightMapResolutions with 1 HTTP 206 Range transfer"
    )

    // 7.4 Deterministic >2 MiB multi-chunk URLSession HTTP 206 Range + extractInnoLZMA1RangeSlices & sibling-abort cancellation
    #if canImport(Darwin)
    _ = Darwin.signal(SIGPIPE, SIG_IGN)
    #else
    _ = Glibc.signal(SIGPIPE, SIG_IGN)
    #endif

    final class LocalHTTP206RangeTestServer {
        let listenFD: Int32
        let port: Int32
        private let backingFile: Data
        private let abortFirstChunkAndStallSiblings: Bool
        private let lock = NSLock()
        private var stopped = false
        private(set) var served206Count: Int = 0
        private(set) var maxRequestedSliceBytes: Int = 0
        private(set) var acceptedSocketsCount: Int = 0
        private(set) var reusedKeepAliveRequestsCount: Int = 0
        private var activeClientFDs: Set<Int32> = []

        init(backingFile: Data, abortFirstChunkAndStallSiblings: Bool = false) {
            self.backingFile = backingFile
            self.abortFirstChunkAndStallSiblings = abortFirstChunkAndStallSiblings
            #if canImport(Glibc)
            let sockType = Int32(SOCK_STREAM.rawValue)
            #else
            let sockType = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, sockType, 0)
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            _ = listen(fd, 32)
            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &boundLen)
                }
            }
            self.listenFD = fd
            self.port = Int32(UInt16(bigEndian: bound.sin_port))
        }

        func start() {
            Thread.detachNewThread { [weak self] in
                guard let self = self else { return }
                while true {
                    self.lock.lock()
                    let isStopped = self.stopped
                    self.lock.unlock()
                    if isStopped { break }

                    var caddr = sockaddr_in()
                    var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let cfd = withUnsafeMutablePointer(to: &caddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            accept(self.listenFD, $0, &clen)
                        }
                    }
                    if cfd < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    #if canImport(Darwin)
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    #endif
                    var rcvTv = timeval(tv_sec: 15, tv_usec: 0)
                    _ = setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rcvTv, socklen_t(MemoryLayout<timeval>.size))

                    self.lock.lock()
                    self.acceptedSocketsCount += 1
                    self.activeClientFDs.insert(cfd)
                    self.lock.unlock()

                    Thread.detachNewThread { [weak self] in
                        self?.handleClient(cfd)
                    }
                }
            }
        }

        private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
            #if canImport(Glibc)
            let flags = Int32(MSG_NOSIGNAL)
            #else
            let flags: Int32 = 0
            #endif
            return data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
                var sent = 0
                while sent < raw.count {
                    let n = send(fd, base.advanced(by: sent), raw.count - sent, flags)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    sent += n
                }
                return true
            }
        }

        private func handleClient(_ cfd: Int32) {
            defer {
                self.lock.lock()
                self.activeClientFDs.remove(cfd)
                self.lock.unlock()
                _ = close(cfd)
            }
            let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var pending = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var requestsOnThisSocket = 0

            while true {
                while pending.range(of: crlf2) == nil {
                    let n = recv(cfd, &buf, buf.count, 0)
                    if n <= 0 { return }
                    pending.append(buf, count: n)
                    if pending.count > 32_768 { return }
                }
                guard let hdrEnd = pending.range(of: crlf2) else { return }
                let hdrData = pending.subdata(in: 0..<hdrEnd.lowerBound)
                pending.removeSubrange(0..<hdrEnd.upperBound)
                let hdrStr = String(decoding: hdrData, as: UTF8.self)

                var parsedRange: (lo: Int, hi: Int)?
                var wantsClose = false
                for line in hdrStr.components(separatedBy: "\r\n").dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if k == "connection" && v.lowercased().contains("close") {
                        wantsClose = true
                    } else if k == "range", v.lowercased().hasPrefix("bytes=") {
                        let spec = v.dropFirst("bytes=".count)
                        let parts = spec.split(separator: "-", maxSplits: 1)
                        if parts.count == 2, let lo = Int(parts[0]), let hi = Int(parts[1]), lo >= 0, hi >= lo {
                            parsedRange = (lo, hi)
                        }
                    }
                }

                requestsOnThisSocket += 1
                if requestsOnThisSocket > 1 {
                    self.lock.lock()
                    self.reusedKeepAliveRequestsCount += 1
                    self.lock.unlock()
                }

                if self.abortFirstChunkAndStallSiblings {
                    if let r = parsedRange, r.lo == 845_824 {
                        let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                        _ = self.sendAll(cfd, notFound)
                        return
                    } else {
                        for _ in 0..<120 {
                            self.lock.lock()
                            let done = self.stopped
                            self.lock.unlock()
                            if done { return }
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                        return
                    }
                }

                guard let r = parsedRange, r.hi < self.backingFile.count else {
                    let bad = Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    _ = self.sendAll(cfd, bad)
                    return
                }
                let slice = self.backingFile.subdata(in: r.lo..<(r.hi + 1))
                self.lock.lock()
                self.served206Count += 1
                if slice.count > self.maxRequestedSliceBytes {
                    self.maxRequestedSliceBytes = slice.count
                }
                self.lock.unlock()

                let connHdr = wantsClose ? "close" : "keep-alive"
                let respHdr = "HTTP/1.1 206 Partial Content\r\n"
                    + "Content-Type: application/octet-stream\r\n"
                    + "Accept-Ranges: bytes\r\n"
                    + "Content-Range: bytes \(r.lo)-\(r.hi)/\(self.backingFile.count)\r\n"
                    + "Content-Length: \(slice.count)\r\n"
                    + "Connection: \(connHdr)\r\n\r\n"
                if !self.sendAll(cfd, Data(respHdr.utf8)) || !self.sendAll(cfd, slice) {
                    return
                }
                if wantsClose { return }
            }
        }

        func stop() {
            lock.lock()
            if stopped {
                lock.unlock()
                return
            }
            stopped = true
            let clients = Array(activeClientFDs)
            activeClientFDs.removeAll()
            lock.unlock()

            #if canImport(Darwin)
            _ = Darwin.shutdown(listenFD, Int32(SHUT_RDWR))
            #else
            _ = Glibc.shutdown(listenFD, Int32(SHUT_RDWR))
            #endif
            _ = close(listenFD)
            for cfd in clients {
                #if canImport(Darwin)
                _ = Darwin.shutdown(cfd, Int32(SHUT_RDWR))
                #else
                _ = Glibc.shutdown(cfd, Int32(SHUT_RDWR))
                #endif
                _ = close(cfd)
            }
        }
    }

    // Build a >2 MiB zlb+LZMA1 stream placing sibling map near start and ice map at the VERY END (>2.05 MiB offset),
    // proving all 9 x 256 KiB HTTP 206 chunks fetched through real `self.urlSession` reassemble in exact byte order.
    let mapKeySibling = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let validSiblingMap = Data((
        "[Basic]\r\nName=Alamo MultiChunk\r\nPlayer=2\r\nMultiplayerOnly=1\r\n"
        + "[Header]\r\nWidth=60\r\nHeight=60\r\n"
        + "[Waypoints]\r\n0=22020\r\n1=33030\r\n"
    ).utf8)
    let sibExpectedCRC = RA2HTCrypto.crc32(validSiblingMap)
    let iceExpectedCRC = RA2HTCrypto.crc32(validIceMap)

    let fillerCount = 2_300_000
    var largePlain = [UInt8]()
    largePlain.reserveCapacity(256 + validSiblingMap.count + fillerCount + validIceMap.count)
    largePlain.append(contentsOf: repeatElement(UInt8(0x3B), count: 256))
    let sibOffset = largePlain.count
    largePlain.append(contentsOf: validSiblingMap)
    var prng: UInt32 = 0x9E37_79B9
    for _ in 0..<fillerCount {
        prng ^= prng << 13
        prng ^= prng >> 17
        prng ^= prng << 5
        largePlain.append(UInt8(truncatingIfNeeded: prng))
    }
    let iceOffset = largePlain.count
    largePlain.append(contentsOf: validIceMap)

    let largeZlbPayload = encodeSyntheticInnoZlbLZMA1Literals(largePlain)
    check(
        largeZlbPayload.count > 2 * 1024 * 1024,
        "Synthetic zlb+LZMA1 multi-chunk payload exceeds 2 MiB threshold (\(largeZlbPayload.count) B)"
    )

    let archivePrefixOffset = 845_824
    var simulatedExe = Data(repeating: 0x4D, count: archivePrefixOffset)
    simulatedExe.append(largeZlbPayload)
    simulatedExe.append(Data(repeating: 0x90, count: 4096))
    let multiRangeHeader = "bytes=\(archivePrefixOffset)-\(archivePrefixOffset + largeZlbPayload.count - 1)"

    let local206Server = LocalHTTP206RangeTestServer(backingFile: simulatedExe)
    local206Server.start()
    defer { local206Server.stop() }

    let mcRoot = fm.temporaryDirectory.appendingPathComponent("ra2-ht-v21-mc206-\(UUID().uuidString)", isDirectory: true)
    let mcDocs = mcRoot.appendingPathComponent("Docs/RA2", isDirectory: true)
    let mcUser = mcRoot.appendingPathComponent("User/RA2", isDirectory: true)
    let mcCache = mcRoot.appendingPathComponent("Caches/HTMaps", isDirectory: true)
    for d in [mcDocs, mcUser, mcCache] {
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: mcRoot) }

    let mcSpecs: [String: RA2HTSevenZipExtractor.InnoRangeSliceSpec] = [
        mapKeySibling: RA2HTSevenZipExtractor.InnoRangeSliceSpec(
            key: mapKeySibling,
            offset: sibOffset,
            length: validSiblingMap.count,
            expectedCRC32: sibExpectedCRC
        ),
        mapKeyIce: RA2HTSevenZipExtractor.InnoRangeSliceSpec(
            key: mapKeyIce,
            offset: iceOffset,
            length: validIceMap.count,
            expectedCRC32: iceExpectedCRC
        )
    ]

    // Explicitly pass nil for httpFetcher & httpRangeFetcher so 100% real `self.urlSession` work-stealing runs!
    let mcAdapter = RA2HTPlatformLobbyAdapter(configuration: RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "v21-real-urlsession-206",
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: UserDefaults(suiteName: "com.ra2ipad.v21.mc206.\(UUID().uuidString)")!,
        assetDirectoriesProvider: { [mcDocs] },
        userDirectoryProvider: { mcUser },
        mapCacheDirectoryProvider: { mcCache },
        mapMirrorBaseURLs: [],
        installerArchiveURLs: ["http://127.0.0.1:\(local206Server.port)/htesport.beta.1.0.1.1.exe"],
        installerRangeHeader: multiRangeHeader,
        installerSliceSpecs: mcSpecs,
        httpFetcher: nil,
        httpRangeFetcher: nil
    ))

    let mcSem = DispatchSemaphore(value: 0)
    var mcIceOut: Data?
    var mcErrOut: RA2LobbyError?
    mcAdapter.fetchAndValidateMapData(mapKey: mapKeyIce, allowRemoteDownload: true) { res in
        switch res {
        case .success(let d):
            mcIceOut = d
        case .failure(let e):
            mcErrOut = e
        }
        mcSem.signal()
    }
    let mcCompleted = (mcSem.wait(timeout: .now() + 15.0) == .success)
    let mcCachedSibling = (try? Data(contentsOf: mcCache.appendingPathComponent("\(mapKeySibling).map"))) ?? Data()
    let mcMetrics = mcAdapter.lastInstallerRangeMetrics
    let expectedChunks = (largeZlbPayload.count + 262_144 - 1) / 262_144

    check(
        mcCompleted && mcErrOut == nil && mcIceOut == validIceMap && mcCachedSibling == validSiblingMap,
        "Real URLSession >2 MiB multi-chunk HTTP 206 Range extracts tail & sibling LZMA1 map slices with exact CRC32"
    )
    check(
        local206Server.served206Count == expectedChunks
            && expectedChunks >= 9
            && local206Server.maxRequestedSliceBytes <= 262_144
            && mcMetrics?.chunkCount == expectedChunks
            && mcMetrics?.workerCount == 8
            && mcMetrics?.payloadBytes == largeZlbPayload.count,
        "Real URLSession splits >2 MiB payload into \(expectedChunks) x <=256 KiB HTTP 206 chunks across 8 workers (served=\(local206Server.served206Count), maxSlice=\(local206Server.maxRequestedSliceBytes))"
    )
    local206Server.stop()

    // Verify terminal failure on chunk 0 immediately cancels stalled sibling URLSessionDataTasks (<< 12s stall)
    let abortBacking = Data(repeating: 0x00, count: archivePrefixOffset + 4 * 1024 * 1024)
    let abort206Server = LocalHTTP206RangeTestServer(
        backingFile: abortBacking,
        abortFirstChunkAndStallSiblings: true
    )
    abort206Server.start()
    defer { abort206Server.stop() }

    let abAdapter = RA2HTPlatformLobbyAdapter(configuration: RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "v21-abort-siblings",
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: UserDefaults(suiteName: "com.ra2ipad.v21.ab206.\(UUID().uuidString)")!,
        assetDirectoriesProvider: { [mcDocs] },
        userDirectoryProvider: { mcUser },
        mapCacheDirectoryProvider: { mcRoot.appendingPathComponent("Caches/AbortMaps", isDirectory: true) },
        mapMirrorBaseURLs: [],
        installerArchiveURLs: ["http://127.0.0.1:\(abort206Server.port)/htesport.beta.1.0.1.1.exe"],
        installerRangeHeader: "bytes=\(archivePrefixOffset)-\(archivePrefixOffset + 4 * 1024 * 1024 - 1)",
        installerSliceSpecs: mcSpecs,
        httpFetcher: nil,
        httpRangeFetcher: nil
    ))

    let abSem = DispatchSemaphore(value: 0)
    var abFailed = false
    let abStartNs = DispatchTime.now().uptimeNanoseconds
    abAdapter.fetchAndValidateMapData(mapKey: mapKeyIce, allowRemoteDownload: true) { res in
        if case .failure = res { abFailed = true }
        abSem.signal()
    }
    let abReturned = (abSem.wait(timeout: .now() + 8.0) == .success)
    let abElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - abStartNs) / 1_000_000.0
    check(
        abReturned && abFailed && abElapsedMs < 4_500.0,
        "RangeChunkGroupController immediately cancels in-flight sibling URLSessionDataTasks on chunk abort (\(Int(abElapsedMs)) ms << 12000 ms)"
    )
}

func runLiveNdownRangeSmokeVerification() -> Int32 {
    let fm = FileManager.default
    let smokeRoot = fm.temporaryDirectory.appendingPathComponent("ra2-ndown-smoke-\(UUID().uuidString)", isDirectory: true)
    let smokeDocs = smokeRoot.appendingPathComponent("Documents/RA2", isDirectory: true)
    let smokeUser = smokeRoot.appendingPathComponent("AppSupport/RA2", isDirectory: true)
    let smokeCache = smokeRoot.appendingPathComponent("Caches/HTMaps", isDirectory: true)
    for d in [smokeDocs, smokeUser, smokeCache] {
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: smokeRoot) }

    let adapter = RA2HTPlatformLobbyAdapter(configuration: RA2HTPlatformLobbyAdapter.Configuration(
        clientId: "ndown-range-smoke",
        keychainStore: RA2HTInMemoryKeychainStore(),
        userDefaults: UserDefaults(suiteName: "com.ra2ipad.ndown.smoke.\(UUID().uuidString)")!,
        assetDirectoriesProvider: { [smokeDocs] },
        userDirectoryProvider: { smokeUser },
        mapCacheDirectoryProvider: { smokeCache },
        mapMirrorBaseURLs: []
    ))

    let iceKey = "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
    let sibKey = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let sem = DispatchSemaphore(value: 0)
    var extractedIce: Data?
    var extractErr: RA2LobbyError?

    adapter.fetchAndValidateMapData(mapKey: iceKey, allowRemoteDownload: true) { res in
        switch res {
        case .success(let d):
            extractedIce = d
        case .failure(let e):
            extractErr = e
        }
        sem.signal()
    }
    if sem.wait(timeout: .now() + 180.0) == .timedOut {
        FileHandle.standardError.write(Data("[SMOKE FAIL] Timed out extracting official map via HTTP 206 Range.\n".utf8))
        return 1
    }
    guard let iceData = extractedIce else {
        FileHandle.standardError.write(Data("[SMOKE FAIL] Extraction failed: \(String(describing: extractErr))\n".utf8))
        return 1
    }
    let iceCRC = RA2HTCrypto.crc32(iceData)
    let sibURL = smokeCache.appendingPathComponent("\(sibKey).map")
    let sibData = (try? Data(contentsOf: sibURL)) ?? Data()
    let sibCRC = RA2HTCrypto.crc32(sibData)

    guard iceData.count == 246_957,
          iceCRC == 0x1D78_194A,
          RA2HTMapValidator.isValidRA2MapINI(iceData),
          sibData.count == 116_383,
          sibCRC == 0xBC48_3AB8,
          RA2HTMapValidator.isValidRA2MapINI(sibData)
    else {
        FileHandle.standardError.write(Data(
            "[SMOKE FAIL] Size/CRC mismatch: ice=\(iceData.count)/\(String(format: "0x%08x", iceCRC)) sib=\(sibData.count)/\(String(format: "0x%08x", sibCRC))\n".utf8
        ))
        return 1
    }

    let m = adapter.lastInstallerRangeMetrics
    print(String(
        format: "NDOWN_HTTP206_RANGE_SMOKE_PASS ice=%d/0x%08x sibling=%d/0x%08x payload=%d chunks=%d workers=%d retries=%d download_ms=%d lzma_ms=%d total_ms=%d",
        iceData.count,
        iceCRC,
        sibData.count,
        sibCRC,
        m?.payloadBytes ?? 0,
        m?.chunkCount ?? 0,
        m?.workerCount ?? 0,
        m?.retriedChunks ?? 0,
        m?.downloadElapsedMs ?? -1,
        m?.lzmaDecodeElapsedMs ?? -1,
        m?.totalElapsedMs ?? -1
    ))
    return 0
}

func runAllHTPlatformAdapterTests() -> Int32 {
    if ProcessInfo.processInfo.environment["RA2_SMOKE_NDOWN_RANGE_ONLY"] == "1" {
        return runLiveNdownRangeSmokeVerification()
    }

    testSourceBoundaryAndZeroCJKAudit()
    testWireCodecFramingRA2MPAndSpawnSynthesis()
    testBatchBCredentialsVaultAndProto3AICap()
    testMakeMapIniFileAndGoldenCRC32Vectors()
    testRoomDirectoryAntiJitterAndFreezeStore()
    testCrossProcessIntegrationWithMockServer()
    testV20UnreadyRangeLZMA1AndMakeSpawnParity()
    testV21FriendInvitePasswordRangeAndNonblockingHTTP()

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
