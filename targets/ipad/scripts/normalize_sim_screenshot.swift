#!/usr/bin/env swift
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Normalizes a raw `xcrun simctl io <udid> screenshot` PNG into an upright,
/// Landscape (`width > height`, EXIF orientation = 1) PNG and outputs JSON
/// image quality + Vision OCR diagnostics for automated E2E verification.

struct MetricsOutput: Encodable {
    let width: Int
    let height: Int
    let rawWidth: Int
    let rawHeight: Int
    let rawExifOrientation: UInt32
    let appliedRotation: String
    let nonblackRatio: Double
    let meanLuma: Double
    let stdLuma: Double
    let ocrWordCount: Int
    let ocrKeywordScore: Int
    let ocrSamples: [String]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("[normalize_sim_screenshot] ERROR: \(message)\n".utf8))
    exit(1)
}

var inputPath = ""
var outputPath = ""
var refPath = ""
var orientationHint = ""

var idx = 1
let args = CommandLine.arguments
while idx < args.count {
    switch args[idx] {
    case "--input":
        idx += 1
        if idx < args.count { inputPath = args[idx] }
    case "--output":
        idx += 1
        if idx < args.count { outputPath = args[idx] }
    case "--ref":
        idx += 1
        if idx < args.count { refPath = args[idx] }
    case "--orientation":
        idx += 1
        if idx < args.count { orientationHint = args[idx] }
    default:
        break
    }
    idx += 1
}

if inputPath.isEmpty || outputPath.isEmpty {
    fail("Usage: normalize_sim_screenshot.swift --input <raw.png> --output <final.png> [--ref <window_thumb.png>]")
}

let inURL = URL(fileURLWithPath: inputPath)
guard let src = CGImageSourceCreateWithURL(inURL as CFURL, nil),
      let rawCG = CGImageSourceCreateImageAtIndex(src, 0, nil)
else {
    fail("Could not load input PNG at \(inputPath)")
}

let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
let rawExif: UInt32
if let num = props[kCGImagePropertyOrientation] as? NSNumber {
    rawExif = num.uint32Value
} else if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
          let num = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber
{
    rawExif = num.uint32Value
} else {
    rawExif = 1
}

let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func renderOriented(_ cg: CGImage, exifOrientation: Int32) -> CGImage {
    if exifOrientation == 1 { return cg }
    let ci = CIImage(cgImage: cg).oriented(forExifOrientation: exifOrientation)
    guard let out = ciContext.createCGImage(ci, from: ci.extent) else {
        return cg
    }
    return out
}

struct OCRResult {
    let horizontalCount: Int
    let keywordScore: Int
    let samples: [String]
}

let expectedKeywords: Set<String> = [
    "hostpad", "guestpad", "arena", "lan", "lobby", "room", "discovered",
    "create", "refresh", "join", "address", "waiting", "select", "map",
    "search", "standard", "team", "game", "players", "match", "settings",
    "ready", "unready", "start", "leave", "close", "copy", "human",
    "hal", "rgb565", "fps", "cpu", "mem", "atk", "move", "stop", "guard", "ally",
    "htplatform", "protocol", "bridge", "account", "sign", "username", "password",
    "keychain", "server", "gateways", "latency", "probe", "relay", "friends",
    "invites", "online", "offline", "unread", "private", "messages", "send",
    "filters", "partition", "category", "variant", "paused", "invite"
]

func scoreOCRLine(_ text: String) -> Int {
    var score = 0
    let lowered = text.lowercased()
    let tokens = lowered.split { !$0.isLetter && !$0.isNumber }
    for tok in tokens {
        let s = String(tok)
        if expectedKeywords.contains(s) {
            score += 20
        } else if s.count >= 4 && s.allSatisfy({ $0.isASCII && $0.isLetter }) {
            score += 2
        }
    }
    // Upside-down Latin text often OCRs 'i'/'l'/'t'/'c' into mid-word '!' or '?' (e.g. "6u!MS", "e6p!J8").
    let chars = Array(text)
    if chars.count >= 3 {
        for i in 1..<(chars.count - 1) {
            if (chars[i] == "!" || chars[i] == "?") && (chars[i - 1].isLetter || chars[i + 1].isLetter) {
                score -= 6
            }
        }
    }
    return score
}

func runFastOCR(_ cg: CGImage) -> OCRResult {
    var count = 0
    var kwScore = 0
    var samples: [String] = []
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .fast
    req.usesLanguageCorrection = false
    req.recognitionLanguages = ["en-US"]

    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
    do {
        try handler.perform([req])
        for obs in (req.results ?? []) {
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.35 else {
                continue
            }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { continue }
            let box = obs.boundingBox
            if box.width >= box.height * 0.8 {
                count += 1
                kwScore += scoreOCRLine(text)
                if samples.count < 14 {
                    samples.append(text)
                }
            }
        }
    } catch {
        // Vision unavailable or failed; return 0 and rely on reference thumbnail comparison.
    }
    return OCRResult(horizontalCount: count, keywordScore: kwScore, samples: samples)
}

func sampleRGB(_ cg: CGImage, width: Int, height: Int) -> [UInt8] {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    pixels.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress,
              let ctx = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo
              )
        else {
            return
        }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return pixels
}

