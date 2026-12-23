import AVFoundation
import Foundation
import FluidAudio
import MediaPlayer
import NaturalLanguage
import ReadiumShared

/// PROTOTYPE: Kokoro voice read inside the reader. Heart voice, 1.0x only.
/// Purpose is testing background playback survival, gaps and heat on device.
/// No settings, stats, per-book voice or sentence highlight yet.
///
/// A singleton so playback keeps going after leaving the reader screen.
@MainActor
final class VoiceReadPrototype: ObservableObject {
    static let shared = VoiceReadPrototype()

    enum State: Equatable {
        case idle
        case downloading
        case playing
        case paused
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var bookID: String?
    /// Where the voice currently is, for page flipping. Published as each
    /// chunk starts playing (and kept current while backgrounded, so the
    /// reader can jump here when it reappears).
    @Published private(set) var position: VoicePosition?

    struct VoicePosition: Equatable {
        var href: String
        var mediaType: String
        /// 0...1 through the resource's extracted text (approximate).
        var progression: Double
        var text: String
        /// Monotonic counter so equal-looking positions still publish.
        var sequence: Int
    }

    /// One synthesis unit: consecutive sentences merged to at most ~200
    /// chars so prosody stays continuous. FluidAudio's staged pipeline
    /// has no 5-second window (510-phoneme / 50s caps), so the old
    /// 64-char cap for speech-swift's kokoro_5s is gone.
    private struct Chunk {
        var text: String
        /// Character offsets in the chapter's extracted text.
        var startOffset: Int
        var endOffset: Int
    }

    /// FluidAudio English bundle: 7 ANE stages (~82 MB) + G2P + Misaki
    /// lexicon (~10 MB) + voice pack. Approximate, for the prompt.
    static let modelDownloadSizeMB = 100
    /// New key for the new engine, so the download prompt shows again
    /// instead of silently fetching a different model bundle.
    private static let downloadedDefaultsKey = "voiceReadFluidAudioModelDownloaded"
    private static let voice = "af_heart"
    private static let sampleRate = 24_000.0
    /// Chunks synthesized ahead of the one playing.
    private static let bufferAhead = 5
    /// Chunks that must be scheduled before playback (re)starts, so a
    /// slow synthesis can't starve the queue right after pressing play.
    private static let prebufferCount = 3

    var isModelDownloaded: Bool {
        UserDefaults.standard.bool(forKey: Self.downloadedDefaultsKey)
    }

    var failureMessage: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    private let engine = KokoroEngine()
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var audioConfigured = false

    private var publication: Publication?
    private var bookTitle = ""
    private var chapterTitle = ""
    private var language = "en"
    private var resourceIndex = 0
    private var resourceHref = ""
    private var resourceMediaType = "application/xhtml+xml"
    private var chapterCharCount = 0
    private var chunks: [Chunk] = []
    private var nextIndex = 0
    private var currentIndex = 0
    private var scheduledIndices: [Int] = []
    private var durations: [Int: Double] = [:]
    private var chapterElapsed: Double = 0
    private var generation = 0
    private var producerTask: Task<Void, Never>?
    /// False until the prebuffer threshold is met for this generation.
    private var playbackStarted = false
    private var positionSequence = 0
    /// Producer waits here instead of polling when the buffer is full or
    /// the chapter is draining; resumed when a chunk finishes or on
    /// restart/stop.
    private var producerWaiters: [CheckedContinuation<Void, Never>] = []

    private init() {
        configureRemoteCommands()
        NotificationCenter.default.addObserver(
            self, selector: #selector(audioInterrupted(_:)),
            name: AVAudioSession.interruptionNotification, object: nil
        )
    }

    // MARK: Model

    /// Downloads (first time) and loads the Kokoro model.
    func prepareModel() async {
        guard state != .downloading else { return }
        let wasIdle = state == .idle || failureMessage != nil
        if wasIdle { state = .downloading }
        do {
            try await engine.load(voice: Self.voice)
            UserDefaults.standard.set(true, forKey: Self.downloadedDefaultsKey)
            if wasIdle { state = .idle }
        } catch {
            state = .failed("Voice model failed to load: \(error.localizedDescription)")
        }
    }

    func clearFailure() {
        if failureMessage != nil { state = .idle }
    }

