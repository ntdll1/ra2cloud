import Foundation

/// Dual-protocol lobby bridge client for iPadOS:
///   - `useHTTPS == false`: delegates plain HTTP (`GET /api/launch`, `POST /api/done/<job_id>`)
///     to the POSIX-socket C client (`runtime/ra2_bridge_client.[ch]`), preserving zero-ATS
///     regression for LAN and Tailscale `100.x` CGNAT endpoints without `NSAllowsArbitraryLoads`.
///   - `useHTTPS == true`: uses native `Foundation.URLSession` (`ephemeral`, no cache/cookies)
///     with TLS 1.2/1.3, SNI, ALPN/HTTP2, system CA trust, and automatic `gzip` decompression.
///   - Both paths normalize negative signed 32-bit `[Tunnel]` / `[Other1..7]` `Ip` values in
///     `spawn.ini` into dotted IPv4 so Darwin/POSIX `inet_addr` succeeds on public cloud relays.
final class RA2BridgeSession {
    struct Config: Equatable {
        var host: String
        var port: Int32
        var token: String
        var userDir: String
        var useHTTPS: Bool = false
    }

    struct LaunchJob: Equatable {
        let jobId: String
        let commandLine: String
        let filesWritten: Int32
    }

    struct PlainHTTPTransport {
        var pollLaunch: (_ config: Config, _ timeoutSec: Int32) -> (rc: Int32, job: LaunchJob?)
        var postDone: (_ config: Config, _ jobId: String, _ exitCode: Int32) -> Int32
    }

    enum State: String {
        case idle       = "Idle"
        case polling    = "Polling Bridge"
        case launched   = "Match Running"
        case reporting  = "Uploading Stats"
        case error      = "Bridge Error"
    }

    private let queue = DispatchQueue(label: "com.ra2ipad.bridge", qos: .userInitiated)
    private let plainTransportQueue = DispatchQueue(label: "com.ra2ipad.bridge.plain", qos: .userInitiated)
    private let plainTransport: PlainHTTPTransport
    private let urlSession: URLSession
    private let reportDoneRetryBackoff: [TimeInterval]
    private let pollErrorRetryDelay: TimeInterval
    private let logger: (String) -> Void

    private var config: Config
    private var pendingConfig: Config?
    private var isPolling = false
    private var pollGeneration: UInt64 = 0
    private var currentPollTask: URLSessionDataTask?
    private var currentPollTaskGeneration: UInt64 = 0
    /// True from the moment a launch job is picked up until reportDone finishes.
    /// Prevents polling a new job (which would overwrite match files / stats.dmp)
    /// and defers config changes until the current job has been reported.
    private var isMatchActive = false

    var onStateChange: ((State, String) -> Void)?
    var onLaunchJob: ((LaunchJob) -> Void)?

    init(
        config: Config,
        plainTransport: PlainHTTPTransport,
        urlProtocolClasses: [AnyClass]? = nil,
        reportDoneRetryBackoff: [TimeInterval] = [1.0, 2.0, 4.0],
        pollErrorRetryDelay: TimeInterval = 3.0,
        logger: @escaping (String) -> Void = { _ in }
    ) {
        self.config = config
        self.plainTransport = plainTransport
        self.reportDoneRetryBackoff = reportDoneRetryBackoff
        self.pollErrorRetryDelay = pollErrorRetryDelay
        self.logger = logger

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.urlCache = nil
        sessionCfg.httpCookieStorage = nil
        sessionCfg.httpShouldSetCookies = false
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses = urlProtocolClasses {
            sessionCfg.protocolClasses = protocolClasses
        }
        self.urlSession = URLSession(configuration: sessionCfg)
    }

    deinit {
        urlSession.invalidateAndCancel()
    }

