import Foundation
@testable import BossCore

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("bosstest-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

final class FakeChannel: ChannelAPI, @unchecked Sendable {
    struct Call: Equatable { var path: String; var body: [String: String] }
    let calls = Box<[Call]>([])
    let sessionsSent = Box<[[String]]>([])
    let result = Box<PostResult>(.accepted(duplicate: false))
    let state = Box<ChannelState?>(nil)
    func record(_ p: String, _ b: [String: String]) -> PostResult { calls.mutate { $0.append(Call(path: p, body: b)) }; return result.value }
    func postUtterance(id: String, text: String, mode: String, lang: String?, sessions: [SessionInfo]) async -> PostResult {
        sessionsSent.mutate { $0.append(sessions.map(\.name)) }
        return record("/utterance", ["id": id, "text": text, "mode": mode, "lang": lang ?? ""])
    }
    func postAnswer(questionID: String, text: String) async -> PostResult { record("/answer", ["question_id": questionID, "text": text]) }
    func postUndo(utteranceID: String) async -> PostResult { record("/undo", ["utterance_id": utteranceID]) }
    func cancelRoute(routeID: String) async -> PostResult { record("/cancel_route", ["route_id": routeID]) }
    func getState(sessions: [SessionInfo]) async -> ChannelState? { state.value }
    func health() async -> Bool? { true }
    var paths: [String] { calls.value.map(\.path) }
}

final class FakeTranscriber: Transcriber, @unchecked Sendable {
    let text = Box<String>("payments: run the tests")
    let lang = Box<String?>("en")
    let fail = Box<Bool>(false)
    let calls = Box<Int>(0)
    let prompts = Box<[String]>([])
    let languages = Box<[String?]>([])
    /// Called inside transcribe, so tests can check what exists on disk at that moment.
    var onCall: (@Sendable () -> Void)?
    func transcribe(wav: Data, prompt: String, language: String?) async throws -> Transcript {
        calls.mutate { $0 += 1 }
        prompts.mutate { $0.append(prompt) }
        languages.mutate { $0.append(language) }
        onCall?()
        if fail.value { throw TranscriberError.http(500, "down") }
        return Transcript(text: text.value, lang: lang.value)
    }
}

@MainActor final class FakeSpeaker: Speaker {
    var spoken: [String] = []
    var stopped = 0
    /// Seconds each utterance takes (0 = instant); stop() ends the current one early.
    var duration: Double = 0
    private var cut = false
    func speak(_ text: String, lang: String?) async {
        spoken.append(text)
        guard duration > 0 else { return }
        cut = false
        var t = 0.0
        while t < duration && !cut { try? await Task.sleep(nanoseconds: 10_000_000); t += 0.01 }
    }
    func stop() { stopped += 1; cut = true }
}

@MainActor final class FakeSounds: SoundPlaying {
    var played: [SoundCue] = []
    func play(_ cue: SoundCue) { played.append(cue) }
}

@MainActor final class FakeRecorder: Recorder {
    var permission = "granted"
    /// Speech-shaped by default: 0.4 s of quiet room, then 0.6 s of voice.
    var samples: [Int16] = TestAudio.speech(quiet: 6400, voice: 9600)
    var starts = 0, stops = 0, cancels = 0
    var available = true
    var level: Double = 0
    /// The mic is open between start and stop/cancel, like the real engine.
    var open = false
    func start() -> Bool { guard available else { return false }; starts += 1; open = true; return true }
    func stop() -> [Int16] { stops += 1; open = false; return samples }
    func cancel() { cancels += 1; open = false }
}

@MainActor
struct Rig {
    let channel = FakeChannel()
    let transcriber = FakeTranscriber()
    let speaker = FakeSpeaker()
    let sounds = FakeSounds()
    let recorder = FakeRecorder()
    let outbox: Outbox
    let settings: BossSettings
    let engine: BossEngine
    let sleeps = Box<[Double]>([])

    init(sessions: [SessionInfo] = [SessionInfo(pid: 1, cwd: "/x/payments", name: "payments", status: "busy"),
                                    SessionInfo(pid: 2, cwd: "/x/gateway", name: "gateway", status: "idle")],
         telegram: TelegramFallback? = nil, sleep: ((Double) async -> Void)? = nil) {
        outbox = Outbox(dir: tempDir())
        let suite = "bosstest-" + UUID().uuidString
        settings = BossSettings(defaults: UserDefaults(suiteName: suite)!)
        let sl = sleeps
        let deps = BossDependencies(channel: channel, transcriber: transcriber, outbox: outbox,
                                    loadSessions: { sessions }, speaker: speaker, sounds: sounds, recorder: recorder,
                                    settings: settings, telegram: telegram,
                                    sleep: sleep ?? { d in sl.mutate { $0.append(d) }; await Task.yield() })
        engine = BossEngine(deps: deps)
        engine.refreshSessions()
    }
}

/// Wait until `cond` holds (for detached Tasks the engine spawns).
@MainActor func eventually(_ timeout: Double = 2, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return cond()
}


/// Synthetic audio for tests, written as plain loops (keeps the type checker fast).
enum TestAudio {
    /// Low pseudo-random room noise (rms ~0.007 of full scale): above the level floor, no speech in it.
    static func roomNoise(_ n: Int) -> [Int16] {
        var out = [Int16](repeating: 0, count: n)
        var x: UInt32 = 12345
        for i in 0..<n {
            x = x &* 1103515245 &+ 12345
            let v = Int((x >> 16) % 400) - 200
            out[i] = Int16(v)
        }
        return out
    }
    static func tone(_ n: Int, amp: Double = 8000, step: Double = 0.06) -> [Int16] {
        var out = [Int16](repeating: 0, count: n)
        for i in 0..<n { out[i] = Int16(amp * sin(Double(i) * step)) }
        return out
    }
    static func speech(quiet: Int, voice: Int, after: Int = 0) -> [Int16] {
        roomNoise(quiet) + tone(voice) + roomNoise(after)
    }
}
