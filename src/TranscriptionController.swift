import Foundation
import Combine
import AppKit

/// Glues audio capture to Whisper inference and publishes text for the UI.
///
/// Streaming strategy: system audio accumulates in a buffer. Every ~1.2 s the whole
/// unprocessed buffer is run through Whisper and shown as a live "partial" line.
/// When the speaker pauses (trailing silence) or the buffer reaches ~9 s, the text
/// is committed to the transcript and the consumed audio is dropped.
///
/// Shared state is guarded by bufferLock, the serial inference queue, or the main queue.
final class TranscriptionController: ObservableObject, @unchecked Sendable {
    enum Status: Equatable {
        case idle
        case loadingModel
        case starting
        case live
        case error(String)
    }

    /// One finished transcript line and who said it (a Teams participant
    /// name, or nil when no meeting app told us).
    struct Line: Equatable {
        var text: String
        var speaker: String?
    }

    @Published var committed: [Line] = []
    @Published var partial: String = ""
    @Published var partialSpeaker: String?

    /// Whole transcript including the live line, "Name: text" paragraphs; "" when empty.
    var transcriptText: String {
        let lines = committed + (partial.isEmpty ? [] : [Line(text: partial, speaker: partialSpeaker)])
        return lines.map { line in
            line.speaker.map { "\($0): \(line.text)" } ?? line.text
        }.joined(separator: "\n\n")
    }

