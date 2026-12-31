import Foundation

/// Connects `RA2BridgeSession`'s plain-HTTP transport (`useHTTPS == false`) to the
/// POSIX-socket C implementation in `aot/runtime/ra2_bridge_client.[ch]` and wires
/// host diagnostics logging.
extension RA2BridgeSession {
    convenience init(config: Config) {
        self.init(
            config: config,
            plainTransport: Self.cBridgeTransport,
            logger: { RA2HostLog.log($0) }
        )
    }

    static var cBridgeTransport: PlainHTTPTransport {
        PlainHTTPTransport(
            pollLaunch: { config, timeoutSec in
                let fm = FileManager.default
                let userDirURL = URL(fileURLWithPath: config.userDir, isDirectory: true)
                try? fm.createDirectory(at: userDirURL, withIntermediateDirectories: true)
                let stageURL = userDirURL.appendingPathComponent(
                    ".ra2_c_stage_\(UUID().uuidString)",
                    isDirectory: true
                )
                do {
                    try fm.createDirectory(at: stageURL, withIntermediateDirectories: true)
                } catch {
                    return (-1, nil)
                }
                defer {
                    try? fm.removeItem(at: stageURL)
                }

                var cCfg = makeCConfig(from: config)
                var cJob = ra2_launch_job_t()
                let rc = stageURL.path.withCString { sdir in
                    ra2_bridge_poll_launch(&cCfg, timeoutSec, sdir, &cJob)
                }
                guard rc == 1 else {
                    return (rc, nil)
                }

                var stagedFiles: [String: Data] = [:]
                for name in RA2BridgeWireContract.requiredLaunchFiles {
                    guard let data = try? Data(contentsOf: stageURL.appendingPathComponent(name)),
                          !data.isEmpty
                    else {
                        return (-1, nil)
                    }
                    stagedFiles[name] = data
                }
                guard RA2BridgeWireContract.commitLaunchFiles(stagedFiles, userDir: config.userDir) else {
                    return (-1, nil)
                }

                let job = LaunchJob(
                    jobId: cString(from: cJob.job_id),
                    commandLine: cString(from: cJob.cmd),
                    filesWritten: cJob.files_written
                )
                return (1, job)
            },
            postDone: { config, jobId, exitCode in
                var cCfg = makeCConfig(from: config)
                let rc = jobId.withCString { jid in
                    config.userDir.withCString { gdir in
                        ra2_bridge_post_done(&cCfg, jid, exitCode, gdir)
                    }
                }
                if rc == RA2_BRIDGE_OK {
                    return RA2BridgeResultCode.ok
                }
                if rc == RA2_BRIDGE_NO_STATS {
                    return RA2BridgeResultCode.noStats
                }
                return RA2BridgeResultCode.err
            }
        )
    }

    private static func makeCConfig(from config: Config) -> ra2_bridge_cfg_t {
        var cfg = ra2_bridge_cfg_t()
        cfg.port = config.port
        copyString(config.host, into: &cfg.host)
        copyString(config.token, into: &cfg.token)
        return cfg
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
