import Foundation
import Observation
import PlatformKit

/// The composer's mic, like the one in the Claude and Codex apps: click it, speak, and the words appear in the
/// message as you go; click again (or press Return to send) when you're done. Speech is recognised on this Mac by
/// Apple's on-device model (macOS 26 or later); the audio never leaves it and nothing is recorded to disk.
@MainActor @Observable
final class Dictation {
    enum State: Equatable {
        case idle
        /// Asking for the microphone and loading the model.
        case starting
        /// Fetching the speech model for your language the first time.
        case downloading
        case listening
        /// Stopped listening; waiting for the last words.
        case finishing
    }

    private(set) var state: State = .idle
    /// The mic's loudness 0…1, for the level meter.
    private(set) var level: Double = 0
    /// Why dictation couldn't start or stopped early; cleared when it starts again.
    private(set) var problem: String? {
        didSet { if let problem { onProblem?(problem) } }
    }
    /// Told about each problem as it happens (the app shows it as a toast).
    var onProblem: (@MainActor (String) -> Void)?

    var isActive: Bool { state != .idle }

    static var isSupported: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    static let unsupported = "Dictation needs macOS 26 or later."

    private var transcript = DictationTranscript()
    private var onText: (@MainActor (String) -> Void)?
    private var session: AnyObject?
    /// Bumped by every start and cancel, so results from an earlier session are ignored.
    private var generation = 0

    /// Starts listening; `onText` gets everything heard so far each time it changes.
    func start(onText: @escaping @MainActor (String) -> Void) {
        guard state == .idle else { return }
        guard #available(macOS 26, *) else {
            problem = Self.unsupported
            return
        }
        problem = nil
        transcript = DictationTranscript()
        level = 0
        self.onText = onText
        state = .starting
        generation += 1
        let generation = generation
        Task { await begin(generation) }
    }

    @available(macOS 26, *)
    private func begin(_ generation: Int) async {
        do {
            let session = try await SpeechSession.start(
                downloading: { [weak self] in
                    if self?.generation == generation { self?.state = .downloading }
                },
                heard: { [weak self] text, isFinal in self?.heard(text, isFinal: isFinal, generation) },
                level: { [weak self] value in
                    if self?.generation == generation { self?.level = value }
                },
                ended: { [weak self] error in self?.stopped(by: error, generation) },
                interrupted: { [weak self] in self?.interrupted(generation) })
            guard self.generation == generation, state != .idle else {
                await session.cancel()   // cancelled while it was starting
                return
            }
            self.session = session
            state = .listening
        } catch {
            guard self.generation == generation else { return }
            problem = error.localizedDescription
            reset()
        }
    }

    /// Stops listening and waits for the last words to land in the message.
    func finish() async {
        switch state {
        case .idle, .finishing:
            return
        case .starting, .downloading:
            cancel()
        case .listening:
            state = .finishing
            if #available(macOS 26, *), let session = session as? SpeechSession { await session.finish() }
            reset()
        }
    }

    /// Stops at once; words not yet reported are dropped.
    func cancel() {
        guard state != .idle else { return }
        generation += 1
        if #available(macOS 26, *), let session = session as? SpeechSession {
            Task { await session.cancel() }
        }
        reset()
    }

    #if DEBUG
    /// For the debug snapshots: the listening look, without a microphone.
    func pretendListening(level: Double) {
        state = .listening
        self.level = level
    }

    func stopPretending() { reset() }
    #endif

    private func heard(_ text: String, isFinal: Bool, _ generation: Int) {
        guard generation == self.generation, let onText else { return }
        transcript.update(text, isFinal: isFinal)
        onText(transcript.text)
    }

    private func stopped(by error: Error, _ generation: Int) {
        guard generation == self.generation, state == .listening else { return }
        problem = "Dictation stopped: \(error.localizedDescription)"
        cancel()
    }

    /// The microphone changed (a headset connected, say): keep what was heard and say why it stopped.
    private func interrupted(_ generation: Int) {
        guard generation == self.generation, state == .listening else { return }
        Task {
            await finish()
            problem = DictationProblem.microphoneChanged.localizedDescription
        }
    }

    private func reset() {
        session = nil
        onText = nil
        level = 0
        state = .idle
    }
}
