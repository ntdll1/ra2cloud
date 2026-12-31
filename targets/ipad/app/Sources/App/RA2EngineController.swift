import Foundation

/// Owns the RA2 iPad runtime lifecycle:
///   1. Initializes C11 HAL (video + audio + input)
///   2. Starts CoreAudio render engine (RA2AudioEngine)
///   3. Supports both the native LAN Lobby (`launchPreparedMatch`) and passive external Cloud Bridge (`RA2BridgeSession`)
///   4. Runs `ra2_aot_run()` on a dedicated 8 MB stack thread and reports match completion
final class RA2EngineController {
    /// Host-side launch parameters passed to ra2_aot_run().
    struct AOTLaunch {
        var gameDir: String
        var bakedDir: String
        /// Writable directory for RA2MD.INI, spawn.ini, stats.dmp and saves.
        var userDir: String
        /// nil lets the library use its default command line.
        var commandLine: String?
        var videoWidth: UInt32
        var videoHeight: UInt32
    }

    typealias AOTEntryPoint = (_ launch: AOTLaunch) -> Int32
    typealias MatchReportHandler = (
        _ jobId: String,
        _ exitCode: Int32,
        _ completion: @escaping (Bool) -> Void
    ) -> Void

    private let audioEngine = RA2AudioEngine()
    private let bridge: RA2BridgeSession
    private var engineThread: Thread?
    private(set) var isHALReady = false

    /// Guards engineRunning / matchActive / stopRequested.
    private let stateLock = NSCondition()
    private var engineRunning = false
    /// True from launchPreparedMatch until reportCompletion finishes (including retries).
    private var matchActive = false
    private var stopRequested = false

    /// True only while the user is in passive External Cloud Bridge mode rather than Native LAN Lobby.
    private(set) var externalBridgeEnabled = false

    /// Optional override of the engine entry. When nil, ra2_aot_run() is used.
    var aotEntryPoint: AOTEntryPoint?

    var onStatusUpdate: ((String) -> Void)?
    var onAssetProblems: (([String]) -> Void)?
    var onMatchRunningChanged: ((Bool) -> Void)?
    private(set) var assetsBlocked = true
    private(set) var latestAssetProblems: [String] = ["正在检查游戏资源…"]
    /// Last non-zero ra2_aot_run result, kept visible in the status badge. Main thread only.
    private var lastEngineError: String?