    // MARK: Playback

    /// Starts reading the chapter at `href`, from roughly `progression`
    /// (0...1 through that chapter's text), then rolls into later chapters.
    func start(bookID: String, bookTitle: String, chapterTitle: String?, language: String,
               publication: Publication, href: AnyURL, progression: Double) async {
        stopPlayback(clearNowPlaying: false)
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.chapterTitle = chapterTitle ?? ""
        self.language = language
        self.publication = publication
        let order = publication.readingOrder
        resourceIndex = order.firstIndex { $0.url().removingFragment() == href.removingFragment() } ?? 0

        await prepareModel()
        guard failureMessage == nil else { return }
        guard await loadChapter(at: resourceIndex, progression: progression) else {
            state = .failed("No readable text found in this chapter.")
            return
        }
        do {
            try configureAudioSession()
        } catch {
            state = .failed("Audio session failed: \(error.localizedDescription)")
            return
        }
        state = .playing
        updateNowPlaying()
        startProducer()
    }

    func togglePlayPause() {
        switch state {
        case .playing: pause()
        case .paused: resume()
        default: break
        }
    }

    func pause() {
        guard state == .playing else { return }
        playerNode.pause()
        state = .paused
        updateNowPlaying()
    }

    func resume() {
        guard state == .paused else { return }
        try? configureAudioSession()
        state = .playing
        // If still prebuffering, schedule() starts the node once enough
        // chunks are queued.
        if playbackStarted { playerNode.play() }
        updateNowPlaying()
    }

    /// Jumps roughly 30 seconds of speech by chunk count.
    func skip(seconds: Double) {
        guard state == .playing || state == .paused, !chunks.isEmpty else { return }
        let average = durations.isEmpty
            ? 12.0
            : durations.values.reduce(0, +) / Double(durations.count)
        let jump = max(1, Int((abs(seconds) / max(average, 0.5)).rounded()))
        let target = min(max(currentIndex + (seconds >= 0 ? jump : -jump), 0), chunks.count - 1)
        guard target != currentIndex else { return }
        chapterElapsed = max(0, chapterElapsed + seconds)
        restart(from: target)
    }

    private func restart(from index: Int) {
        generation += 1
        producerTask?.cancel()
        wakeProducer()
        playerNode.stop()
        scheduledIndices = []
        playbackStarted = false
        nextIndex = index
        currentIndex = index
        publishPosition(chunkIndex: index)
        updateNowPlaying()
        startProducer()
    }

    private func stopPlayback(clearNowPlaying: Bool) {
        generation += 1
        producerTask?.cancel()
        producerTask = nil
        wakeProducer()
        if audioConfigured { playerNode.stop() }
        scheduledIndices = []
        chunks = []
        durations = [:]
        chapterElapsed = 0
        playbackStarted = false
        position = nil
        if clearNowPlaying {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func finishBook() {
        stopPlayback(clearNowPlaying: true)
        bookID = nil
        state = .idle
    }

    // MARK: Producer

    private func startProducer() {
        let gen = generation
        producerTask = Task { [weak self] in
            await self?.produce(generation: gen)
        }
    }

    /// Synthesizes chunks ahead into the player node queue. Runs while
    /// backgrounded as long as audio is playing (audio background mode).
    private func produce(generation gen: Int) async {
        while !Task.isCancelled, gen == generation {
            if nextIndex >= chunks.count {
                if !scheduledIndices.isEmpty {
                    await waitForSlot(generation: gen)
                    continue
                }
                // Chapter done: roll into the next readable resource.
                guard await loadChapter(at: resourceIndex + 1, progression: 0) else {
                    if gen == generation { finishBook() }
                    return
                }
                updateNowPlaying()
                continue
            }
            guard scheduledIndices.count < Self.bufferAhead else {
                await waitForSlot(generation: gen)
                continue
            }
            let index = nextIndex
            nextIndex += 1
            let text = Self.normalized(chunks[index].text)
            do {
                let samples = try await engine.synthesize(text: text, voice: Self.voice, language: language)
                guard gen == generation, !Task.isCancelled else { return }
                schedule(samples: samples, chunkIndex: index, generation: gen)
            } catch {
                guard gen == generation else { return }
                state = .failed("Voice synthesis failed: \(error.localizedDescription)")
                return
            }
        }
    }

    /// Suspends until a chunk finishes or playback restarts/stops. A short
    /// timeout guards against a missed wakeup stalling synthesis forever.
    private func waitForSlot(generation gen: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            producerWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.wakeProducer()
            }
        }
    }

