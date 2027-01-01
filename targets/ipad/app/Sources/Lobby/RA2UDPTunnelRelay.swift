import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Embedded POSIX UDP tunnel relay matching CnCNet / RA2OL 4-byte `!HH` `(src_id, dst_id)` wire framing
/// and `UDPTunnelRelay` in `lobby/lan_lobby.py` (15s unregistered target queue + per-match session reset).
final class RA2UDPTunnelRelay {
    struct Stats: Equatable {
        let isRunning: Bool
        let boundPort: Int32
        let packetsReceived: Int
        let packetsForwarded: Int
        let packetsQueuedInitially: Int
        let packetsDropped: Int
        let pendingPackets: Int
        let registeredClientIds: [UInt16]
    }

    private struct QueuedPacket {
        let timestamp: TimeInterval
        let payload: Data
    }

    private let lock = NSLock()
    private var sockFD: Int32 = -1
    private var workerThread: Thread?
    private var running = false
    private(set) var boundPort: Int32 = 0

    private var clients: [UInt16: sockaddr_in] = [:]
    private var clientPackets: [UInt16: Int] = [:]
    private var clientLastSeen: [UInt16: TimeInterval] = [:]
    private var pending: [UInt16: [QueuedPacket]] = [:]

    private var packetsReceived = 0
    private var packetsForwarded = 0
    private var packetsQueuedInitially = 0
    private var packetsDropped = 0

    private let pendingTTL: TimeInterval
    private let maxPendingPerTarget: Int

    init(pendingTTL: TimeInterval = 15.0, maxPendingPerTarget: Int = 512) {
        self.pendingTTL = pendingTTL
        self.maxPendingPerTarget = maxPendingPerTarget
    }

    deinit {
        stop()
    }

    /// Starts the UDP relay on `preferredPort` (default `50000`), automatically falling back to an
    /// OS-assigned free port when `allowPortFallback == true` and `preferredPort` is already bound.
    @discardableResult
    func start(
        bindAddress: String = "0.0.0.0",
        preferredPort: Int32 = 50000,
        allowPortFallback: Bool = true
    ) throws -> Int32 {
        stop()
        guard preferredPort >= 0 && preferredPort <= 65535 else {
            throw RA2LobbyError.invalidConfiguration("UDP relay port out of valid range: \(preferredPort)")
        }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw RA2LobbyError.networkError("Failed to create UDP relay socket (errno=\(errno))")
        }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        func bindPort(_ port: Int32) -> Bool {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            if bindAddress == "0.0.0.0" || bindAddress.isEmpty {
                addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            } else {
                var parsed = in_addr()
                if bindAddress.withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 {
                    addr.sin_addr = parsed
                } else {
                    addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
                }
            }
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        if !bindPort(preferredPort) {
            if allowPortFallback && preferredPort != 0 && bindPort(0) {
                // Ephemeral fallback succeeded
            } else {
                let err = errno
                close(fd)
                throw RA2LobbyError.networkError("Failed to bind UDP relay port \(preferredPort) (errno=\(err))")
            }
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gsRC = withUnsafeMutablePointer(to: &actualAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &actualLen)
            }
        }
        guard gsRC == 0 else {
            close(fd)
            throw RA2LobbyError.networkError("Failed to read bound UDP relay socket port")
        }
        let port = Int32(UInt16(bigEndian: actualAddr.sin_port))

        lock.lock()
        sockFD = fd
        boundPort = port
        running = true
        clients.removeAll()
        clientPackets.removeAll()
        clientLastSeen.removeAll()
        pending.removeAll()
        packetsReceived = 0
        packetsForwarded = 0
        packetsQueuedInitially = 0
        packetsDropped = 0
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.receiveLoop(fd: fd)
        }
        thread.name = "RA2-UDP-Tunnel-Relay"
        thread.qualityOfService = .userInteractive
        workerThread = thread
        thread.start()
        return port
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let fd = sockFD
        sockFD = -1
        boundPort = 0
        lock.unlock()

        if fd >= 0 {
            close(fd)
        }
        if wasRunning {
            workerThread?.cancel()
        }
        workerThread = nil
    }

    func clearSessions() {
        lock.lock()
        clients.removeAll()
        clientPackets.removeAll()
        clientLastSeen.removeAll()
        pending.removeAll()
        lock.unlock()
    }

    func stats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        let pendingCount = pending.values.reduce(0) { $0 + $1.count }
        return Stats(
            isRunning: running,
            boundPort: boundPort,
            packetsReceived: packetsReceived,
            packetsForwarded: packetsForwarded,
            packetsQueuedInitially: packetsQueuedInitially,
            packetsDropped: packetsDropped,
            pendingPackets: pendingCount,
            registeredClientIds: clients.keys.sorted()
        )
    }

    private func receiveLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            lock.lock()
            let active = running && (sockFD == fd)
            lock.unlock()
            if !active { break }

            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &senderAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, base, rawBuf.count, 0, sa, &senderLen)
                    }
                }
            }

            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                    continue
                }
                break
            }

            let now = Date().timeIntervalSince1970
            if n < 4 {
                lock.lock()
                packetsReceived += 1
                packetsDropped += 1
                lock.unlock()
                continue
            }

            let srcId = (UInt16(buffer[0]) << 8) | UInt16(buffer[1])
            let dstId = (UInt16(buffer[2]) << 8) | UInt16(buffer[3])
            let packetData = Data(bytes: buffer, count: n)

            var outgoing: [(Data, sockaddr_in)] = []

            lock.lock()
            packetsReceived += 1
            if srcId != 0 {
                clients[srcId] = senderAddr
                clientPackets[srcId, default: 0] += 1
                clientLastSeen[srcId] = now
            }

            if dstId != 0 {
                if let targetAddr = clients[dstId] {
                    outgoing.append((packetData, targetAddr))
                    packetsForwarded += 1
                } else {
                    var queue = pending[dstId] ?? []
                    if queue.count < maxPendingPerTarget {
                        queue.append(QueuedPacket(timestamp: now, payload: packetData))
                        pending[dstId] = queue
                        packetsQueuedInitially += 1
                    } else {
                        packetsDropped += 1
                    }
                }
            }

            if srcId != 0, let flushed = pending.removeValue(forKey: srcId) {
                for item in flushed {
                    if now - item.timestamp <= pendingTTL {
                        outgoing.append((item.payload, senderAddr))
                        packetsForwarded += 1
                    } else {
                        packetsDropped += 1
                    }
                }
            }

            for key in Array(pending.keys) {
                guard let list = pending[key] else { continue }
                let kept = list.filter { now - $0.timestamp <= pendingTTL }
                packetsDropped += (list.count - kept.count)
                if kept.isEmpty {
                    pending.removeValue(forKey: key)
                } else if kept.count != list.count {
                    pending[key] = kept
                }
            }
            lock.unlock()

            for (payload, var dst) in outgoing {
                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    _ = withUnsafePointer(to: &dst) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }
}
