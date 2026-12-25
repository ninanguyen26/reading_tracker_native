import AVFoundation
import Foundation
import FluidAudio
import MediaPlayer
import NaturalLanguage
import ReadiumShared
import UIKit

/// One selectable English voice for voice read.
struct VoiceReadVoice: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String
}

/// Kokoro language variant for a book. Only these five languages are
/// supported; anything else has no voice read. Non-English variants use
/// their default voice (no per-book voice choice).
enum VoiceReadVariant {
    case english
    case spanish
    case french
    case japanese
    case mandarin

    var defaultVoiceID: String {
        switch self {
        case .english: return "af_heart"
        case .spanish: return "ef_dora"
        case .french: return "ff_siwis"
        case .japanese: return "jf_alpha"
        case .mandarin: return "zf_001"
        }
    }

    /// Language name for the per-variant download prompt.
    var displayName: String {
        switch self {
        case .english: return "English"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .japanese: return "Japanese"
        case .mandarin: return "Mandarin"
        }
    }

    /// Maps a language tag ("en", "en-US", "zh-Hans") to a variant.
    /// A nil/empty tag is assumed English (existing behavior for books
    /// with no language metadata); any other unsupported language
    /// returns nil.
    static func variant(forLanguageTag tag: String?) -> VoiceReadVariant? {
        guard let tag, !tag.isEmpty else { return .english }
        let code = tag.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? tag.lowercased()
        switch code {
        case "en": return .english
        case "es": return .spanish
        case "fr": return .french
        case "ja": return .japanese
        case "zh": return .mandarin
        default: return nil
        }
    }
}

/// Kokoro voice read: synthesizes the book chapter by chapter and plays
/// it through an AVAudioEngine queue, rolling into later chapters.
/// Owns listening-session logging and progress persistence so both keep
/// working while backgrounded / after leaving the reader screen.
///
/// A singleton so playback keeps going after leaving the reader screen.
@MainActor
final class VoiceReadController: ObservableObject {
    static let shared = VoiceReadController()

    enum State: Equatable {
        case idle
        case downloading
        case playing
        case paused
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var bookID: String?
    /// Chapter the voice is currently in, for the in-app session card
    /// and Now Playing. Empty when unknown or idle.
    @Published private(set) var chapterTitle = ""
    /// Where the voice currently is, for page flipping. Published as each
    /// chunk starts playing (and kept current while backgrounded, so the
    /// reader can jump here when it reappears).
    @Published private(set) var position: VoicePosition?
    /// Current voice ID (the effective voice of the active book, or the
    /// selected English voice when idle). Change via `setVoice(_:)`.
    @Published private(set) var voiceID: String
    /// Playback speed multiplier. Change via `setSpeed(_:)`.
    @Published private(set) var speed: Double
    /// Voice currently being previewed from Settings, if any.
    @Published private(set) var previewingVoiceID: String?
    /// Whether the (English) model is on disk, for Settings. Reflects
    /// the marker file in the model directory, not just a defaults flag.
    @Published private(set) var isModelDownloaded: Bool
    /// Preview/download failure that must not clobber book state.
    @Published private(set) var previewFailure: String?
    /// Sleep timer selection. Minutes count listening time only:
    /// the countdown freezes while paused.
    @Published private(set) var sleepTimer: SleepTimerOption = .off
    /// Seconds left on a minutes sleep timer, for the reader
    /// countdown. Nil for off / end-of-chapter.
    @Published private(set) var sleepTimerRemaining: TimeInterval?

    enum SleepTimerOption: Equatable {
        case off
        case minutes(Int)
        case endOfChapter
    }

    nonisolated static let sleepTimerMinuteSteps = [5, 10, 15, 30, 45, 60]

    struct VoicePosition: Equatable {
        var href: String
        var mediaType: String
        /// 0...1 through the resource's extracted text (approximate),
        /// at the chunk's start. Highlighting and persisted progress
        /// use this so neither runs ahead of the audible position.
        var progression: Double
        /// Same, at the chunk's end.
        var endProgression: Double
        /// Interpolated audible position inside the chunk, republished
        /// ~3x/sec while playing from the player node's sample time.
        /// Page-follow and persisted progress use this so neither waits
        /// for a chunk boundary nor runs ahead of what is heard.
        var audibleProgression: Double
        /// Extracted-text length of the resource, for estimating the
        /// visible span in scroll mode.
        var resourceCharCount: Int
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