    func updateConfig(_ newConfig: Config) {
        queue.async {
            if self.isMatchActive {
                self.pendingConfig = newConfig
                self.logger("bridge config deferred until current match finishes")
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
            self.pollGeneration &+= 1
            let gen = self.pollGeneration
            self.notify(.polling, "Waiting for match on \(Self.endpointSummary(for: self.config))")
            self.pollStep(timeoutSec: timeoutSec, generation: gen)
        }
    }

    func stopPolling() {
        queue.async {
            let wasPolling = self.isPolling
            self.isPolling = false
            self.pollGeneration &+= 1
            let task = self.currentPollTask
            self.currentPollTask = nil
            self.currentPollTaskGeneration = 0
            task?.cancel()
            if wasPolling && !self.isMatchActive {
                self.notify(.idle, "Stopped")
            }
        }
    }

    func reportDone(jobId: String, exitCode: Int32, completion: ((Bool) -> Void)? = nil) {
        queue.async {
            self.notify(.reporting, "Posting stats for job \(jobId)")
            self.postDoneAttempt(
                jobId: jobId,
                exitCode: exitCode,
                attempt: 0,
                backoffSeconds: self.reportDoneRetryBackoff,
                completion: completion
            )
        }
    }

    // MARK: - Poll Implementation

    private func pollStep(timeoutSec: Int32, generation: UInt64) {
        guard isPolling, generation == pollGeneration, !isMatchActive else { return }
        let activeConfig = config
        if activeConfig.useHTTPS {
            pollHTTPSOnce(config: activeConfig, timeoutSec: timeoutSec, generation: generation)
        } else {
            pollPlainHTTPOnce(config: activeConfig, timeoutSec: timeoutSec, generation: generation)
        }
    }

    private func pollPlainHTTPOnce(config: Config, timeoutSec: Int32, generation: UInt64) {
        let transport = plainTransport
        plainTransportQueue.async { [weak self] in
            let result = transport.pollLaunch(config, timeoutSec)
            self?.queue.async { [weak self] in
                guard let self = self else { return }
                guard self.isPolling, generation == self.pollGeneration, !self.isMatchActive else {
                    return
                }
                if result.rc == 1, let job = result.job {
                    let spawnURL = URL(fileURLWithPath: config.userDir, isDirectory: true)
                        .appendingPathComponent("spawn.ini")
                    _ = try? RA2SpawnIniNormalizer.normalizeSpawnIniFile(at: spawnURL)
                    self.acceptLaunchJob(job)
                } else if result.rc < 0 {
                    self.schedulePollRetry(timeoutSec: timeoutSec, generation: generation)
                } else {
                    // 204 No Content: immediately poll again
                    self.pollStep(timeoutSec: timeoutSec, generation: generation)
                }
            }
        }
    }

    private func pollHTTPSOnce(config: Config, timeoutSec: Int32, generation: UInt64) {
        let pollTimeout = min(max(Int(timeoutSec), 1), 55)
        guard RA2BridgeWireContract.isValidHeaderToken(config.token),
              let url = RA2BridgeEndpointParser.buildHTTPSURL(
                  host: config.host,
                  port: config.port,
                  pathAndQuery: "/api/launch?timeout=\(pollTimeout)"
              )
        else {
            schedulePollRetry(timeoutSec: timeoutSec, generation: generation)
            return
        }

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Double(pollTimeout) + 15.0
        )
        request.httpMethod = "GET"
        if !config.token.isEmpty {
            request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }

        let task = urlSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            self.queue.async {
                if self.currentPollTaskGeneration == generation {
                    self.currentPollTask = nil
                    self.currentPollTaskGeneration = 0
                }

                if let nsErr = error as NSError?,
                   nsErr.domain == NSURLErrorDomain,
                   nsErr.code == NSURLErrorCancelled,
                   (!self.isPolling || generation != self.pollGeneration)
                {
                    return
                }

                guard self.isPolling, generation == self.pollGeneration, !self.isMatchActive else {
                    return
                }

                guard error == nil, let httpResp = response as? HTTPURLResponse else {
                    self.schedulePollRetry(timeoutSec: timeoutSec, generation: generation)
                    return
                }

                if httpResp.statusCode == 204 {
                    self.pollStep(timeoutSec: timeoutSec, generation: generation)
                    return
                }

                guard httpResp.statusCode == 200,
                      let body = data,
                      let payload = RA2BridgeWireContract.parseLaunchResponseJSON(body),
                      RA2BridgeWireContract.commitLaunchFiles(payload.files, userDir: config.userDir)
                else {
                    self.schedulePollRetry(timeoutSec: timeoutSec, generation: generation)
                    return
                }

                let job = LaunchJob(
                    jobId: payload.jobId,
                    commandLine: payload.commandLine,
                    filesWritten: Int32(payload.files.count)
                )
                self.acceptLaunchJob(job)
            }
        }
        currentPollTask = task
        currentPollTaskGeneration = generation
        task.resume()
    }

    private func acceptLaunchJob(_ job: LaunchJob) {
        currentPollTask = nil
        currentPollTaskGeneration = 0
        isPolling = false
        isMatchActive = true
        notify(.launched, "Job \(job.jobId) (\(job.filesWritten) files)")
        DispatchQueue.main.async {
            self.onLaunchJob?(job)
        }
    }

    private func schedulePollRetry(timeoutSec: Int32, generation: UInt64) {
        let delay = pollErrorRetryDelay
        let secText = delay == floor(delay) ? "\(Int(delay))s" : String(format: "%.1fs", delay)
        notify(.error, "Bridge poll error; retrying in \(secText)")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.pollStep(timeoutSec: timeoutSec, generation: generation)
        }
    }

    // MARK: - Report Done Implementation

    private func postDoneAttempt(
        jobId: String,
        exitCode: Int32,
        attempt: Int,
        backoffSeconds: [TimeInterval],
        completion: ((Bool) -> Void)?
    ) {
        let activeConfig = config
        if activeConfig.useHTTPS {
            postDoneHTTPS(
                config: activeConfig,
                jobId: jobId,
                exitCode: exitCode,
                attempt: attempt,
                backoffSeconds: backoffSeconds,
                completion: completion
            )
        } else {
            let transport = plainTransport
            plainTransportQueue.async { [weak self] in
                let rc = transport.postDone(activeConfig, jobId, exitCode)
                self?.queue.async { [weak self] in
                    self?.handlePostDoneResult(
                        rc: rc,
                        jobId: jobId,
                        exitCode: exitCode,
                        attempt: attempt,
                        backoffSeconds: backoffSeconds,
                        completion: completion
                    )
                }
            }
        }
    }

    private func postDoneHTTPS(
        config: Config,
        jobId: String,
        exitCode: Int32,
        attempt: Int,
        backoffSeconds: [TimeInterval],
        completion: ((Bool) -> Void)?
    ) {
        guard RA2BridgeWireContract.isValidJobId(jobId, maxLength: 128),
              RA2BridgeWireContract.isValidHeaderToken(config.token),
              let url = RA2BridgeEndpointParser.buildHTTPSURL(
                  host: config.host,
                  port: config.port,
                  pathAndQuery: "/api/done/\(jobId)"
              )
        else {
            handlePostDoneResult(
                rc: RA2BridgeResultCode.err,
                jobId: jobId,
                exitCode: exitCode,
                attempt: attempt,
                backoffSeconds: backoffSeconds,
                completion: completion
            )
            return
        }

        let (bodyData, hasStats) = RA2BridgeWireContract.buildDoneRequestBody(
            exitCode: exitCode,
            userDir: config.userDir
        )

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 30.0
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.token.isEmpty {
            request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = bodyData

        let task = urlSession.dataTask(with: request) { [weak self] _, response, error in
            guard let self = self else { return }
            let rc: Int32
            if error == nil,
               let httpResp = response as? HTTPURLResponse,
               httpResp.statusCode == 200
            {
                rc = hasStats ? RA2BridgeResultCode.ok : RA2BridgeResultCode.noStats
            } else {
                rc = RA2BridgeResultCode.err
            }
            self.queue.async {
                self.handlePostDoneResult(
                    rc: rc,
                    jobId: jobId,
                    exitCode: exitCode,
                    attempt: attempt,
                    backoffSeconds: backoffSeconds,
                    completion: completion
                )
            }
        }
        task.resume()
    }

    private func handlePostDoneResult(
        rc: Int32,
        jobId: String,
        exitCode: Int32,
        attempt: Int,
        backoffSeconds: [TimeInterval],
        completion: ((Bool) -> Void)?
    ) {
        if rc == RA2BridgeResultCode.ok {
            finishMatchCycle(state: .idle, detail: "Match reported (with stats.dmp)", ok: true, completion: completion)
            return
        }

        if rc == RA2BridgeResultCode.noStats {
            finishMatchCycle(state: .idle, detail: "Match reported (no stats.dmp)", ok: true, completion: completion)
            return
        }

        if attempt < backoffSeconds.count {
            let delay = backoffSeconds[attempt]
            let secText = delay == floor(delay) ? "\(Int(delay))s" : String(format: "%.2fs", delay)
            notify(
                .reporting,
                "POST /api/done failed (rc=\(rc)); retrying in \(secText) (\(attempt + 1)/\(backoffSeconds.count))"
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
            logger("bridge applied deferred config \(Self.endpointSummary(for: config))")
        }
        notify(state, detail)
        DispatchQueue.main.async {
            completion?(ok)
        }
    }

    private func notify(_ state: State, _ detail: String) {
        DispatchQueue.main.async {
            self.onStateChange?(state, detail)
        }
    }

    static func endpointSummary(for cfg: Config) -> String {
        let scheme = cfg.useHTTPS ? "https" : "http"
        let host = RA2BridgeEndpointParser.formatAuthorityHost(cfg.host)
        if cfg.useHTTPS && cfg.port == RA2BridgeEndpointParser.defaultHTTPSPort {
            return "\(scheme)://\(host)"
        }
        return "\(scheme)://\(host):\(cfg.port)"
    }
}