    /// The transcript as Markdown: a dated heading, then each speaker's lines
    /// under their bold name. "" when empty.
    var transcriptMarkdown: String {
        let lines = committed + (partial.isEmpty ? [] : [Line(text: partial, speaker: partialSpeaker)])
        guard !lines.isEmpty else { return "" }
        let date = DateFormatter.localizedString(from: Date(), dateStyle: .long, timeStyle: .short)
        var md = "# Meeting transcript\n\n_\(date) · by Mimo_\n"
        for (i, line) in lines.enumerated() {
            if let name = line.speaker, i == 0 || lines[i - 1].speaker != name {
                md += "\n**\(name)**\n"
            }
            md += "\n\(line.text)\n"
        }
        return md
    }
    @Published var status: Status = .idle
    @Published var translateToEnglish: Bool =
        UserDefaults.standard.object(forKey: "translateToEnglish") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(translateToEnglish, forKey: "translateToEnglish")
            syncSettings()
        }
    }
    /// Spoken language code ("de", "fr", …) or "auto" to let Whisper detect it.
    @Published var language: String = UserDefaults.standard.string(forKey: "language") ?? "de" {
        didSet {
            UserDefaults.standard.set(language, forKey: "language")
            syncSettings()
        }
    }

    /// Copy of the settings for the inference queue, guarded by bufferLock. The
    /// queue must never block on the main thread: shutdown() waits for the queue
    /// from the main thread, so a main.sync there would deadlock on quit.
    private var settings = (translate: true, language: "de")

    private func syncSettings() {
        bufferLock.lock()
        settings = (translateToEnglish, language)
        bufferLock.unlock()
    }
    @Published var isRunning: Bool = false
    /// Short message shown at the top of the panel (e.g. while recording a shortcut).
    @Published var notice: String?

    private let capture = AudioCaptureManager()
    /// Empty until a model exists (first launch downloads one). Set them before
    /// calling start(); they're read on the inference queue afterwards.
    var translateModelPath: String
    var transcribeModelPath: String
    /// Engines cached by model path — EN and DE modes may use different models.
    private var engines: [String: WhisperEngine] = [:]

    private var buffer: [Float] = []
    private let bufferLock = NSLock()
    private var timer: DispatchSourceTimer?
    private let inferenceQueue = DispatchQueue(label: "mimo.inference", qos: .userInitiated)
    private var inferenceBusy = false
    /// Samples received since start; with buffer.count it gives each buffered
    /// sample an absolute position. Guarded by bufferLock.
    private var totalSamples = 0
    /// Who Teams showed as speaking, stamped with the audio position at the
    /// time. Guarded by bufferLock.
    private var speakerTrack: [(at: Int, names: [String])] = []
    private var speakerTimer: DispatchSourceTimer?
    private let speakerQueue = DispatchQueue(label: "mimo.speakers", qos: .utility)

    private let sampleRate = 16000
    private var minSamples: Int { sampleRate * 3 / 2 }        // 1.5 s before first run
    private var splitSamples: Int { sampleRate * 5 }          // after 5 s, commit finished sentences
    private var hardCommitSamples: Int { sampleRate * 20 }    // never-pausing speaker: cut at 20 s
    private var silenceCommitSamples: Int { sampleRate * 5 / 2 } // pause-commit needs ≥ 2.5 s
    private let silenceRMS: Float = 0.0045

    init(translateModelPath: String, transcribeModelPath: String) {
        self.translateModelPath = translateModelPath
        self.transcribeModelPath = transcribeModelPath
        settings = (translateToEnglish, language)

        capture.onSamples = { [weak self] samples in
            guard let self else { return }
            self.bufferLock.lock()
            self.buffer.append(contentsOf: samples)
            self.totalSamples += samples.count
            // Hard safety cap: never hold more than 30 s of audio.
            let cap = self.sampleRate * 30
            if self.buffer.count > cap {
                self.buffer.removeFirst(self.buffer.count - cap)
            }
            self.bufferLock.unlock()
        }
        capture.onError = { [weak self] message in
            DispatchQueue.main.async {
                self?.status = .error(message)
                self?.isRunning = false
            }
        }
    }

    /// Loads (or returns the cached) engine for the current mode.
    /// Must be called on the inference queue.
    private func engineFor(translate: Bool) -> WhisperEngine? {
        let path = translate ? translateModelPath : transcribeModelPath
        if let cached = engines[path] { return cached }

        DispatchQueue.main.async { self.status = .loadingModel }
        guard let e = WhisperEngine(modelPath: path) else {
            DispatchQueue.main.async {
                self.status = .error("Could not load model at \(path)")
            }
            return nil
        }
        engines[path] = e
        DispatchQueue.main.async {
            if self.isRunning { self.status = .live }
        }
        return e
    }

    func start() {
        guard !isRunning, !translateModelPath.isEmpty else { return }
        let translate = translateToEnglish
        status = .loadingModel

        inferenceQueue.async { [weak self] in
            guard let self else { return }
            guard self.engineFor(translate: translate) != nil else { return }
            DispatchQueue.main.async { self.status = .starting }

            Task {
                do {
                    try await self.capture.start()
                    DispatchQueue.main.async {
                        self.isRunning = true
                        self.status = .live
                        self.startTimer()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.status = .error(Self.friendlyCaptureError(error))
                    }
                }
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        speakerTimer?.cancel()
        speakerTimer = nil
        Task { await capture.stop() }
        bufferLock.lock()
        buffer.removeAll()
        bufferLock.unlock()
        isRunning = false
        status = .idle
        commitPartial()
    }

    private func commitPartial() {
        guard !partial.isEmpty else { return }
        committed.append(Line(text: partial, speaker: partialSpeaker))
        partial = ""
        partialSpeaker = nil
    }

    /// Frees the Whisper models. Must run before the app exits: ggml aborts
    /// (crash on quit) if GPU resources are still allocated at exit.
    func shutdown() {
        stop()
        inferenceQueue.sync { engines.removeAll() }  // waits for any running inference
    }

    func clear() {
        committed.removeAll()
        partial = ""
        partialSpeaker = nil
    }

    // MARK: - Inference loop

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: inferenceQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        // Speaker names come from Teams via Accessibility: ask once if Teams is installed.
        if !TeamsSpeakers.isTrusted,
           NSWorkspace.shared.urlForApplication(withBundleIdentifier: TeamsSpeakers.bundleID) != nil {
            TeamsSpeakers.requestAccess()
        }
        // Ask Teams who is talking ~3× a second; each check takes ~0.2 s.
        let s = DispatchSource.makeTimerSource(queue: speakerQueue)
        s.schedule(deadline: .now(), repeating: 0.3)
        s.setEventHandler { [weak self] in
            guard let self, let names = TeamsSpeakers.speaking() else { return }
            self.bufferLock.lock()
            self.speakerTrack.append((self.totalSamples, names))
            // Keep only what still overlaps buffered audio.
            let oldest = self.totalSamples - self.buffer.count
            self.speakerTrack.removeAll { $0.at < oldest - self.sampleRate }
            self.bufferLock.unlock()
        }
        s.resume()
        speakerTimer = s
    }

    /// The participant Teams showed speaking most often while the audio at
    /// absolute positions `range` was playing.
    private func speaker(in range: Range<Int>) -> String? {
        bufferLock.lock()
        let hits = speakerTrack.filter { range.contains($0.at) }.flatMap(\.names)
        bufferLock.unlock()
        return Dictionary(hits.map { ($0, 1) }, uniquingKeysWith: +)
            .max { $0.value < $1.value }?.key
    }

    private func tick() {
        guard !inferenceBusy else { return }
        bufferLock.lock()
        let (translate, language) = settings
        let window = buffer
        let windowStart = totalSamples - buffer.count
        bufferLock.unlock()

        guard let engine = engineFor(translate: translate) else { return }

        guard window.count >= minSamples else { return }

        let trailing = Array(window.suffix(sampleRate * 7 / 10)) // last 0.7 s
        let trailingSilent = Self.rms(trailing) < silenceRMS
        let wholeWindowSilent = Self.rms(window) < silenceRMS

        // Pure silence: don't waste GPU cycles, just trim the buffer.
        if wholeWindowSilent {
            consume(window.count - sampleRate / 4)
            DispatchQueue.main.async { self.commitPartial() }
            return
        }

        inferenceBusy = true
        let segments = engine.run(samples: window, translate: translate, language: language)
        inferenceBusy = false

        let step = plan(segments: segments, windowCount: window.count, trailingSilent: trailingSilent)
        if step.consume > 0 { consume(step.consume) }
        // The committed text came from the consumed audio, the live line from the rest.
        let cut = windowStart + step.consume
        let line = step.commit.map { Line(text: $0, speaker: speaker(in: windowStart..<cut)) }
        let live = step.partial.isEmpty ? nil
            : speaker(in: cut..<windowStart + window.count)
        DispatchQueue.main.async {
            // Skip exact repeats — a stuck Whisper sometimes emits the same line twice.
            if let line, line.text != self.committed.last?.text { self.committed.append(line) }
            if self.committed.count > 300 {
                self.committed.removeFirst(self.committed.count - 300)
            }
            self.partial = step.partial
            self.partialSpeaker = live
        }
    }

    /// Decides what to commit to the transcript, how much audio to drop, and
    /// what stays as the live line.
    /// - Speaker paused → commit everything.
    /// - Long stretch without a pause → commit the sentences Whisper has already
    ///   finished and keep the unfinished rest live, so lines end at sentence
    ///   boundaries instead of mid-sentence.
    /// - Hard cap reached (non-stop talking) → commit everything regardless.
    func plan(segments: [WhisperEngine.Segment], windowCount: Int,
              trailingSilent: Bool) -> (commit: String?, consume: Int, partial: String) {
        func clean(_ segs: ArraySlice<WhisperEngine.Segment>) -> String {
            segs.map(\.text).filter { !HallucinationFilter.isFake($0) }.joined(separator: " ")
        }
        let all = clean(segments[...])

        if windowCount >= hardCommitSamples ||
           (trailingSilent && windowCount >= silenceCommitSamples && !segments.isEmpty) {
            return (all.isEmpty ? nil : all, windowCount, "")
        }
        // Split only after a segment that ends a sentence (Whisper's other segment
        // breaks can fall mid-sentence), and only where the next segment's
        // timestamp is plausible — a bad one would drop or repeat audio.
        if windowCount >= splitSamples,
           let cut = segments.indices.dropLast().last(where: {
               segments[$0].text.last.map { ".?!…".contains($0) } ?? false
           }) {
            let next = segments[cut + 1].start
            if next >= sampleRate && next < windowCount {
                let done = clean(segments[...cut])
                return (done.isEmpty ? nil : done, next, clean(segments[(cut + 1)...]))
            }
        }
        return (nil, 0, all)
    }

    /// Drops the first `count` samples from the shared buffer.
    private func consume(_ count: Int) {
        bufferLock.lock()
        buffer.removeFirst(min(count, buffer.count))
        bufferLock.unlock()
    }

    private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var acc: Float = 0
        for s in samples { acc += s * s }
        return (acc / Float(samples.count)).squareRoot()
    }

    private static func friendlyCaptureError(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" || ns.code == -3801 {
            return "Screen & audio recording permission needed. Open System Settings → Privacy & Security → Screen & System Audio Recording, enable Mimo, then press Start again."
        }
        return ns.localizedDescription
    }
}
