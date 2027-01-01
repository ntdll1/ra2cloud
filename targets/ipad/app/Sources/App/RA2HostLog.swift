import Foundation
import UIKit

/// Host diagnostics, visible in the Files app next to the RA2 folder:
/// - Documents/ra2_host.log: host stages, timestamps, ra2_aot_run return code, heartbeat.
/// - Documents/ra2_runtime.log: stderr/stdout (runtime RA2_LOG output: [HALT], [VIDEO] ...).
/// - RA2_LOG defaults to "stats,video,file,thread,input,diag" unless already set.
/// - The previous session is kept as *.prev.log.
/// - A heartbeat logs frame counters, Metal draws, video size and memory every 2 s
///   for the first 2 minutes, then every 10 s.
enum RA2HostLog {
    private static var started = false
    private static let t0 = Date()
    private static var heartbeat: DispatchSourceTimer?
    private static var beats = 0
    /// Guest Unsorted::CurrentFrame (gamemd YR 1.001 layout), read via ra2_aot_peek_u32.
    static let gameFrameVA: UInt32 = 0x00A8_ED84
    private static var lastGameFrame: UInt32 = 0
    private static var lastGameFrameT: TimeInterval = 0
    /// Highest game frame seen by the heartbeat during the current match.
    static var matchLastGameFrame: UInt32 = 0

    static var documentsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
    }

    static func start() {
        guard !started else { return }
        started = true
        let fm = FileManager.default
        let root = documentsRoot
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        for name in ["ra2_host", "ra2_runtime"] {
            let cur = root.appendingPathComponent(name + ".log")
            let prev = root.appendingPathComponent(name + ".prev.log")
            if fm.fileExists(atPath: cur.path) {
                try? fm.removeItem(at: prev)
                try? fm.moveItem(at: cur, to: prev)
            }
        }
        setenv("RA2_LOG", "stats,video,file,thread,input,diag", 0)
        let runtimeLog = root.appendingPathComponent("ra2_runtime.log")
        if freopen(runtimeLog.path, "a", stderr) != nil {
            setvbuf(stderr, nil, _IONBF, 0)
            dup2(fileno(stderr), fileno(stdout))
        }
        _ = ra2_shell_host_log_open(root.appendingPathComponent("ra2_host.log").path)
        let info = Bundle.main.infoDictionary ?? [:]
        let ver = (info["CFBundleShortVersionString"] as? String ?? "?") + " (" + (info["CFBundleVersion"] as? String ?? "?") + ")"
        let dev = UIDevice.current
        var sysinfo = utsname()
        uname(&sysinfo)
        let machine = withUnsafeBytes(of: &sysinfo.machine) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        let iso = ISO8601DateFormatter().string(from: Date())
        RA2HostLog.log("==== RA2iPad session start \(iso) app=\(ver) device=\(machine) \(dev.systemName) \(dev.systemVersion) RA2_LOG=\(getenv("RA2_LOG").map { String(cString: $0) } ?? "")")
        RA2HostLog.log("physical memory=\(ProcessInfo.processInfo.physicalMemory / 1_048_576) MB")
        startHeartbeat()
    }

    static func log(_ message: String) {
        let t = Date().timeIntervalSince(t0)
        let thread = Thread.isMainThread ? "main" : (Thread.current.name?.isEmpty == false ? Thread.current.name! : "bg")
        let line = String(format: "[HOST %8.3f %@] ", t, thread) + message + "\n"
        line.withCString { ra2_shell_log_line($0) }
    }

    /// Lists a directory (one level, plus one nested level) with sizes.
    /// Marks a phase in both logs so the two files can be lined up.
    static func mark(_ message: String) {
        log(message)
        let t = Date().timeIntervalSince(t0)
        let line = String(format: "[HOST %8.3f] ", t) + message + "\n"
        fputs(line, stderr)
    }

    static func aotResultName(_ rc: Int32) -> String {
        switch rc {
        case 0: return "OK"
        case -1: return "BAD_CONFIG"
        case -2: return "ALREADY_RUN"
        case -3: return "ARENA (4 GB reservation failed)"
        case -4: return "BAKED (baked image load failed)"
        case -5: return "GUEST_FATAL"
        default: return "exit \(rc)"
        }
    }

    static func logDirectory(_ url: URL, label: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) else {
            RA2HostLog.log("\(label): cannot list \(url.path)")
            return
        }
        RA2HostLog.log("\(label): \(url.path) (\(items.count) entries)")
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let vals = try? item.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if vals?.isDirectory == true {
                let n = (try? fm.contentsOfDirectory(atPath: item.path).count) ?? -1
                RA2HostLog.log("  \(item.lastPathComponent)/ (\(n) entries)")
            } else {
                RA2HostLog.log("  \(item.lastPathComponent) \(vals?.fileSize ?? -1) B")
            }
        }
    }

    /// Dumps a small text file (up to maxBytes) into the log.
    static func logTextFile(_ url: URL, maxBytes: Int = 8192) {
        guard let data = try? Data(contentsOf: url) else {
            RA2HostLog.log("cannot read \(url.path)")
            return
        }
        let slice = data.prefix(maxBytes)
        let text = String(decoding: slice, as: UTF8.self)
        RA2HostLog.log("---- \(url.lastPathComponent) (\(data.count) B) ----\n" + text + "\n---- end \(url.lastPathComponent) ----")
    }

    private static func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.ra2ipad.heartbeat", qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler {
            beats += 1
            // 2 s for the first 2 minutes, then every 10 s.
            if beats > 60 && beats % 5 != 0 { return }
            var d = ra2_shell_diag_t()
            ra2_shell_diag_snapshot(&d)
            var w: UInt32 = 0, h: UInt32 = 0
            var fmt = RA2_PIXFMT_RGB565
            ra2_video_get_size(&w, &h, &fmt)
            var ft = ra2_shell_frame_stats_t()
            ra2_shell_frame_stats_window(&ft)
            let ftText = ft.frames > 0
                ? String(format: " ft[n=%llu avg=%.1f p50=%.1f p99=%.1f max=%.1f ms]", ft.frames, ft.avg_ms, ft.p50_ms, ft.p99_ms, ft.max_ms)
                : " ft[n=0]"
            let gf = ra2_aot_peek_u32(gameFrameVA)
            let now = Date().timeIntervalSince(t0)
            var gfText = " game_frame=\(gf)"
            if gf > 0 && gf >= lastGameFrame && lastGameFrame > 0 && now > lastGameFrameT {
                gfText += String(format: " logic_fps=%.1f", Double(gf - lastGameFrame) / (now - lastGameFrameT))
            }
            if gf > matchLastGameFrame { matchLastGameFrame = gf }
            lastGameFrame = gf
            lastGameFrameT = now
            RA2HostLog.log("beat" + gfText + ftText + " aot_presented=\(d.aot_presented) nonblack=\(d.aot_nonblack) metal_draws=\(d.metal_draws) uploads=\(d.metal_uploads) skips=\(d.metal_skips) video=\(w)x\(h) fmt=\(fmt.rawValue) footprint=\(d.phys_footprint / 1_048_576)MB resident=\(d.resident / 1_048_576)MB avail=\(d.avail_mem / 1_048_576)MB")
        }
        timer.resume()
        heartbeat = timer
    }
}