func l1Distance(_ a: [UInt8], _ b: [UInt8]) -> Double {
    let n = min(a.count, b.count)
    guard n >= 4 else { return Double.greatestFiniteMagnitude }
    var sum: Double = 0
    var idx = 0
    while idx + 2 < n {
        sum += abs(Double(a[idx]) - Double(b[idx]))
        sum += abs(Double(a[idx + 1]) - Double(b[idx + 1]))
        sum += abs(Double(a[idx + 2]) - Double(b[idx + 2]))
        idx += 4
    }
    return sum / Double(n / 4 * 3)
}

var workingCG = rawCG
var appliedRotation = "none"

if rawExif != 1 {
    workingCG = renderOriented(rawCG, exifOrientation: Int32(rawExif))
    appliedRotation = "exif_\(rawExif)"
}

if workingCG.width < workingCG.height {
    // Portrait simulator framebuffer without EXIF tag: test 90 CW (exif 6) vs 90 CCW (exif 8).
    let candCW = renderOriented(workingCG, exifOrientation: 6)
    let candCCW = renderOriented(workingCG, exifOrientation: 8)

    let ocrCW = runFastOCR(candCW)
    let ocrCCW = runFastOCR(candCCW)

    var refCG: CGImage?
    if !refPath.isEmpty,
       let rSrc = CGImageSourceCreateWithURL(URL(fileURLWithPath: refPath) as CFURL, nil)
    {
        refCG = CGImageSourceCreateImageAtIndex(rSrc, 0, nil)
    }

    let kwDiff = ocrCCW.keywordScore - ocrCW.keywordScore
    if abs(kwDiff) >= 10 {
        if kwDiff > 0 {
            workingCG = candCCW
            appliedRotation = "rot90_ccw_kw"
        } else {
            workingCG = candCW
            appliedRotation = "rot90_cw_kw"
        }
    } else if let ref = refCG, ref.width > ref.height {
        let sw = 160
        let sh = 112
        let refBuf = sampleRGB(ref, width: sw, height: sh)
        let cwBuf = sampleRGB(candCW, width: sw, height: sh)
        let ccwBuf = sampleRGB(candCCW, width: sw, height: sh)
        let dCW = l1Distance(cwBuf, refBuf)
        let dCCW = l1Distance(ccwBuf, refBuf)
        if abs(dCW - dCCW) >= 1.0 {
            if dCW < dCCW {
                workingCG = candCW
                appliedRotation = "rot90_cw_ref"
            } else {
                workingCG = candCCW
                appliedRotation = "rot90_ccw_ref"
            }
        } else if orientationHint == "landscapeLeft" {
            workingCG = candCW
            appliedRotation = "rot90_cw_hint"
        } else {
            workingCG = candCCW
            appliedRotation = "rot90_ccw_hint"
        }
    } else if orientationHint == "landscapeLeft" {
        workingCG = candCW
        appliedRotation = "rot90_cw_hint"
    } else if orientationHint == "landscapeRight" {
        workingCG = candCCW
        appliedRotation = "rot90_ccw_hint"
    } else {
        // Default iPad LandscapeRight inside Portrait display rotates 90 CCW to upright.
        let chooseCW = ocrCW.keywordScore > ocrCCW.keywordScore
        workingCG = chooseCW ? candCW : candCCW
        appliedRotation = chooseCW ? "rot90_cw_default" : "rot90_ccw_default"
    }
}

let finalOCR = runFastOCR(workingCG)

// Compute image quality metrics on a 320x224 grid
let gridW = 320
let gridH = 224
let buf = sampleRGB(workingCG, width: gridW, height: gridH)
let totalPx = gridW * gridH
var nonblack = 0
var sumLuma = 0.0
var sumLumaSq = 0.0

for p in 0..<totalPx {
    let base = p * 4
    let r = Double(buf[base])
    let g = Double(buf[base + 1])
    let b = Double(buf[base + 2])
    if r > 16.0 || g > 16.0 || b > 16.0 {
        nonblack += 1
    }
    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
    sumLuma += luma
    sumLumaSq += luma * luma
}

let meanLuma = sumLuma / Double(max(1, totalPx))
let variance = max(0.0, (sumLumaSq / Double(max(1, totalPx))) - (meanLuma * meanLuma))
let stdLuma = sqrt(variance)
let nonblackRatio = Double(nonblack) / Double(max(1, totalPx))

let outURL = URL(fileURLWithPath: outputPath)
try? FileManager.default.createDirectory(
    at: outURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
guard let dest = CGImageDestinationCreateWithURL(
    outURL as CFURL,
    UTType.png.identifier as CFString,
    1,
    nil
) else {
    fail("Could not create PNG destination at \(outputPath)")
}
let outProps: [CFString: Any] = [
    kCGImagePropertyOrientation: 1
]
CGImageDestinationAddImage(dest, workingCG, outProps as CFDictionary)
guard CGImageDestinationFinalize(dest) else {
    fail("Failed to finalize PNG write at \(outputPath)")
}

let metrics = MetricsOutput(
    width: workingCG.width,
    height: workingCG.height,
    rawWidth: rawCG.width,
    rawHeight: rawCG.height,
    rawExifOrientation: rawExif,
    appliedRotation: appliedRotation,
    nonblackRatio: (nonblackRatio * 10000.0).rounded() / 10000.0,
    meanLuma: (meanLuma * 100.0).rounded() / 100.0,
    stdLuma: (stdLuma * 100.0).rounded() / 100.0,
    ocrWordCount: finalOCR.horizontalCount,
    ocrKeywordScore: finalOCR.keywordScore,
    ocrSamples: finalOCR.samples
)
let jsonData = try! JSONEncoder().encode(metrics)
print(String(decoding: jsonData, as: UTF8.self))
