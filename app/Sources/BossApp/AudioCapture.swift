import AVFoundation
import BossCore

/// Audio-thread side: converts mic buffers to 16 kHz mono Int16 and accumulates the active
/// recording. The pre-roll only bridges an engine restart mid-recording; it is emptied when the mic closes. Not main-actor bound (the tap runs on a realtime thread).
final class AudioPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var preRoll = PreRollBuffer()
    private var acc: RecordingAccumulator?
    private var _level: Double = 0
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    /// Native-format buffers while recording (for the live on-device recognizer).
    var onRecordingBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?

    func configure(input: AVAudioFormat) {
        converter = AVAudioConverter(from: input, to: outFormat)
    }

    func process(_ buf: AVAudioPCMBuffer) {
        guard let conv = converter else { return }
        let ratio = 16_000 / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, let ch = out.int16ChannelData else { return }
        let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        let rms = AudioLevel.rms(samples)
        lock.lock()
        preRoll.append(samples)
        acc?.append(samples)
        let recording = acc != nil
        _level = AudioLevel.meter(rms)
        lock.unlock()
        if recording { onRecordingBuffer?(buf) }
    }

    func begin() { lock.lock(); acc = RecordingAccumulator(preRoll: preRoll.snapshot(), maxSeconds: 180); lock.unlock() }
    func end() -> [Int16] { lock.lock(); defer { acc = nil; lock.unlock() }; return acc?.samples ?? [] }
    func discard() { lock.lock(); acc = nil; lock.unlock() }
    var level: Double { lock.lock(); defer { lock.unlock() }; return _level }
    /// The mic closed: nothing heard before the next recording may leak into it.
    func reset() { lock.lock(); acc = nil; preRoll.clear(); _level = 0; lock.unlock() }
}

/// Real microphone. The engine (and with it the macOS orange mic indicator) runs only while a
/// recording is open: it starts on Talk and stops when the recording ends or is cancelled.
@MainActor
final class AudioCapture: Recorder {
    private let engine = AVAudioEngine()
    let pipe = AudioPipe()
    private var running = false
    private var configObserver: NSObjectProtocol?
    var onPermissionGranted: (() -> Void)?

    var permission: String {
        // Tests and demos that inject audio switch the microphone off entirely.
        if ProcessInfo.processInfo.environment["BOSS_NO_MIC"] == "1" { return "denied" }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "granted"
        case .denied, .restricted: return "denied"
        default: return "undetermined"
        }
    }

    /// Watches for device changes. Never opens the mic and never prompts.
    func prepare() {
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartEngine() }
        }
    }

    /// A device change mid-recording: reopen on the new device and keep what was captured so far.
    private func restartEngine() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        startEngine()
    }

    @discardableResult
    func startEngine() -> Bool {
        if running { return true }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return false }
        pipe.configure(input: fmt)
        installTap(input, fmt)
        engine.prepare()
        do { try engine.start(); running = true } catch {
            input.removeTap(onBus: 0)
            NSLog("Boss: audio engine failed: \(error)")
            return false
        }
        return true
    }

    private nonisolated func installTap(_ input: AVAudioInputNode, _ fmt: AVAudioFormat) {
        let pipe = self.pipe
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in pipe.process(buf) }
    }

    func start() -> Bool {
        switch permission {
        case "granted":
            pipe.reset()
            guard startEngine() else { return false }
            pipe.begin()
            return true
        case "undetermined":
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { self.onPermissionGranted?() }
                }
            }
            return false
        default:
            return false
        }
    }

    private func stopEngine() {
        if running {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            running = false
        }
        pipe.reset()
    }

    func stop() -> [Int16] { let samples = pipe.end(); stopEngine(); return samples }
    func cancel() { stopEngine() }
    var isCapturing: Bool { running }
    var level: Double { running ? pipe.level : 0 }
}