    private func wakeProducer() {
        let waiters = producerWaiters
        producerWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func schedule(samples rawSamples: [Float], chunkIndex: Int, generation gen: Int) {
        var samples = Self.trimmedSilence(rawSamples)
        guard !samples.isEmpty else { return }
        // Trimming removed the model's trailing dead air, which also
        // removed the sentence pause. Put back an explicit pause sized
        // by the chunk's ending punctuation, so periods breathe longer
        // than commas. Appended before buffering, so durations include it.
        let chunkText = chunks.indices.contains(chunkIndex) ? chunks[chunkIndex].text : ""
        samples.append(contentsOf: repeatElement(0, count: Self.pauseSampleCount(after: chunkText)))
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: samples.count)
            }
        }
        durations[chunkIndex] = Double(samples.count) / Self.sampleRate
        scheduledIndices.append(chunkIndex)
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.chunkFinished(chunkIndex, generation: gen)
            }
        }
        // Prebuffer: hold playback until enough chunks are queued (or the
        // chapter has no more), so one slow synthesis can't cause a gap.
        if !playbackStarted,
           scheduledIndices.count >= Self.prebufferCount || nextIndex >= chunks.count {
            playbackStarted = true
            publishPosition(chunkIndex: scheduledIndices.first ?? chunkIndex)
        }
        if playbackStarted, state == .playing, !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func chunkFinished(_ index: Int, generation gen: Int) {
        guard gen == generation else { return }
        scheduledIndices.removeAll { $0 == index }
        chapterElapsed += durations[index] ?? 0
        currentIndex = scheduledIndices.first ?? nextIndex
        if let next = scheduledIndices.first {
            publishPosition(chunkIndex: next)
        }
        wakeProducer()
        updateNowPlaying()
    }

    private func publishPosition(chunkIndex: Int) {
        guard chunks.indices.contains(chunkIndex), chapterCharCount > 0 else { return }
        positionSequence += 1
        position = VoicePosition(
            href: resourceHref,
            mediaType: resourceMediaType,
            progression: min(max(Double(chunks[chunkIndex].startOffset) / Double(chapterCharCount), 0), 1),
            text: chunks[chunkIndex].text,
            sequence: positionSequence
        )
    }

    /// Kokoro chunk outputs carry dead air at both ends; back-to-back that
    /// reads as stutter. Trim below-threshold samples, keeping ~30ms pad.
    private static func trimmedSilence(_ samples: [Float]) -> [Float] {
        let threshold: Float = 0.008
        let pad = Int(sampleRate * 0.03)
        guard let first = samples.firstIndex(where: { abs($0) > threshold }),
              let last = samples.lastIndex(where: { abs($0) > threshold })
        else { return samples }
        let start = max(0, first - pad)
        let end = min(samples.count, last + 1 + pad)
        return Array(samples[start..<end])
    }

    /// Silence to append after a chunk, sized by its ending punctuation:
    /// sentence ends pause longest, clause punctuation shorter, anything
    /// else (word-boundary split) just enough to not run together.
    private static func pauseSampleCount(after text: String) -> Int {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.last, "\"'\u{201D}\u{2019})]}\u{00BB}".contains(last) {
            trimmed.removeLast()
        }
        let seconds: Double
        if trimmed.hasSuffix("...") || trimmed.hasSuffix("\u{2026}") {
            seconds = 0.35
        } else {
            switch trimmed.last {
            case ".", "?", "!": seconds = 0.35
            case ",", ";", ":": seconds = 0.15
            default: seconds = 0.08
            }
        }
        return Int(sampleRate * seconds)
    }

    // MARK: Chapter text

    /// Loads chunks for the reading-order resource at or after `index`,
    /// skipping resources with no text. Returns false at the end of the book.
    private func loadChapter(at index: Int, progression: Double) async -> Bool {
        guard let publication else { return false }
        let order = publication.readingOrder
        var candidate = index
        while candidate < order.count {
            let link = order[candidate]
            if let text = await extractText(from: link, in: publication) {
                let split = Self.chunks(in: text)
                if !split.isEmpty {
                    resourceIndex = candidate
                    resourceHref = link.url().removingFragment().string
                    resourceMediaType = (link.mediaType ?? .xhtml).string
                    chapterCharCount = text.count
                    chunks = split
                    durations = [:]
                    chapterElapsed = 0
                    // Start at the chunk containing the progression offset.
                    let targetOffset = Int(min(max(progression, 0), 1) * Double(text.count))
                    let start = split.lastIndex { $0.startOffset <= targetOffset } ?? 0
                    nextIndex = start
                    currentIndex = start
                    if let title = link.title, !title.isEmpty { chapterTitle = title }
                    // Chapter rollover: flip the reader to the new chapter
                    // now, not after its first chunk finishes.
                    if state == .playing || state == .paused {
                        publishPosition(chunkIndex: start)
                    }
                    return true
                }
            }
            candidate += 1
        }
        return false
    }

    private func extractText(from link: Link, in publication: Publication) async -> String? {
        let mediaType = link.mediaType ?? .xhtml
        if mediaType.isBitmap || mediaType == .svg { return nil }
        guard let resource = publication.get(link),
              let data = try? await resource.read().get()
        else { return nil }
        let fallback = DataResource(data: data)
        guard let extractor = DefaultResourceContentExtractorFactory()
            .makeExtractor(for: fallback, mediaType: mediaType),
              let text = try? await extractor.extractText(of: fallback).get()
        else { return nil }
        return text
    }

    /// Sentence-split, then merge consecutive sentences into chunks of at
    /// most ~200 characters. FluidAudio's staged pipeline takes up to
    /// 510 phonemes / 50s per pass, so chunks stay whole; the cap is for
    /// responsive skip/page-follow, not a model window.
    private static func chunks(in text: String) -> [Chunk] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var pieces: [Chunk] = []
        for range in tokenizer.tokens(for: text.startIndex..<text.endIndex) {
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            guard sentence.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            let end = text.distance(from: text.startIndex, to: range.upperBound)
            for part in splitLong(sentence) {
                pieces.append(Chunk(text: part, startOffset: start, endOffset: end))
            }
        }
        // NLTokenizer splits after title abbreviations ("Mrs." | "Brighton"),
        // which reads as a pause mid-name. Glue those pieces back together
        // before chunk merging; the title piece is tiny, so the result
        // stays near the chunk cap and well under the model limit.
        var glued: [Chunk] = []
        for piece in pieces {
            if var last = glued.last, endsWithTitleAbbreviation(last.text) {
                last.text += " " + piece.text
                last.endOffset = piece.endOffset
                glued[glued.count - 1] = last
            } else {
                glued.append(piece)
            }
        }
        var result: [Chunk] = []
        for piece in glued {
            if var last = result.last, last.text.count < 120,
               last.text.count + 1 + piece.text.count <= 200 {
                last.text += " " + piece.text
                last.endOffset = piece.endOffset
                result[result.count - 1] = last
            } else {
                result.append(piece)
            }
        }
        return result
    }

    /// True when text ends with a title abbreviation or initial that
    /// NLTokenizer mistook for a sentence end ("Mrs.", "Dr.", "J.").
    private static func endsWithTitleAbbreviation(_ text: String) -> Bool {
        let titles: Set<String> = [
            "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.",
            "vs.", "hon.", "rev.", "gov.", "sen.", "rep.", "gen.",
            "col.", "maj.", "capt.", "lt.", "sgt.", "mt.", "ft.",
        ]
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.last, "\"'\u{201D}\u{2019})]".contains(last) {
            trimmed.removeLast()
        }
        guard let token = trimmed.split(whereSeparator: { $0.isWhitespace }).last else {
            return false
        }
        let word = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201C}\u{2018}(["))
        if titles.contains(word.lowercased()) { return true }
        // Single-letter initial: "J." in "J. R. R. Tolkien".
        return word.count == 2 && word.first?.isUppercase == true && word.last == "."
    }

    /// Keep single synthesis calls within 200 characters (well under
    /// FluidAudio pipeline's 510-phoneme cap). Split long sentences at
    /// clause punctuation, merge clauses back up to the limit, and
    /// word-split any clause still over it.
    private static func splitLong(_ sentence: String) -> [String] {
        let limit = 200
        guard sentence.count > limit else { return [sentence] }

        var clauses: [String] = []
        var clause = ""
        for character in sentence {
            clause.append(character)
            if character == "," || character == ";" || character == ":" {
                clauses.append(clause)
                clause = ""
            }
        }
        if !clause.isEmpty { clauses.append(clause) }

        var pieces: [String] = []
        for rawClause in clauses {
            let clause = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clause.isEmpty else { continue }
            guard clause.count > limit else {
                pieces.append(clause)
                continue
            }
            var current = ""
            for wordSubstring in clause.split(whereSeparator: { $0.isWhitespace }) {
                var word = String(wordSubstring)
                while word.count > limit {
                    if !current.isEmpty {
                        pieces.append(current)
                        current = ""
                    }
                    pieces.append(String(word.prefix(limit)))
                    word = String(word.dropFirst(limit))
                }
                if current.isEmpty {
                    current = word
                } else if current.count + 1 + word.count <= limit {
                    current += " " + word
                } else {
                    pieces.append(current)
                    current = word
                }
            }
            if !current.isEmpty { pieces.append(current) }
        }

        var result: [String] = []
        var current = ""
        for piece in pieces {
            if current.isEmpty {
                current = piece
            } else if current.count + 1 + piece.count <= limit {
                current += " " + piece
            } else {
                result.append(current)
                current = piece
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// EPUB typography breaks the G2P dictionary lookup: "don’t" with a
    /// curly apostrophe misses and falls to neural G2P ("dan te").
    /// Normalize to ASCII before synthesis.
    private static func normalized(_ text: String) -> String {
        var result = text
        let replacements: [(String, String)] = [
            ("\u{2019}", "'"), ("\u{2018}", "'"), ("\u{02BC}", "'"),
            ("\u{201C}", "\""), ("\u{201D}", "\""),
            ("\u{2026}", "..."),
            ("\u{00A0}", " "), ("\u{2009}", " "), ("\u{202F}", " "),
            ("\u{00AD}", ""),
            ("&", " and "),
        ]
        for (from, to) in replacements {
            result = result.replacingOccurrences(of: from, with: to)
        }
        return result
    }

    // MARK: Audio session and remote controls

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        if !audioConfigured {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
                throw NSError(domain: "VoiceReadPrototype", code: 1)
            }
            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: format)
            audioConfigured = true
        }
        if !audioEngine.isRunning {
            try audioEngine.start()
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: 30)]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.skip(seconds: 30) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: 30)]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.skip(seconds: -30) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard bookID != nil else { return }
        let estimatedDuration = Double(chapterCharCount) / 13.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: bookTitle,
            MPMediaItemPropertyArtist: chapterTitle,
            MPMediaItemPropertyPlaybackDuration: estimatedDuration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: chapterElapsed,
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyIsLiveStream: false,
        ]
    }

    @objc private func audioInterrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw)
        else { return }
        switch type {
        case .began:
            pause()
        case .ended:
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume) {
                resume()
            }
        @unknown default:
            break
        }
    }
}

/// Owns the single Kokoro manager so synthesis never runs concurrently.
/// FluidAudio's legacy 7-stage ANE pipeline (Apache-2.0). Routing is
/// .aneTailCpu: ANE stages on cpuAndNeuralEngine, Prosody/Noise/Tail on
/// CPU — no Metal/GPU anywhere, so synthesis keeps working while the
/// phone is locked/backgrounded (GPU is unavailable there).
private actor KokoroEngine {
    private var manager: KokoroAneManager?

    func load(voice: String) async throws {
        guard manager == nil else { return }
        let manager = KokoroAneManager(
            variant: .english,
            defaultVoice: voice,
            computeUnits: .aneTailCpu,
            version: .legacy
        )
        try await manager.initialize()
        self.manager = manager
    }

    func synthesize(text: String, voice: String, language: String) async throws -> [Float] {
        guard let manager else {
            throw NSError(domain: "VoiceReadPrototype", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Voice model is not loaded."])
        }
        // English variant only in the prototype; `language` is ignored
        // until the full feature wires per-language variants.
        _ = language
        let result = try await manager.synthesizeDetailed(text: text, voice: voice, speed: 1.0)
        return result.samples
    }
}
