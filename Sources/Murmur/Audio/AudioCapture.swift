import AVFoundation

/// Captures the default microphone and delivers mono 16-bit little-endian PCM
/// at the provider's sample rate, in ~100 ms chunks.
///
/// One long-lived instance: the engine is built and prepared up front (that is the
/// slow part, ~1 s), but only *started* while recording, so the mic indicator is
/// only on while the hotkey is held. All calls must come from the same serial queue.
final class AudioCapture {
    /// Called on the audio thread.
    var onChunk: ((Data) -> Void)?
    /// Normalised 0…1 input level, called on the audio thread.
    var onLevel: ((Float) -> Void)?

    private var engine = AVAudioEngine()
    private var engineStale = false
    private var configObserver: NSObjectProtocol?
    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var pending = Data()
    private let chunkBytes: Int
    private let lock = NSLock()

    init(sampleRate: Double) {
        targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        chunkBytes = Int(sampleRate / 10) * 2
        observeConfigurationChanges()
    }

    /// Builds the input graph ahead of time so `start()` is fast.
    func warmUp() {
        _ = engine.inputNode.outputFormat(forBus: 0)
        engine.prepare()
    }

    func start() throws {
        if engineStale { rebuildEngine() }
        lock.lock(); pending.removeAll(); lock.unlock()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, let converter = AVAudioConverter(from: inFormat, to: targetFormat) else {
            throw NSError(domain: "Murmur", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input available"])
        }
        self.converter = converter
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(inFormat.sampleRate / 20), format: inFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops the microphone and flushes any buffered audio through `onChunk`.
    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.prepare()
        lock.lock()
        let rest = pending
        pending.removeAll()
        lock.unlock()
        if !rest.isEmpty { onChunk?(rest) }
    }

    /// Input device changed (AirPods connected, etc.): rebuild before the next start.
    private func observeConfigurationChanges() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.engineStale = true }
    }

    private func rebuildEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()
        engineStale = false
        observeConfigurationChanges()
        warmUp()
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(buffer.frameLength))
            let db = 20 * log10(max(rms, 1e-7))
            onLevel?(min(max((db + 55) / 45, 0), 1))
        }

        guard let converter else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }

        let data = Data(bytes: samples, count: Int(out.frameLength) * 2)
        lock.lock()
        pending.append(data)
        var ready: [Data] = []
        while pending.count >= chunkBytes {
            ready.append(Data(pending.prefix(chunkBytes)))
            pending.removeFirst(chunkBytes)
        }
        lock.unlock()
        ready.forEach { onChunk?($0) }
    }
}