    /// FluidAudio bundle per language variant: 7 ANE stages (~82 MB)
    /// + G2P + Misaki lexicon (~10 MB) + voice pack. Each variant is
    /// a separate download of roughly this size. Approximate, for
    /// the download prompt.
    nonisolated static let modelDownloadSizeMB = 100
    nonisolated static let voices: [VoiceReadVoice] = [
        VoiceReadVoice(id: "af_heart", name: "Heart", detail: "American female"),
        VoiceReadVoice(id: "af_bella", name: "Bella", detail: "American female"),
        VoiceReadVoice(id: "af_nicole", name: "Nicole", detail: "American female"),
        VoiceReadVoice(id: "bf_emma", name: "Emma", detail: "British female"),
        VoiceReadVoice(id: "am_michael", name: "Michael", detail: "American male"),
        VoiceReadVoice(id: "am_fenrir", name: "Fenrir", detail: "American male"),
        VoiceReadVoice(id: "bm_george", name: "George", detail: "British male"),
    ]
    nonisolated static let speedSteps: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    /// UserDefaults key for the default English voice ID. Callers
    /// (Settings / per-book picker) persist it; the controller reads it
    /// for model download and its initial voice.
    nonisolated static let defaultVoiceStorageKey = "voice-read-default-voice"
    nonisolated static let speedStorageKey = "voice-read-speed"
    /// Prototype-era defaults flag, cleared on model deletion.
    private static let downloadedDefaultsKey = "voiceReadFluidAudioModelDownloaded"
    private static let sampleRate = 24_000.0
    private static let previewText = "Hello, this is how I sound reading your book."

    /// Explicit model cache directory, so Settings can delete it and
    /// `isModelDownloaded` can reflect what is actually on disk. NOTE:
    /// this moves the cache from FluidAudio's prototype-era default
    /// location, so existing installs re-download the model once.
    nonisolated static var modelDirectory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("VoiceReadModel", isDirectory: true)
    }

    /// Written after a variant's manager initializes successfully.
    /// `isModelDownloaded` tracks the English marker (the Settings
    /// download); other variants get their own marker.
    private static func markerURL(for variant: VoiceReadVariant) -> URL {
        modelDirectory.appendingPathComponent(".downloaded-\(variant)")
    }

    private static func markerExists(for variant: VoiceReadVariant) -> Bool {
        FileManager.default.fileExists(atPath: markerURL(for: variant).path)
    }
    /// Chunks synthesized ahead of the one playing.
    private static let bufferAhead = 5
    /// Chunks that must be scheduled before playback (re)starts, so a
    /// slow synthesis can't starve the queue right after pressing play.
    private static let prebufferCount = 3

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
    /// Lock-screen cover artwork, built once at start from the book's
    /// cover file (nil when the book has none). Included in every
    /// Now Playing rebuild; cleared on stop/book switch.
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var variant: VoiceReadVariant = .english
    /// Voice actually synthesized for the active book (the selected
    /// English voice, or the variant default for other languages).
    private var activeVoiceID = VoiceReadVariant.english.defaultVoiceID
    /// Listening-session logging + progress persistence, owned here so
    /// both keep working backgrounded and after leaving the reader.
    private var database: AppDatabase?
    private var listeningSessionID: String?
    /// Start of the current unpaused listening segment, if playing.
    private var listeningSince: Date?
    private var checkpointTask: Task<Void, Never>?
    /// Publication positions fetched once at start, for converting a
    /// resource progression into total progression when saving.
    private var positions: [Locator] = []
    private var lastSavedTotalProgression: Double?
    private var previewPlayer: AVAudioPlayer?
    private var previewGeneration = 0
    private var resourceIndex = 0
    private var resourceHref = ""
    private var resourceMediaType = "application/xhtml+xml"
    private var chapterCharCount = 0
    private var chunks: [Chunk] = []
    private var nextIndex = 0
    private var currentIndex = 0
    private var scheduledIndices: [Int] = []
    private var durations: [Int: Double] = [:]
    /// Speech-only durations (before the appended punctuation pause),
    /// for interpolating position inside the audible chunk.
    private var speechDurations: [Int: Double] = [:]
    /// Player-node sample time when the current timeline's first buffer
    /// started; nil until playback (re)starts. Pause freezes the node
    /// timeline, so no pause bookkeeping is needed.
    private var timelineBaseSample: Double?
    /// Total buffer duration finished in the current timeline.
    private var finishedDuration: Double = 0
    private var positionTask: Task<Void, Never>?
    /// Last sleep-timer tick while playing; nil while paused so the
    /// countdown measures listening time, not wall-clock time.
    private var lastSleepTick: Date?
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
        voiceID = UserDefaults.standard.string(forKey: Self.defaultVoiceStorageKey)
            ?? VoiceReadVariant.english.defaultVoiceID
        let storedSpeed = UserDefaults.standard.double(forKey: Self.speedStorageKey)
        speed = storedSpeed > 0 ? storedSpeed : 1.0
        isModelDownloaded = Self.markerExists(for: .english)
        configureRemoteCommands()
        NotificationCenter.default.addObserver(
            self, selector: #selector(audioInterrupted(_:)),
            name: AVAudioSession.interruptionNotification, object: nil
        )
    }

