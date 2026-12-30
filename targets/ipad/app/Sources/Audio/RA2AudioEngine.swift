import AVFoundation

/// Pulls mixed stereo PCM from ra2_audio_render_frames into iPadOS CoreAudio
/// via AVAudioEngine + AVAudioSourceNode.
final class RA2AudioEngine {
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    /// Scratch buffer owned by the real-time render thread only.
    private var scratchInterleaved: [Int16] = Array(repeating: 0, count: 4096 * 2)
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning = false

    deinit {
        removeObservers()
    }

    func start() throws {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        // .playback (default mode): game audio should keep playing when the
        // Ring/Silent switch is set to silent, and should not be ducked or
        // routed like voice chat. .ambient would be silenced by the switch,
        // and .gameChat (the previous choice) applies voice-chat processing.
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setPreferredSampleRate(Double(ra2_audio_get_output_rate()))
        try session.setPreferredIOBufferDuration(0.010)
        try session.setActive(true)

        let sampleRate = Double(ra2_audio_get_output_rate())
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw NSError(domain: "RA2AudioEngine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unsupported audio format \(sampleRate) Hz stereo"
            ])
        }

        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            guard let self = self else {
                RA2AudioEngine.silence(abl, frames: frames)
                return noErr
            }

            let scale: Float = 1.0 / 32768.0
            let chunkCapacity = self.scratchInterleaved.count / 2
            var done = 0
            // Render in chunks no larger than the scratch buffer instead of
            // dropping the whole callback when the host asks for more frames.
            while done < frames {
                let chunk = min(chunkCapacity, frames - done)
                self.scratchInterleaved.withUnsafeMutableBufferPointer { buf in
                    if let base = buf.baseAddress {
                        ra2_audio_render_frames(base, UInt32(chunk))
                    }
                }
                if abl.count >= 2,
                   let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                   let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<chunk {
                        outL[done + i] = Float(self.scratchInterleaved[i * 2]) * scale
                        outR[done + i] = Float(self.scratchInterleaved[i * 2 + 1]) * scale
                    }
                } else if abl.count == 1,
                          let out = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                    // Interleaved stereo output.
                    for i in 0..<chunk {
                        out[(done + i) * 2] = Float(self.scratchInterleaved[i * 2]) * scale
                        out[(done + i) * 2 + 1] = Float(self.scratchInterleaved[i * 2 + 1]) * scale
                    }
                }
                done += chunk
            }
            return noErr
        }

        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            engine.detach(node)
            sourceNode = nil
            throw error
        }
        isRunning = true
        installObservers()
    }

    func stop() {
        removeObservers()
        guard isRunning else { return }
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
        isRunning = false
    }

    /// Re-activates the audio session and restarts AVAudioEngine if iPadOS
    /// stopped it during an interruption, route change, or backgrounding.
    func resumeIfNeeded() {
        guard isRunning, !engine.isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(true)
            try engine.start()
        } catch {
            // Audio stays muted until the next foreground/route recovery.
        }
    }

    private func installObservers() {
        removeObservers()
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            self?.handleInterruption(note)
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            self?.resumeIfNeeded()
        })

        observers.append(nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.resumeIfNeeded()
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isRunning else { return }
            self.stop()
            try? self.start()
        })
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        for obs in observers {
            nc.removeObserver(obs)
        }
        observers.removeAll()
    }

    private func handleInterruption(_ note: Notification) {
        guard isRunning,
              let info = note.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        switch type {
        case .began:
            if engine.isRunning {
                engine.pause()
            }
        case .ended:
            resumeIfNeeded()
        @unknown default:
            break
        }
    }

    private static func silence(_ abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        for buffer in abl {
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
        }
        _ = frames
    }
}