    var isMatchRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return engineRunning || matchActive
    }

    /// Called on the main thread. External bridge polling runs only when both assets are valid
    /// and the user has switched to External Cloud Bridge mode.
    func setAssetProblems(_ problems: [String]) {
        latestAssetProblems = problems
        assetsBlocked = !problems.isEmpty
        if assetsBlocked || !externalBridgeEnabled {
            bridge.stopPolling()
        } else {
            startBridgePolling()
        }
    }

    /// Switches passive external Cloud Bridge polling on or off when transitioning between
    /// the Native LAN Lobby and External Cloud Bridge standby canvas.
    func setExternalBridgeEnabled(_ enabled: Bool) {
        externalBridgeEnabled = enabled
        if enabled {
            startBridgePolling()
        } else {
            bridge.stopPolling()
        }
    }

    init(bridgeConfig: RA2BridgeSession.Config) {
        self.bridge = RA2BridgeSession(config: bridgeConfig)
        self.bridge.onStateChange = { [weak self] state, detail in
            RA2HostLog.log("bridge \(state.rawValue): \(detail)")
            guard let self = self else { return }
            var text = "\(state.rawValue): \(detail)"
            if let err = self.lastEngineError { text += " | " + err }
            self.onStatusUpdate?(text)
        }
        self.bridge.onLaunchJob = { [weak self] job in
            self?.launchExternalBridgeMatch(job: job)
        }
    }

    func startHAL(width: UInt32 = 800, height: UInt32 = 600) {
        guard !isHALReady else { return }
        var cfg = ra2_hal_config_t()
        ra2_hal_default_config(&cfg)
        cfg.video_width = width
        cfg.video_height = height
        cfg.video_format = RA2_PIXFMT_RGB565
        // iPad starts in touch mode; mouse/trackpad activity switches to mouse.
        ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH)
        let rc = ra2_hal_init(&cfg)
        // Host fallback cursor: the runtime registers its cursor-state provider
        // with ra2_input_set_cursor_state_provider(); until then it stays hidden.
        RA2HostLog.log("ra2_hal_init(\(width)x\(height) RGB565) rc=\(rc)")
        guard rc == 0 else {
            onStatusUpdate?("HAL init failed (\(rc))")
            return
        }
        isHALReady = true
        syncTouchPark(force: true)
        ra2_shell_frame_timing_install()
        renderStandbyPattern()

        do {
            try audioEngine.start()
            onStatusUpdate?("HAL Ready (\(width)x\(height) RGB565)")
        } catch {
            // Report instead of swallowing: the game can still run without sound.
            onStatusUpdate?("HAL Ready, audio failed: \(error.localizedDescription)")
        }
    }

    private var touchParkWidth: UInt32 = 0
    private var touchParkHeight: UInt32 = 0

    /// Main thread. The game can change its resolution at runtime (DirectDraw
    /// SetDisplayMode), so this re-applies the park position whenever the actual
    /// framebuffer size differs from the size last used.
    func syncTouchPark(force: Bool = false) {
        guard isHALReady else { return }
        var w: UInt32 = 0
        var h: UInt32 = 0
        var fmt = RA2_PIXFMT_RGB565
        ra2_video_get_size(&w, &h, &fmt)
        if !force && w == touchParkWidth && h == touchParkHeight {
            return
        }
        touchParkWidth = w
        touchParkHeight = h
        // Move the cursor to the sidebar flag area after each touch gesture so
        // hover highlights do not stick.
        var x: Int32 = 0
        var y: Int32 = 0
        if ra2_input_touch_park_default_for(w, h, &x, &y) {
            ra2_input_set_touch_park(true, x, y)
            RA2HostLog.log("touch park enabled for \(w)x\(h) at (\(x),\(y))")
        } else {
            ra2_input_set_touch_park(false, 0, 0)
            RA2HostLog.log("touch park disabled for \(w)x\(h)")
        }
    }

    func resumeAudioIfNeeded() {
        guard isHALReady else { return }
        audioEngine.resumeIfNeeded()
    }

    func startBridgePolling() {
        guard externalBridgeEnabled, !assetsBlocked else { return }
        stateLock.lock()
        let canPoll = !matchActive && !stopRequested
        stateLock.unlock()
        guard canPoll else { return }
        bridge.startPolling()
    }

    /// Applies new bridge host/port/token/protocol. While a match or its result report is
    /// in flight, the config is deferred in RA2BridgeSession and polling is not
    /// restarted until reportDone finishes.
    func updateBridgeConfig(host: String, port: Int32, token: String, useHTTPS: Bool = false) {
        let cfg = RA2BridgeSession.Config(
            host: host,
            port: port,
            token: token,
            userDir: RA2EngineController.defaultUserDirectory(),
            useHTTPS: useHTTPS
        )
        bridge.updateConfig(cfg)
        stateLock.lock()
        let busy = matchActive || stopRequested
        stateLock.unlock()
        guard !busy else { return }
        bridge.stopPolling()
        if externalBridgeEnabled {
            startBridgePolling()
        }
    }

    /// Stops the bridge, asks the game to stop, waits until the engine thread has
    /// returned, and only then shuts the HAL down.
    func stopAll() {
        bridge.stopPolling()

        stateLock.lock()
        stopRequested = true
        let running = engineRunning
        stateLock.unlock()

        if running {
            ra2_shell_aot_request_stop(0)
            stateLock.lock()
            while engineRunning {
                stateLock.wait()
            }
            stateLock.unlock()
        } else {
            ra2_input_post_quit(0)
        }

        audioEngine.stop()
        if isHALReady {
            ra2_hal_shutdown()
            isHALReady = false
        }
    }

    private func launchExternalBridgeMatch(job: RA2BridgeSession.LaunchJob) {
        launchPreparedMatch(
            job: job,
            reportCompletion: { [weak self] jobId, exitCode, done in
                guard let self = self else {
                    done(false)
                    return
                }
                self.bridge.reportDone(jobId: jobId, exitCode: exitCode, completion: done)
            },
            onMatchFinished: { [weak self] _ in
                guard let self = self else { return }
                if self.externalBridgeEnabled && !self.assetsBlocked {
                    self.startBridgePolling()
                }
            }
        )
    }

    /// Executes an already staged match (`spawn.ini`, `mp.dat`, `spawner.xdp` committed in `user_dir`)
    /// on the 8 MB AOT engine thread, invokes `reportCompletion` (`/api/done/<job_id>`), and finally
    /// calls `onMatchFinished` on the main thread (e.g. returning to the Native Room View).
    func launchPreparedMatch(
        job: RA2BridgeSession.LaunchJob,
        onMatchStarted: (() -> Void)? = nil,
        reportCompletion: @escaping MatchReportHandler,
        onMatchFinished: @escaping (_ exitCode: Int32) -> Void
    ) {
        RA2HostLog.log("launch job id=\(job.jobId) files=\(job.filesWritten) cmd='\(job.commandLine)'")
        RA2HostLog.logDirectory(RA2Assets.userURL, label: "user dir")
        RA2HostLog.logTextFile(RA2Assets.userURL.appendingPathComponent("spawn.ini"))
        RA2HostLog.logDirectory(RA2Assets.assetsURL, label: "assets dir")
        let problems = RA2Assets.validate()
        if !problems.isEmpty {
            RA2HostLog.log("asset validation failed at launch: \(problems)")
            latestAssetProblems = problems
            assetsBlocked = true
            bridge.stopPolling()
            onAssetProblems?(problems)
            stateLock.lock()
            matchActive = true
            stateLock.unlock()
            reportCompletion(job.jobId, -1) { [weak self] _ in
                guard let self = self else { return }
                self.stateLock.lock()
                self.matchActive = false
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    onMatchFinished(-1)
                }
            }
            return
        }

        stateLock.lock()
        if engineRunning || matchActive || stopRequested {
            let wasRunning = engineRunning
            let wasActive = matchActive
            let wasStopping = stopRequested
            stateLock.unlock()
            RA2HostLog.log("job \(job.jobId) rejected: engineRunning=\(wasRunning) matchActive=\(wasActive) stopRequested=\(wasStopping)")
            reportCompletion(job.jobId, -1) { _ in }
            return
        }
        engineRunning = true
        matchActive = true
        stateLock.unlock()
        lastEngineError = nil
        bridge.stopPolling()

        DispatchQueue.main.async { [weak self] in
            self?.onMatchRunningChanged?(true)
            onMatchStarted?()
        }

        let launch = AOTLaunch(
            gameDir: Self.defaultGameDirectory(),
            bakedDir: Self.defaultBakedDirectory(),
            userDir: Self.defaultUserDirectory(),
            commandLine: job.commandLine.isEmpty ? nil : job.commandLine,
            videoWidth: 0,
            videoHeight: 0
        )
        let entry = aotEntryPoint ?? Self.defaultEntry

        let thread = Thread { [weak self] in
            RA2HostLog.mark("engine thread start: ra2_aot_run game=\(launch.gameDir) baked=\(launch.bakedDir) user=\(launch.userDir) cmd=\(launch.commandLine ?? "<default>")")
            let started = Date()
            ra2_shell_frame_stats_reset_total()
            RA2HostLog.matchLastGameFrame = 0
            let exitCode = entry(launch)
            let secs = Date().timeIntervalSince(started)
            RA2HostLog.mark(String(format: "match logic frames: last_game_frame=%u over %.1f s -> avg logic_fps=%.1f (heartbeat-sampled)", RA2HostLog.matchLastGameFrame, secs, secs > 0 ? Double(RA2HostLog.matchLastGameFrame) / secs : 0.0))
            var ft = ra2_shell_frame_stats_t()
            ra2_shell_frame_stats_total(&ft)
            RA2HostLog.mark(String(format: "match frame time: frames=%llu avg=%.1f ms p50=%.1f ms p99=%.1f ms max=%.1f ms fps=%.1f", ft.frames, ft.avg_ms, ft.p50_ms, ft.p99_ms, ft.max_ms, ft.avg_ms > 0 ? 1000.0 / ft.avg_ms : 0.0))
            RA2HostLog.mark("ra2_aot_run returned \(exitCode) [\(RA2HostLog.aotResultName(exitCode))] after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            guard let self = self else { return }
            if exitCode != 0 {
                let msg = "引擎退出 rc=\(exitCode) \(RA2HostLog.aotResultName(exitCode))"
                DispatchQueue.main.async {
                    self.lastEngineError = msg
                    self.onStatusUpdate?(msg)
                }
            }
            self.stateLock.lock()
            let stopping = self.stopRequested
            self.stateLock.unlock()
            let reportedExitCode: Int32 = stopping ? (exitCode != 0 ? exitCode : -1) : exitCode
            reportCompletion(job.jobId, reportedExitCode) { [weak self] _ in
                guard let self = self else { return }
                self.stateLock.lock()
                self.matchActive = false
                let stillStopping = self.stopRequested
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.onMatchRunningChanged?(false)
                    if !stillStopping {
                        self.renderStandbyPattern()
                        onMatchFinished(reportedExitCode)
                    }
                }
            }
            self.stateLock.lock()
            self.engineRunning = false
            self.stateLock.broadcast()
            self.stateLock.unlock()
        }
        thread.name = "RA2-AOT-Engine"
        thread.stackSize = 8 * 1024 * 1024
        engineThread = thread
        thread.start()
    }

    /// Calls the linked ra2_aot_run() entry.
    private static func defaultEntry(_ launch: AOTLaunch) -> Int32 {
        return runAOT(launch)
    }

    private static func runAOT(_ launch: AOTLaunch) -> Int32 {
        return launch.gameDir.withCString { gameDir in
            launch.bakedDir.withCString { bakedDir in
                launch.userDir.withCString { userDir in
                    func call(_ commandLine: UnsafePointer<CChar>?) -> Int32 {
                        var cfg = ra2_aot_config_t()
                        cfg.struct_size = UInt32(MemoryLayout<ra2_aot_config_t>.size)
                        cfg.game_dir = gameDir
                        cfg.baked_dir = bakedDir
                        cfg.user_dir = userDir
                        cfg.command_line = commandLine
                        cfg.video_width = launch.videoWidth
                        cfg.video_height = launch.videoHeight
                        cfg.flags = 0
                        return ra2_shell_aot_run(&cfg)
                    }
                    if let commandLine = launch.commandLine {
                        return commandLine.withCString { call($0) }
                    }
                    return call(nil)
                }
            }
        }
    }

    /// Renders a simple RGB565 standby gradient so Metal presentation can be verified before AOT attaches.
    func renderStandbyPattern() {
        guard isHALReady else { return }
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

    /// Read-only game assets.
    static func defaultGameDirectory() -> String {
        return RA2Assets.assetsURL.path
    }

    /// Read-only baked images, stored alongside the game assets.
    static func defaultBakedDirectory() -> String {
        return RA2Assets.assetsURL.path
    }

    /// Writable directory excluded from iCloud backup.
    /// Corresponds to ra2_aot_config_t.user_dir.
    static func defaultUserDirectory() -> String {
        return RA2Assets.userURL.path
    }
}
