import Foundation

/// Swift wrapper over @ra2's C HTTP bridge client (runtime/ra2_bridge_client.[ch]).
/// Uses user_dir (Library/Application Support/RA2/) for all match files.
/// Handles long-polling GET /api/launch for spawn.ini + mp.dat + spawner.xdp
/// and reporting match completion via POST /api/done/<job_id> (with stats.dmp).
final class RA2BridgeSession {
    struct Config {
        var host: String
        var port: Int32
        var token: String
        var userDir: String
    }

    struct LaunchJob {
        let jobId: String
        let commandLine: String
        let filesWritten: Int32
    }

    enum State: String {
        case idle       = "Idle"
        case polling    = "Polling Bridge"
        case launched   = "Match Running"
        case reporting  = "Uploading Stats"
        case error      = "Bridge Error"
    }

    private let queue = DispatchQueue(label: "com.ra2ipad.bridge", qos: .userInitiated)
    private var config: Config
    private var pendingConfig: Config?
    private var isPolling = false
    /// True from the moment a launch job is picked up until reportDone finishes.
    /// Prevents polling a new job (which would overwrite match files / stats.dmp)
    /// and defers config changes until the current job has been reported.
    private var isMatchActive = false

    var onStateChange: ((State, String) -> Void)?
    var onLaunchJob: ((LaunchJob) -> Void)?

    init(config: Config) {
        self.config = config
    }

    func updateConfig(_ newConfig: Config) {
        queue.async {
            if self.isMatchActive {
                self.pendingConfig = newConfig
                RA2HostLog.log("bridge config deferred until current match finishes")
            } else {
                self.config = newConfig
                self.pendingConfig = nil
            }
        }
    }

    func startPolling(timeoutSec: Int32 = 15) {
        queue.async {
            guard !self.isPolling, !self.isMatchActive else { return }
            self.isPolling = true
            self.notify(.polling, "Waiting for match on \(self.config.host):\(self.config.port)")
            self.pollLoop(timeoutSec: timeoutSec)
        }
    }

    func stopPolling() {
        queue.async {
            let wasPolling = self.isPolling
            self.isPolling = false
            if wasPolling && !self.isMatchActive {
                self.notify(.idle, "Stopped")
            }
        }
    }

    private static let reportDoneRetryBackoff: [TimeInterval] = [1.0, 2.0, 4.0]

    func reportDone(jobId: String, exitCode: Int32, completion: ((Bool) -> Void)? = nil) {
        queue.async {
            self.notify(.reporting, "Posting stats for job \(jobId)")
            self.postDoneAttempt(
                jobId: jobId,
                exitCode: exitCode,
                attempt: 0,
                backoffSeconds: Self.reportDoneRetryBackoff,
                completion: completion
            )
        }
    }

    private func postDoneAttempt(
        jobId: String,
        exitCode: Int32,
        attempt: Int,
        backoffSeconds: [TimeInterval],
        completion: ((Bool) -> Void)?
    ) {
        var cCfg = makeCConfig()
        let rc = jobId.withCString { jid in
            config.userDir.withCString { gdir in
                ra2_bridge_post_done(&cCfg, jid, exitCode, gdir)
            }
        }

        if rc == RA2_BRIDGE_OK {
            finishMatchCycle(state: .idle, detail: "Match reported (with stats.dmp)", ok: true, completion: completion)
            return
        }

        if rc == RA2_BRIDGE_NO_STATS {
            finishMatchCycle(state: .idle, detail: "Match reported (no stats.dmp)", ok: true, completion: completion)
            return
        }

        if attempt < backoffSeconds.count {
            let delay = backoffSeconds[attempt]
            notify(
                .reporting,
                "POST /api/done failed (rc=\(rc)); retrying in \(Int(delay))s (\(attempt + 1)/\(backoffSeconds.count))"
            )
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.postDoneAttempt(
                    jobId: jobId,
                    exitCode: exitCode,
                    attempt: attempt + 1,
                    backoffSeconds: backoffSeconds,
                    completion: completion
                )
            }
            return
        }

        finishMatchCycle(
            state: .error,
            detail: "POST /api/done failed after \(backoffSeconds.count + 1) attempts",
            ok: false,
            completion: completion
        )
    }

    private func finishMatchCycle(
        state: State,
        detail: String,
        ok: Bool,
        completion: ((Bool) -> Void)?
    ) {
        isMatchActive = false
        if let pending = pendingConfig {
            config = pending
            pendingConfig = nil
            RA2HostLog.log("bridge applied deferred config \(config.host):\(config.port)")
        }
        notify(state, detail)
        DispatchQueue.main.async {
            completion?(ok)
        }
    }

    private func pollLoop(timeoutSec: Int32) {
        guard isPolling else { return }
        var cCfg = makeCConfig()
        var cJob = ra2_launch_job_t()

        let rc = config.userDir.withCString { gdir in
            ra2_bridge_poll_launch(&cCfg, timeoutSec, gdir, &cJob)
        }

        if rc == 1 {
            isPolling = false
            isMatchActive = true
            let job = LaunchJob(
                jobId: Self.cString(from: cJob.job_id),
                commandLine: Self.cString(from: cJob.cmd),
                filesWritten: cJob.files_written
            )
            notify(.launched, "Job \(job.jobId) (\(job.filesWritten) files)")
            DispatchQueue.main.async {
                self.onLaunchJob?(job)
            }
            return
        } else if rc < 0 {
            notify(.error, "Bridge poll error; retrying in 3s")
            queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.pollLoop(timeoutSec: timeoutSec)
            }
            return
        }

        // rc == 0 (204 No Content): immediately poll again
        queue.async { [weak self] in
            self?.pollLoop(timeoutSec: timeoutSec)
        }
    }

    private func makeCConfig() -> ra2_bridge_cfg_t {
        var cfg = ra2_bridge_cfg_t()
        cfg.port = config.port
        Self.copyString(config.host, into: &cfg.host)
        Self.copyString(config.token, into: &cfg.token)
        return cfg
    }

    private func notify(_ state: State, _ detail: String) {
        DispatchQueue.main.async {
            self.onStateChange?(state, detail)
        }
    }

    private static func copyString<T>(_ str: String, into tuple: inout T) {
        withUnsafeMutableBytes(of: &tuple) { dst in
            dst.initializeMemory(as: UInt8.self, repeating: 0)
            let bytes = Array(str.utf8)
            let count = min(bytes.count, max(0, dst.count - 1))
            for i in 0..<count {
                dst[i] = bytes[i]
            }
        }
    }

    private static func cString<T>(from tuple: T) -> String {
        var copy = tuple
        return withUnsafeBytes(of: &copy) { raw in
            let ptr = raw.bindMemory(to: CChar.self).baseAddress!
            return String(cString: ptr)
        }
    }
}
