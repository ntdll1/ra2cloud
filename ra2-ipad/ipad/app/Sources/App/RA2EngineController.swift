import Foundation

/// Owns the RA2 iPad runtime lifecycle:
///   1. Initializes C11 HAL (video + audio + input)
///   2. Starts CoreAudio render engine (RA2AudioEngine)
///   3. Polls RA2BridgeSession for launch jobs (spawn.ini / mp.dat / spawner.xdp)
///   4. Spawns the AOT engine thread (@a's entry point hook) and reports match completion
final class RA2EngineController {
    typealias AOTEntryPoint = (_ gameDir: String, _ commandLine: String) -> Int32

    private let audioEngine = RA2AudioEngine()
    private let bridge: RA2BridgeSession
    private var engineThread: Thread?
    private(set) var isHALReady = false

    /// Hook for @a's AOT runtime entry point (e.g. loader + win32_init + dispatch loop).
    /// Defaults to a test-pattern frame generator so the shell can be verified standalone on iPad.
    var aotEntryPoint: AOTEntryPoint?

    var onStatusUpdate: ((String) -> Void)?

    init(bridgeConfig: RA2BridgeSession.Config) {
        self.bridge = RA2BridgeSession(config: bridgeConfig)
        self.bridge.onStateChange = { [weak self] state, detail in
            self?.onStatusUpdate?("\(state.rawValue): \(detail)")
        }
        self.bridge.onLaunchJob = { [weak self] job in
            self?.launchMatch(job: job)
        }
    }

    func startHAL(width: UInt32 = 800, height: UInt32 = 600) {
        guard !isHALReady else { return }
        var cfg = ra2_hal_config_t()
        ra2_hal_default_config(&cfg)
        cfg.video_width = width
        cfg.video_height = height
        cfg.video_format = RA2_PIXFMT_RGB565
        if ra2_hal_init(&cfg) == 0 {
            isHALReady = true
            try? audioEngine.start()
            renderStandbyPattern()
            onStatusUpdate?("HAL Ready (\(width)x\(height) RGB565)")
        }
    }

    func startBridgePolling() {
        bridge.startPolling()
    }

    func stopAll() {
        bridge.stopPolling()
        ra2_input_post_quit(0)
        audioEngine.stop()
        if isHALReady {
            ra2_hal_shutdown()
            isHALReady = false
        }
    }

    private func launchMatch(job: RA2BridgeSession.LaunchJob) {
        let entry = aotEntryPoint ?? Self.placeholderStandbyLoop
        let gameDir = Self.defaultGameDirectory()

        let thread = Thread { [weak self] in
            let exitCode = entry(gameDir, job.commandLine)
            self?.bridge.reportDone(jobId: job.jobId, exitCode: exitCode) { _ in
                self?.bridge.startPolling()
            }
        }
        thread.name = "RA2-AOT-Engine"
        thread.stackSize = 8 * 1024 * 1024
        engineThread = thread
        thread.start()
    }

    /// Renders a simple RGB565 standby gradient so Metal presentation can be verified before AOT attaches.
    private func renderStandbyPattern() {
        var lock = ra2_surface_lock_t()
        guard ra2_video_lock(&lock) == 0, let raw = lock.pixels else { return }
        let px = raw.assumingMemoryBound(to: UInt16.self)
        let w = Int(lock.width)
        let h = Int(lock.height)
        for y in 0..<h {
            let g6 = UInt16((y * 63) / max(h - 1, 1))
            for x in 0..<w {
                let r5 = UInt16((x * 31) / max(w - 1, 1))
                let b5: UInt16 = 8
                px[y * w + x] = (r5 << 11) | (g6 << 5) | b5
            }
        }
        ra2_video_unlock(nil)
        ra2_video_present()
    }

    private static func placeholderStandbyLoop(gameDir: String, commandLine: String) -> Int32 {
        var msg = ra2_win32_msg_t()
        while true {
            while ra2_input_pop_message(&msg) {
                if msg.msg == RA2_WM_QUIT {
                    return Int32(bitPattern: msg.wparam)
                }
            }
            ra2_hal_sleep_ms(16)
        }
    }

    static func defaultGameDirectory() -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("HTRA2Game", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }
}
