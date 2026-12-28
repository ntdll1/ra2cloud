import AVFoundation

/// Pulls mixed stereo PCM from ra2_audio_render_frames into iPadOS CoreAudio
/// via AVAudioEngine + AVAudioSourceNode.
final class RA2AudioEngine {
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var scratchInterleaved: [Int16] = Array(repeating: 0, count: 4096 * 2)
    private(set) var isRunning = false

    func start() throws {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .gameChat, options: [.mixWithOthers])
        try session.setPreferredSampleRate(Double(ra2_audio_get_output_rate()))
        try session.setPreferredIOBufferDuration(0.010)
        try session.setActive(true)

        let sampleRate = Double(ra2_audio_get_output_rate())
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            return
        }

        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self = self else { return noErr }
            let frames = Int(frameCount)
            let needed = frames * 2
            if self.scratchInterleaved.count < needed {
                return noErr
            }

            self.scratchInterleaved.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    ra2_audio_render_frames(base, frameCount)
                }
            }

            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let scale: Float = 1.0 / 32768.0
            if abl.count >= 2,
               let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<frames {
                    outL[i] = Float(self.scratchInterleaved[i * 2]) * scale
                    outR[i] = Float(self.scratchInterleaved[i * 2 + 1]) * scale
                }
            }
            return noErr
        }

        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
        isRunning = false
    }
}