    // MARK: Model

    /// Whether `variant`'s model is already on disk (its marker file
    /// exists), so starting a book in that language needs no download
    /// prompt. Each variant downloads separately; the English marker
    /// (`isModelDownloaded`) says nothing about the others.
    func isModelDownloaded(for variant: VoiceReadVariant) -> Bool {
        Self.markerExists(for: variant)
    }

    /// Downloads (first time) and loads the English Kokoro model.
    /// Kept for the start flow / Settings download button.
    func prepareModel() async {
        await downloadModel()
    }

    /// Downloads/loads the English model with the stored default voice
    /// and updates `isModelDownloaded` from the on-disk marker.
    func downloadModel() async {
        guard state != .downloading else { return }
        let wasIdle = state == .idle || failureMessage != nil
        if wasIdle { state = .downloading }
        let voice = UserDefaults.standard.string(forKey: Self.defaultVoiceStorageKey)
            ?? VoiceReadVariant.english.defaultVoiceID
        do {
            try await loadModel(variant: .english, voice: voice)
            if wasIdle { state = .idle }
        } catch {
            let message = "Voice model failed to load: \(error.localizedDescription)"
            if wasIdle {
                state = .failed(message)
            } else {
                // A book is playing/paused; don't clobber its state.
                previewFailure = message
            }
        }
    }

    /// Loads a variant's manager (downloading its assets on first use)
    /// and records the on-disk marker on success.
    private func loadModel(variant: VoiceReadVariant, voice: String) async throws {
        try await engine.load(variant: variant, voice: voice)
        try? FileManager.default.createDirectory(
            at: Self.modelDirectory, withIntermediateDirectories: true
        )
        try? Data().write(to: Self.markerURL(for: variant))
        isModelDownloaded = Self.markerExists(for: .english)
    }

    /// Stops playback, unloads the engine and deletes the model cache.
    func deleteModel() async {
        stopPreview()
        stop()
        await engine.unload()
        try? FileManager.default.removeItem(at: Self.modelDirectory)
        UserDefaults.standard.removeObject(forKey: Self.downloadedDefaultsKey)
        isModelDownloaded = false
        state = .idle
    }

    func clearFailure() {
        if failureMessage != nil { state = .idle }
        previewFailure = nil
    }

    /// Plays a short sample in `voiceID` (English variant). Downloads
    /// the model first if needed; pauses a playing book first and
    /// leaves it paused. Tapping the previewing voice again stops it.
    /// Failures land in `previewFailure`, never in book `state`.
    func preview(voiceID previewVoiceID: String) async {
        if previewingVoiceID == previewVoiceID {
            stopPreview()
            return
        }
        stopPreview()
        previewFailure = nil
        if state == .playing { pause() }
        previewGeneration += 1
        let gen = previewGeneration
        previewingVoiceID = previewVoiceID
        defer {
            if gen == previewGeneration {
                previewingVoiceID = nil
                previewPlayer = nil
            }
        }
        if !isModelDownloaded {
            await downloadModel()
            guard gen == previewGeneration else { return }
            if !isModelDownloaded {
                previewFailure = previewFailure ?? failureMessage
                    ?? "Voice model failed to download."
                // The download failure was reported via book state only
                // because nothing was playing; move it to previewFailure.
                if bookID == nil, failureMessage != nil { state = .idle }
                return
            }
        }
        do {
            let data = try await engine.previewData(
                text: Self.previewText, voice: previewVoiceID
            )
            guard gen == previewGeneration else { return }
            // Previewing switched the engine to the English variant;
            // the producer reloads the book's variant on its next chunk.
            isModelDownloaded = Self.markerExists(for: .english)
            try await configureAudioSession()
            guard gen == previewGeneration else { return }
            let player = try AVAudioPlayer(data: data)
            previewPlayer = player
            player.prepareToPlay()
            player.play()
            try? await Task.sleep(for: .seconds(player.duration + 0.1))
        } catch {
            if gen == previewGeneration {
                previewFailure = "Voice preview failed: \(error.localizedDescription)"
            }
        }
    }

