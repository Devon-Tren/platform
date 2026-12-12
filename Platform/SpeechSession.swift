import AVFoundation
import Speech

/// Why dictation couldn't start.
enum DictationProblem: LocalizedError {
    case microphoneDenied
    case noMicrophone
    case languageUnsupported(String)
    case noAudioFormat
    case microphoneChanged

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Platform can't use the microphone. Allow it in System Settings → Privacy & Security → Microphone, then try again."
        case .noMicrophone: "No microphone found."
        case .languageUnsupported(let language): "On-device dictation doesn't support \(language) yet."
        case .noAudioFormat: "The microphone's audio can't be read by the dictation model."
        case .microphoneChanged: "The microphone changed, so dictation stopped. What it heard is kept."
        }
    }
}

/// One stretch of listening: the microphone feeds Apple's on-device speech model (`SpeechAnalyzer` with a
/// `SpeechTranscriber`), which reports what it hears as it goes. Nothing is sent off this Mac. `SpeechTranscriber`
/// rather than `DictationTranscriber`: on the same recordings it punctuated and got the words right ("mic button",
/// "loud flag") where the dictation model didn't.
@available(macOS 26, *)
@MainActor
final class SpeechSession {
    /// The speech model for this Mac's language, ready to analyse audio in `format`.
    struct Model {
        let transcriber: SpeechTranscriber
        let analyzer: SpeechAnalyzer
        let format: AVAudioFormat
    }

    private let engine: AVAudioEngine
    private let model: Model
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let levels: AsyncStream<Double>.Continuation
    private var results: Task<Void, Never>?
    private var levelUpdates: Task<Void, Never>?
    private var deviceChanges: Task<Void, Never>?

    /// Asks for the microphone, makes sure the speech model for your language is on this Mac (`downloading` is
    /// called when it has to be fetched first), then listens. `heard` gets each result (the phrase so far, and
    /// whether the model has settled on it), `level` the mic's loudness 0…1, `ended` an error that stopped it, and
    /// `interrupted` is called when the microphone changes under it (the audio engine stops by itself then).
    static func start(downloading: @escaping @MainActor () -> Void,
                      heard: @escaping @MainActor (String, Bool) -> Void,
                      level: @escaping @MainActor (Double) -> Void,
                      ended: @escaping @MainActor (Error) -> Void,
                      interrupted: @escaping @MainActor () -> Void) async throws -> SpeechSession {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw DictationProblem.microphoneDenied }
        default: throw DictationProblem.microphoneDenied
        }
        let engine = AVAudioEngine()
        let microphone = engine.inputNode.outputFormat(forBus: 0)
        guard microphone.sampleRate > 0, microphone.channelCount > 0 else { throw DictationProblem.noMicrophone }
        let model = try await prepareModel(for: microphone, downloading: downloading)
        let session = SpeechSession(engine: engine, model: model)
        try await session.listen(microphone: microphone, heard: heard, level: level, ended: ended)
        session.deviceChanges = Task { @MainActor [weak engine] in
            for await _ in NotificationCenter.default.notifications(named: .AVAudioEngineConfigurationChange, object: engine) {
                interrupted()
                return
            }
        }
        return session
    }

    /// The speech model for the Mac's language, downloaded the first time, with the audio format it wants
    /// (as close to `audio` as it accepts).
    static func prepareModel(for audio: AVAudioFormat?, downloading: @MainActor () -> Void) async throws -> Model {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            let name = Locale.current.localizedString(forIdentifier: Locale.current.identifier) ?? Locale.current.identifier
            throw DictationProblem.languageUnsupported(name)
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults],
                                            attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            downloading()
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: audio) else {
            throw DictationProblem.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: format)
        return Model(transcriber: transcriber, analyzer: analyzer, format: format)
    }

    private init(engine: AVAudioEngine, model: Model) {
        self.engine = engine
        self.model = model
        (inputStream, input) = AsyncStream<AnalyzerInput>.makeStream()
        (levelStream, levels) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    private let inputStream: AsyncStream<AnalyzerInput>
    private let levelStream: AsyncStream<Double>

    private func listen(microphone: AVAudioFormat, heard: @escaping @MainActor (String, Bool) -> Void,
                        level: @escaping @MainActor (Double) -> Void, ended: @escaping @MainActor (Error) -> Void) async throws {
        let transcriber = model.transcriber
        results = Task { @MainActor in
            do {
                for try await result in transcriber.results { heard(String(result.text.characters), result.isFinal) }
            } catch is CancellationError {
            } catch {
                ended(error)
            }
        }
        let levelStream = levelStream
        levelUpdates = Task { @MainActor in
            for await value in levelStream { level(value) }
        }
        try await model.analyzer.start(inputSequence: inputStream)
        let feed = try AudioFeed(from: microphone, to: model.format, input: input, levels: levels)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: microphone, block: feed.tapBlock())
        engine.prepare()
        do {
            try engine.start()
        } catch {
            await cancel()
            throw error
        }
    }

    /// Stops listening and waits for the model to settle on the last words.
    func finish() async {
        stopAudio()
        try? await model.analyzer.finalizeAndFinishThroughEndOfInput()
        await results?.value
        levelUpdates?.cancel()
    }

    /// Stops at once; anything not yet reported is dropped.
    func cancel() async {
        stopAudio()
        results?.cancel()
        levelUpdates?.cancel()
        await model.analyzer.cancelAndFinishNow()
    }

    private func stopAudio() {
        deviceChanges?.cancel()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        input.finish()
        levels.finish()
    }
}

/// Takes the microphone's buffers on the audio thread, converts them to the model's format and passes them on,
/// with the loudness of each for the level meter. Only ever used from that one thread, one buffer at a time.
@available(macOS 26, *)
final class AudioFeed: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let levels: AsyncStream<Double>.Continuation?

    init(from source: AVAudioFormat, to format: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation,
         levels: AsyncStream<Double>.Continuation?) throws {
        if source == format {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: source, to: format) else { throw DictationProblem.noAudioFormat }
            converter.primeMethod = .none
            self.converter = converter
        }
        self.format = format
        self.input = input
        self.levels = levels
    }

    /// The block the input node calls with each buffer. Made here, outside any actor, because it runs on the audio thread.
    func tapBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in push(buffer) }
    }

    func push(_ buffer: AVAudioPCMBuffer) {
        levels?.yield(Self.loudness(of: buffer))
        guard let converter else {
            input.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        let source = SourceBuffer(buffer)
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outcome in
            guard let next = source.take() else {
                outcome.pointee = .noDataNow
                return nil
            }
            outcome.pointee = .haveData
            return next
        }
        if status != .error, converted.frameLength > 0 { input.yield(AnalyzerInput(buffer: converted)) }
    }

    /// The buffer handed to the converter once per call.
    private final class SourceBuffer: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func take() -> AVAudioPCMBuffer? {
            defer { buffer = nil }
            return buffer
        }
    }

    /// Loudness 0…1 from the first channel's RMS: about -55 dB is silence, -10 dB loud speech.
    static func loudness(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = channels[0]
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count { sum += samples[index] * samples[index] }
        let rms = (sum / Float(count)).squareRoot()
        let decibels = 20 * log10(max(rms, 1e-7))
        return Double(min(max((decibels + 55) / 45, 0), 1))
    }
}