    private func stopPreview() {
        previewGeneration += 1
        previewPlayer?.stop()
        previewPlayer = nil
        previewingVoiceID = nil
    }

    /// Sets the current English voice. If a book is playing/paused in
    /// English, synthesis restarts from the current chunk in the new
    /// voice, keeping position. Caller persists per-book/default voice.
    func setVoice(_ newVoiceID: String) {
        voiceID = newVoiceID
        guard state == .playing || state == .paused else {
            activeVoiceID = newVoiceID
            return
        }
        guard variant == .english else { return }
        activeVoiceID = newVoiceID
        restart(from: currentIndex, clearDurations: true)
    }

    /// Sets and persists playback speed. If a book is playing/paused,
    /// synthesis restarts from the current chunk at the new speed
    /// (synthesis speed, so prosody stays natural).
    func setSpeed(_ newSpeed: Double) {
        guard newSpeed > 0 else { return }
        speed = newSpeed
        UserDefaults.standard.set(newSpeed, forKey: Self.speedStorageKey)
        if state == .playing || state == .paused {
            restart(from: currentIndex, clearDurations: true)
        }
        updateNowPlaying()
    }

    /// Sets or cancels the sleep timer. Minutes count listening
    /// time (frozen while paused); the last ~10 seconds fade the
    /// volume out, then playback pauses with the session alive.
    /// End-of-chapter pauses at the chapter seam instead of rolling
    /// over. Setting a timer while idle arms it for the next start;
    /// stop/finish clears it.
    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimer = option
        lastSleepTick = nil
        playerNode.volume = 1
        switch option {
        case .off, .endOfChapter:
            sleepTimerRemaining = nil
        case .minutes(let minutes):
            sleepTimerRemaining = TimeInterval(minutes * 60)
        }
    }

    private func clearSleepTimer() {
        sleepTimer = .off
        sleepTimerRemaining = nil
        lastSleepTick = nil
        playerNode.volume = 1
    }

    /// Driven by the 300ms position loop, which runs for the whole
    /// session including backgrounded/locked (audio background
    /// mode), so fade + pause fire with the phone locked.
    private func sleepTimerTick() {
        guard case .minutes = sleepTimer,
              var remaining = sleepTimerRemaining
        else { return }
        guard state == .playing else {
            lastSleepTick = nil
            return
        }
        let now = Date()
        defer { lastSleepTick = now }
        guard let last = lastSleepTick else { return }
        remaining -= now.timeIntervalSince(last)
        if remaining <= 0 {
            // Pause, don't stop: session and card stay alive for
            // resume. Volume restored after pausing so resume is
            // at full volume. Logging/progress use pause()'s
            // normal checkpoint, untouched by the fade.
            clearSleepTimer()
            pause()
            playerNode.volume = 1
            return
        }
        sleepTimerRemaining = remaining
        playerNode.volume = remaining < 10 ? Float(remaining / 10) : 1
    }

    // MARK: Playback

    /// Starts reading the chapter at `href`, from roughly `progression`
    /// (0...1 through that chapter's text), then rolls into later chapters.
    /// `language` is the book's language tag (nil = assumed English);
    /// unsupported languages fail. `voiceID` is used only for English —
    /// other variants use their default voice. Listening time and
    /// progress are logged to `database` by the controller, including
    /// while backgrounded.
    func start(bookID: String, bookTitle: String, chapterTitle: String?, language: String?,
               voiceID: String, database: AppDatabase,
               publication: Publication, href: AnyURL, progression: Double,
               coverURL: URL?) async {
        endListeningSession()
        stopPlayback(clearNowPlaying: false)
        // A stop (e.g. session-card X) during the awaits below bumps
        // the generation; bail out instead of starting anyway.
        let startGeneration = generation
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.chapterTitle = chapterTitle ?? ""
        nowPlayingArtwork = Self.artwork(fromCoverAt: coverURL)
        self.publication = publication
        guard let variant = VoiceReadVariant.variant(forLanguageTag: language) else {
            state = .failed("Voice read isn't available for this book's language.")
            return
        }
        self.variant = variant
        activeVoiceID = variant == .english ? voiceID : variant.defaultVoiceID
        self.voiceID = activeVoiceID
        self.database = database
        listeningSessionID = UUID().uuidString
        positions = (try? await publication.positions().get()) ?? []
        lastSavedTotalProgression = nil
        try? await database.markReadingIfTBR(id: bookID)
        let order = publication.readingOrder
        resourceIndex = order.firstIndex { $0.url().removingFragment() == href.removingFragment() } ?? 0
        guard generation == startGeneration else { return }

        state = .downloading
        do {
            try await loadModel(variant: variant, voice: activeVoiceID)
        } catch {
            if generation == startGeneration {
                state = .failed("Voice model failed to load: \(error.localizedDescription)")
            }
            return
        }
        guard generation == startGeneration else { return }
        guard await loadChapter(at: resourceIndex, progression: progression) else {
            if generation == startGeneration {
                state = .failed("No readable text found in this chapter.")
            }
            return
        }
        guard generation == startGeneration else { return }
        do {
            try await configureAudioSession()
        } catch {
            if generation == startGeneration {
                state = .failed("Audio session failed: \(error.localizedDescription)")
            }
            return
        }
        guard generation == startGeneration else { return }
        state = .playing
        beginListeningSegment()
        startCheckpointLoop()
        startPositionLoop()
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
        checkpointListening(final: true)
        playerNode.pause()
        state = .paused
        updateNowPlaying()
    }

    func resume() {
        guard state == .paused else { return }
        state = .playing
        updateNowPlaying()
        // Audio-session activation happens off the main thread; the
        // listening segment starts once it is actually configured.
        Task { [weak self] in
            guard let self else { return }
            try? await configureAudioSession()
            guard state == .playing else { return }
            beginListeningSegment()
            // If still prebuffering, schedule() starts the node once
            // enough chunks are queued.
            if playbackStarted { playerNode.play() }
            updateNowPlaying()
        }
    }

    /// Ends playback entirely: logs the final listening interval,
    /// clears Now Playing and returns to idle.
    func stop() {
        clearSleepTimer()
        endListeningSession()
        stopPlayback(clearNowPlaying: true)
        bookID = nil
        database = nil
        listeningSessionID = nil
        positions = []
        state = .idle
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

    private func restart(from index: Int, clearDurations: Bool = false) {
        generation += 1
        producerTask?.cancel()
        wakeProducer()
        playerNode.stop()
        scheduledIndices = []
        if clearDurations { durations = [:]; speechDurations = [:] }
        // Node was stopped: its timeline restarts at sample 0. Don't
        // capture lastRenderTime here, it may be stale from before stop.
        timelineBaseSample = 0
        finishedDuration = 0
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
        positionTask?.cancel()
        positionTask = nil
        scheduledIndices = []
        chunks = []
        durations = [:]
        speechDurations = [:]
        timelineBaseSample = 0
        finishedDuration = 0
        chapterElapsed = 0
        playbackStarted = false
        position = nil
        chapterTitle = ""
        nowPlayingArtwork = nil
        if clearNowPlaying {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func finishBook() {
        clearSleepTimer()
        endListeningSession()
        let finishedBookID = bookID
        let finishedDatabase = database
        let lastPosition = position
        stopPlayback(clearNowPlaying: true)
        bookID = nil
        database = nil
        listeningSessionID = nil
        positions = []
        state = .idle
        guard let finishedBookID, let finishedDatabase else { return }
        Task {
            if let lastPosition,
               let locator = Self.locatorJSON(for: lastPosition) {
                try? await finishedDatabase.saveProgress(
                    id: finishedBookID, locator: locator, progression: 1.0
                )
            }
            _ = try? await finishedDatabase.setReadingStatus(
                .finished, for: [finishedBookID]
            )
        }
    }

    // MARK: Listening-session logging

    private func beginListeningSegment() {
        guard bookID != nil, database != nil, listeningSessionID != nil,
              listeningSince == nil
        else { return }
        listeningSince = Date()
    }

    /// Records the current unpaused segment as listened time (actual
    /// clock time; pause gaps excluded). With `final: false` a new
    /// segment starts immediately under the same session ID.
    private func checkpointListening(final: Bool) {
        guard let since = listeningSince else { return }
        let now = Date()
        listeningSince = final ? nil : now
        guard now > since, let bookID, let database,
              let sessionID = listeningSessionID
        else { return }
        Task {
            try? await database.recordReading(
                id: bookID, from: since, to: now,
                sessionID: sessionID, progressAdvanced: nil, kind: .listened
            )
        }
    }

    /// Checkpoints every 15s while playing, so a killed app loses at
    /// most one interval. Runs for the whole session; paused ticks
    /// are no-ops because no segment is open.
    private func startCheckpointLoop() {
        checkpointTask?.cancel()
        checkpointTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                if state == .playing { checkpointListening(final: false) }
            }
        }
    }

    private func endListeningSession() {
        checkpointListening(final: true)
        checkpointTask?.cancel()
        checkpointTask = nil
    }

    // MARK: Progress persistence

    /// Saves total progression for a published chunk position,
    /// throttled to changes over 0.001, so progress survives the app
    /// being killed while backgrounded.
    private func persistProgress(for position: VoicePosition) {
        guard let bookID, let database,
              let total = totalProgression(for: position)
        else { return }
        if let last = lastSavedTotalProgression, abs(total - last) <= 0.001 {
            return
        }
        lastSavedTotalProgression = total
        guard let locator = Self.locatorJSON(for: position) else { return }
        Task {
            try? await database.saveProgress(
                id: bookID, locator: locator, progression: total
            )
        }
    }

    private static func locatorJSON(for position: VoicePosition) -> String? {
        let json: [String: Any] = [
            "href": position.href,
            "type": position.mediaType,
            "locations": ["progression": position.audibleProgression], 
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Converts a resource progression to total progression by
    /// bracketing it between the publication positions in the same
    /// resource and interpolating; falls back to the nearest
    /// position's total progression, or nil when positions are unknown.
    private func totalProgression(for position: VoicePosition) -> Double? {
        let candidates: [(progression: Double, total: Double)] = positions.compactMap {
            guard $0.href.removingFragment().string == position.href,
                  let total = $0.locations.totalProgression
            else { return nil }
            return ($0.locations.progression ?? 0, total)
        }.sorted { $0.progression < $1.progression }
        guard !candidates.isEmpty else { return nil }
        let lower = candidates.last { $0.progression <= position.audibleProgression }
        let upper = candidates.first { $0.progression >= position.audibleProgression }
        switch (lower, upper) {
        case let (lower?, upper?) where upper.progression > lower.progression:
            let fraction = (position.audibleProgression - lower.progression)
                / (upper.progression - lower.progression)
            return lower.total + (upper.total - lower.total) * fraction
        case let (lower?, _):
            return lower.total
        case let (_, upper?):
            return upper.total
        case (nil, nil):
            return nil
        }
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
                // Sleep timer end-of-chapter: pause at the seam
                // instead of rolling over. Producer waits here;
                // resume wakes it and rollover proceeds. Stop/
                // restart bumps the generation and exits the wait.
                if sleepTimer == .endOfChapter {
                    clearSleepTimer()
                    if state == .playing { pause() }
                    while state == .paused, gen == generation,
                          !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                    guard gen == generation, !Task.isCancelled else { return }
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
                let samples = try await engine.synthesize(
                    text: text, voice: activeVoiceID, speed: speed, variant: variant
                )
                guard gen == generation, !Task.isCancelled else { return }
                schedule(samples: samples, chunkIndex: index, generation: gen)
            } catch {
                guard gen == generation else { return }
                endListeningSession()
                positionTask?.cancel()
                positionTask = nil
                playerNode.pause()
                state = .failed("Voice synthesis failed: \(error.localizedDescription)")
                updateNowPlaying()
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
        speechDurations[chunkIndex] = Double(samples.count) / Self.sampleRate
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
            // Rollover only: anchor at the node's frozen sample time.
            // After stop/restart the base is already 0.
            if timelineBaseSample == nil {
                timelineBaseSample = currentNodeSampleTime() ?? 0
            }
            finishedDuration = 0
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
        finishedDuration += durations[index] ?? 0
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
        let newPosition = VoicePosition(
            href: resourceHref,
            mediaType: resourceMediaType,
            progression: min(max(Double(chunks[chunkIndex].startOffset) / Double(chapterCharCount), 0), 1),
            endProgression: min(max(Double(chunks[chunkIndex].endOffset) / Double(chapterCharCount), 0), 1),
            audibleProgression: min(max(Double(chunks[chunkIndex].startOffset) / Double(chapterCharCount), 0), 1),
            resourceCharCount: chapterCharCount,
            text: chunks[chunkIndex].text,
            sequence: positionSequence
        )
        position = newPosition
        persistProgress(for: newPosition)
    }

    /// Republishes position ~3x/sec while playing with the audible
    /// spot interpolated inside the current chunk, so page-follow
    /// flips when the voice crosses the boundary instead of waiting
    /// for the chunk to end. Pause freezes the node timeline;
    /// skip/speed/voice restarts reset it via `restart`.
    private func startPositionLoop() {
        positionTask?.cancel()
        positionTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                sleepTimerTick()
                if state == .playing { publishInterpolatedPosition() }
            }
        }
    }

    private func currentNodeSampleTime() -> Double? {
        guard let renderTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: renderTime)
        else { return nil }
        return Double(playerTime.sampleTime)
    }

    private func publishInterpolatedPosition() {
        guard playbackStarted, let base = timelineBaseSample,
              let sample = currentNodeSampleTime(), sample >= base,
              let index = scheduledIndices.first,
              chunks.indices.contains(index), chapterCharCount > 0,
              var current = position, current.href == resourceHref
        else { return }
        let chunk = chunks[index]
        // Chunk changed under us (finish callback raced the tick):
        // republish at the new chunk's start; next tick interpolates.
        guard abs(current.progression
                  - Double(chunk.startOffset) / Double(chapterCharCount)) < 0.000001
        else {
            publishPosition(chunkIndex: index)
            return
        }
        let speech = speechDurations[index] ?? durations[index] ?? 0
        guard speech > 0 else { return }
        let elapsed = (sample - base) / Self.sampleRate - finishedDuration
        let fraction = min(max(elapsed / speech, 0), 1)
        let audibleOffset = Double(chunk.startOffset)
            + fraction * Double(chunk.endOffset - chunk.startOffset)
        let audible = min(max(audibleOffset / Double(chapterCharCount), 0), 1)
        guard abs(audible - current.audibleProgression) > 0.0002 else { return }
        positionSequence += 1
        current.audibleProgression = audible
        current.sequence = positionSequence
        position = current
        persistProgress(for: current)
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
                    speechDurations = [:]
                    // Rollover: capture the frozen node sample time when
                    // playback restarts. Initial start: node was stopped,
                    // timeline begins at 0.
                    timelineBaseSample = (state == .playing || state == .paused) ? nil : 0
                    finishedDuration = 0
                    chapterElapsed = 0
                    // Start at the chunk containing the progression offset.
                    let targetOffset = Int(min(max(progression, 0), 1) * Double(text.count))
                    let start = split.lastIndex { $0.startOffset <= targetOffset } ?? 0
                    nextIndex = start
                    currentIndex = start
                    // Prebuffer each chapter, including on rollover, so
                    // a slow first synthesis can't gap right at the seam.
                    // Pause the (drained) node so scheduled buffers
                    // actually wait for the threshold; schedule() resumes.
                    playbackStarted = false
                    if state == .playing { playerNode.pause() }
                    if let title = link.title, !title.isEmpty {
                        chapterTitle = title
                    } else if state == .playing || state == .paused {
                        // Rollover into an untitled resource: don't keep
                        // showing the previous chapter's title. (At start
                        // the caller-supplied title stands.)
                        chapterTitle = ""
                    }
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
            // Give split pieces proportional offsets within the sentence
            // so highlight/progression inside a long sentence advances
            // instead of every piece claiming the whole sentence span.
            let parts = splitLong(sentence)
            let totalLength = max(parts.reduce(0) { $0 + $1.count }, 1)
            var consumed = 0
            for part in parts {
                let partStart = start + (end - start) * consumed / totalLength
                consumed += part.count
                let partEnd = start + (end - start) * consumed / totalLength
                pieces.append(Chunk(
                    text: part, startOffset: partStart,
                    endOffset: max(partEnd, partStart)
                ))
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

    /// Activates the audio session on a background queue (setCategory
    /// and setActive can block), then mutates the engine graph back
    /// on the main actor.
    private func configureAudioSession() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playback, mode: .spokenAudio)
                    try session.setActive(true)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if !audioConfigured {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
                throw NSError(domain: "VoiceReadController", code: 1)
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
        let estimatedDuration = Double(chapterCharCount) / 13.0 / speed
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: bookTitle,
            MPMediaItemPropertyArtist: chapterTitle,
            MPMediaItemPropertyPlaybackDuration: estimatedDuration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: chapterElapsed,
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? speed : 0.0,
            MPNowPlayingInfoPropertyIsLiveStream: false,
        ]
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Builds lock-screen artwork from the book's cover file, loaded
    /// once and downscaled to at most ~600px on the long side (EPUB
    /// covers can be multi-megapixel). Nil when there is no cover
    /// file or it can't be decoded — the artwork key is then omitted.
    private static func artwork(fromCoverAt url: URL?) -> MPMediaItemArtwork? {
        guard let url, let image = UIImage(contentsOfFile: url.path) else {
            return nil
        }
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        let longestSide = max(pixelSize.width, pixelSize.height)
        let downscaled: UIImage
        if longestSide > 600 {
            let factor = 600 / longestSide
            let targetSize = CGSize(
                width: max(1, (pixelSize.width * factor).rounded()),
                height: max(1, (pixelSize.height * factor).rounded())
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            downscaled = UIGraphicsImageRenderer(
                size: targetSize, format: format
            ).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        } else {
            downscaled = image
        }
        // The handler may be called off the main thread; it only
        // returns the captured immutable image.
        return MPMediaItemArtwork(boundsSize: downscaled.size) { _ in
            downscaled
        }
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
    private var loadedVariant: VoiceReadVariant?

    /// Loads (downloading on first use) the manager for `variant`,
    /// recreating it when the variant changed. No-op when already loaded.
    func load(variant: VoiceReadVariant, voice: String) async throws {
        guard manager == nil || loadedVariant != variant else { return }
        let directory = VoiceReadController.modelDirectory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        // NOTE: explicit directory (Application Support/VoiceReadModel)
        // instead of FluidAudio's default cache, so the model can be
        // deleted from Settings. This changes the cache location vs
        // the prototype, so existing installs re-download once.
        // Variant cases are spelled out per case so this does not need
        // to name FluidAudio's variant type.
        let manager: KokoroAneManager
        switch variant {
        case .english:
            manager = KokoroAneManager(
                variant: .english, defaultVoice: voice, directory: directory,
                computeUnits: .aneTailCpu, version: .legacy
            )
        case .spanish:
            manager = KokoroAneManager(
                variant: .spanish, defaultVoice: voice, directory: directory,
                computeUnits: .aneTailCpu, version: .legacy
            )
        case .french:
            manager = KokoroAneManager(
                variant: .french, defaultVoice: voice, directory: directory,
                computeUnits: .aneTailCpu, version: .legacy
            )
        case .japanese:
            manager = KokoroAneManager(
                variant: .japanese, defaultVoice: voice, directory: directory,
                computeUnits: .aneTailCpu, version: .legacy
            )
        case .mandarin:
            manager = KokoroAneManager(
                variant: .mandarin, defaultVoice: voice, directory: directory,
                computeUnits: .aneTailCpu, version: .legacy
            )
        }
        try await manager.initialize()
        self.manager = manager
        loadedVariant = variant
    }

    func unload() {
        manager = nil
        loadedVariant = nil
    }

    /// Synthesizes one chunk, reloading the manager first if a preview
    /// or download switched it to another variant. `speed` is synthesis
    /// speed (natural prosody), not time-pitch stretching.
    func synthesize(text: String, voice: String, speed: Double,
                    variant: VoiceReadVariant) async throws -> [Float] {
        try await load(variant: variant, voice: voice)
        guard let manager else {
            throw NSError(domain: "VoiceReadController", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Voice model is not loaded."])
        }
        let result = try await manager.synthesizeDetailed(
            text: text, voice: voice, speed: Float(speed)
        )
        return result.samples
    }

    /// WAV data for a Settings voice preview (English variant, 1.0x).
    func previewData(text: String, voice: String) async throws -> Data {
        try await load(variant: .english, voice: voice)
        guard let manager else {
            throw NSError(domain: "VoiceReadController", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Voice model is not loaded."])
        }
        return try await manager.synthesize(text: text, voice: voice, speed: 1.0)
    }
}
