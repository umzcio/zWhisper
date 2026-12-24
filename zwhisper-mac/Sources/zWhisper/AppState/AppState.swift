import AVFAudio
import AVFoundation
import AppKit
import Carbon.HIToolbox
import LaunchAtLogin
import SwiftUI

/// The dictation state machine (architecture §4). M5 covers the full chain:
/// idle → recording → transcribing → processing → pasting → pasted → idle.
enum DictationPhase: Equatable {
    case idle
    case recording(startedAt: Date)
    case transcribing
    case processing
    /// A mode that read screen context finished: the result waits in the
    /// popover until Return pastes it or Esc discards it (PasteGuard).
    case reviewing
    case pasting
    /// Auto-dismisses 700ms after appearing (§4.3).
    case pasted(appName: String)
}

/// A context-mode result waiting for the user's go-ahead (PasteGuard).
struct PendingReview: Equatable {
    let id = UUID()
    let raw: String
    let processed: String
    let mode: Mode
    let reprocess: Bool
    /// The app the result would go to; switching away discards the review.
    let targetPID: pid_t?
    let targetApp: String
    /// What the model was sent, named in the review.
    var sent = PasteGuard.SentContext()
}

/// Speech-model readiness; gates dictation and drives the popover hint.
enum ModelStatus: Equatable {
    case notStarted
    case downloading(Double)
    case ready
    case failed
}

/// Tracks download throughput across Progress callbacks (Models screen MB/s).
private final class DownloadSpeedTracker: @unchecked Sendable {
    private var lastBytes: Int64 = 0
    private var lastTime = ContinuousClock.now

    /// Returns bytes/second since the previous sample (0 until 200ms elapse).
    func sample(bytes: Int64) -> Double {
        let now = ContinuousClock.now
        let elapsed = now - lastTime
        guard elapsed > .milliseconds(200), bytes > lastBytes else { return 0 }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let speed = Double(bytes - lastBytes) / seconds
        lastBytes = bytes
        lastTime = now
        return speed
    }
}

/// Which §4 exit animation the popover plays on dismiss.
enum PopoverExitStyle {
    /// Reverse of summon: scale→0.85, y→−8 (§3.1).
    case standard
    /// §4.3: scale→0.9, y→−4, fade.
    case pasted
}

/// Single source of truth (architecture §3.1). The only type allowed to mutate
/// `phase`; services publish narrow callbacks into it.
@MainActor @Observable
final class AppState {
    enum PopoverSize {
        case main, mini
    }

    /// SPRING_POP from spec §5.1 (spring 400/28), critically damped per WWDC18
    /// fluid-interfaces guidance: entrances carry no gesture momentum, so no
    /// overshoot.
    static let springPop = Animation.spring(response: 0.31, dampingFraction: 1.0)
    /// SPRING_DEFAULT from spec §5.1 (spring 400/30) — layout changes on resize.
    static let springDefault = Animation.spring(response: 0.31, dampingFraction: 1.0)

    /// §5.5 reduced motion: springs become 150ms fades.
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static var popAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : springPop
    }

    // MARK: Popover (M1)

    /// True while the popover is logically open (panel may still be animating).
    private(set) var isPopoverOpen = false {
        didSet { updateModeDigitClaim() }
    }
    /// Drives the SPRING_POP entrance/exit in the content view (spec §3.1 summon).
    private(set) var popoverAppeared = false
    private(set) var popoverExitStyle: PopoverExitStyle = .standard
    var popoverSize: PopoverSize = .main
    /// Increment to replay the cancel shake keyframes (spec §3.1 `cancelled`).
    private(set) var cancelShakeTrigger = 0

    weak var popover: PopoverController?
    weak var toast: ToastController?
    weak var switcher: ModeSwitcherController?
    /// Claims/releases the ⌘-digit hotkeys with popover visibility, so
    /// iTerm/Chrome/Ghostty keep their tab shortcuts while the popover is closed.
    var setModeDigitsEnabled: ((Bool) -> Void)?
    private var modeDigitsClaimed = false

    /// ⌘-digits follow the *visible* popover. The docked pill is always on
    /// screen and "open" is invisible at idle (early-exit and failure paths
    /// leave it open), so docked mode claims them only while dictating or
    /// expanded — otherwise ⌘1–⌘7 would stay stolen system-wide.
    private func updateModeDigitClaim() {
        let dictating: Bool
        if case .idle = phase { dictating = false } else { dictating = true }
        let wanted = isPopoverOpen && (!isDocked || dockedExpanded || dictating)
        guard wanted != modeDigitsClaimed else { return }
        modeDigitsClaimed = wanted
        setModeDigitsEnabled?(wanted)
    }

    // MARK: Dictation (M2–M5)

    private(set) var phase: DictationPhase = .idle {
        didSet { updateModeDigitClaim() }
    }
    var settings = SettingsStore()
    /// Set when the user triggers dictation without microphone permission (§8).
    private(set) var micDenied = false
    /// Set when a dictation trigger couldn't start capture (§8): no input
    /// hardware (Mac Studio/mini without a mic) or an engine failure. Shown as
    /// an actionable popover hint instead of failing silently.
    private(set) var audioFailure: String?
    /// Normalized (0…1) input level, updated from the audio tap's RMS stream.
    private(set) var currentLevel: Float = 0
    let waveform = WaveformModel()

    private(set) var modelStatus: ModelStatus = .notStarted
    /// Teleprompter text (§3.1): streaming partial while recording.
    private(set) var partialText = ""
    /// Transcript / processed result shown in the teleprompter.
    private(set) var transcriptText = ""
    private(set) var transcriptionFailed = false
    private(set) var lastTranscript: Transcript?
    /// Subtitle for the pasted caption + result toast (§4.3).
    private(set) var pasteSubtitle = ""
    /// The result awaiting Return/Esc while phase is `.reviewing`.
    private(set) var pendingReview: PendingReview?
    /// What the keyboard does while a review is pending; HotkeyManager
    /// implements it (the any-key discard monitor and the Return hotkey).
    enum ReviewKeys: Equatable {
        /// No review: nothing claimed or watched.
        case off
        /// Any key but Esc discards; Return is not claimed (arming delay, or
        /// keystrokes were hidden from zWhisper, so a discard couldn't be seen).
        case watching
        /// As `watching`, and bare Return pastes.
        case armed
    }
    var setReviewKeys: ((ReviewKeys) -> Void)?
    /// Return confirms the pending review (false: only the Paste button does).
    private(set) var reviewReturnArmed = false
    /// Keystrokes were hidden from zWhisper at some point during this review
    /// (Secure Input on, or no Accessibility trust, which the key monitor
    /// needs): typing then couldn't discard it, so for the rest of the review
    /// Return never confirms it and only the Paste button does.
    private(set) var reviewClickOnly = false
    /// Return isn't claimed for this long after a review appears, so a
    /// keystroke already in flight can't confirm it.
    var reviewArmDelay: Duration = .milliseconds(500)
    /// A review nobody answers is discarded (kept in History) after this.
    var reviewExpiry: Duration = .seconds(120)
    private var reviewAppObserver: NSObjectProtocol?
    private var reviewWatchTask: Task<Void, Never>?

    // MARK: Modes (M5–M6)

    /// Built-in library (§6.2) + customs from modes.json (§7).
    private(set) var modes: [Mode] = BuiltInModes.all
    private var customs: [Mode] = []
    private(set) var activeMode: Mode = BuiltInModes.voiceNote
    /// Mode rewrite as it streams in during `processing` (§4: partials into the teleprompter).
    private(set) var processedText = ""
    /// Apple Intelligence off + no cloud key → actionable failure (§8/§10.4).
    private(set) var modeProcessingFailed = false
    private(set) var failedModeName = ""
    /// Increment to pulse the mode pill on mode change (§3.1, SPRING_MICRO).
    private(set) var modePulseTrigger = 0
    /// True while push-to-talk is physically held (§3.1 caption, §4.1 hold trigger).
    private(set) var holdToTalkActive = false
    /// Context capture for Super-flagged modes (§3.7); lights the §3.1 context dot.
    private(set) var capturedContext: CapturedContext?
    private(set) var contextCaptured = false

    // MARK: Vocabulary (M6)

    private(set) var vocabulary = VocabularyStore.empty

    // MARK: Models (M6)

    private(set) var modelPreferences = ModelPreferences()
    /// Why the last cloud request failed; cleared by the next success.
    private(set) var cloudFailureMessage: String?
    /// The last final pass fell back to the local model; reported once at paste.
    private var usedLocalFallback = false
    /// Real download sizes by variant, when the model repo could be reached.
    var modelSizeLabels: [String: String] = [:]
    /// Per-variant row state for the §6.4 Models screen (locals only).
    private(set) var modelStates: [String: ModelDownloadStatus] = [:]
    private var downloadTasks: [String: Task<Void, Never>] = [:]

    // MARK: Management window (M6)

    var managementScreen: ManagementScreen = .history

    // MARK: History (M4)

    private(set) var history: [HistoryEntry] = []

    private let audio: AudioCaptureEngineProtocol
    private let transcription: TranscriptionEngineProtocol
    private(set) var modeProcessor: ModeProcessorProtocol
    private let paste: PasteControllerProtocol
    private let persistence: PersistenceStore
    private let requestRecordPermission: @Sendable () async -> Bool
    private var lastPasteReceipt: PasteReceipt?
    private var lastSessionDuration: TimeInterval = 0
    private var lastAudioPath: String?
    private var levelForwardingTask: Task<Void, Never>?
    private var bufferForwardingTask: Task<Void, Never>?
    private var partialForwardingTask: Task<Void, Never>?
    private var autoStopTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    /// History entry the current result toast/reprocess belongs to (§6.3).
    private var lastHistoryEntryID: UUID?
    /// Bumped whenever a pipeline (a recording or a reprocess) takes over the
    /// state machine; an older pipeline that finishes late can't deliver.
    private var session = 0
    /// True between a start trigger and `phase = .recording`; closes the
    /// double-start window while permission/engine awaits are in flight.
    private let cloudAPIKey: @Sendable (String) -> String?
    private let captureContext: @Sendable (Bool, Bool) async -> CapturedContext?
    private let makeCloudTranscriber: @Sendable (CloudTranscriptionProvider, String?, SelfHostedServer?) -> any CloudTranscribing
    private let secureInputEnabled: @MainActor () -> Bool
    private let accessibilityTrusted: @MainActor () -> Bool
    private let focusedElement: @MainActor () -> AnyHashable?
    /// App-activation notifications (NSWorkspace's in the app; tests pass
    /// their own so other apps on the machine can't end a test's review).
    private let workspaceNotifications: NotificationCenter
    private var startInFlight = false
    private var metering = false

    /// Where a dictation start came from; PTT starts re-check the hold before
    /// recording begins (§10.1 stuck-hold mitigation).
    enum StartTrigger {
        case toggle, pushToTalk
    }

    init(
        audio: AudioCaptureEngineProtocol = AudioCaptureEngine(),
        transcription: TranscriptionEngineProtocol = TranscriptionEngine(),
        modeProcessor: ModeProcessorProtocol = ModeProcessor.makeDefault(),
        paste: PasteControllerProtocol = PasteController(),
        persistence: PersistenceStore = PersistenceStore(),
        requestRecordPermission: @escaping @Sendable () async -> Bool = AppState.requestSystemRecordPermission,
        cloudAPIKey: @escaping @Sendable (String) -> String? = { KeychainStore.apiKey(for: $0) },
        captureContext: @escaping @Sendable (_ selection: Bool, _ clipboard: Bool) async -> CapturedContext? = {
            await ContextCapture.capture(readSelectedText: $0, readClipboard: $1)
        },
        makeCloudTranscriber: @escaping @Sendable (CloudTranscriptionProvider, String?, SelfHostedServer?) -> any CloudTranscribing = {
            CloudTranscriber(provider: $0, apiKey: $1, server: $2)
        },
        secureInputEnabled: @escaping @MainActor () -> Bool = { IsSecureEventInputEnabled() },
        accessibilityTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        focusedElement: @escaping @MainActor () -> AnyHashable? = AppState.systemFocusedElement,
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        // Pinned FluidAudio revisions are in effect before any FluidAudio call.
        _ = ModelPins.installFluidRevisions
        self.audio = audio
        self.transcription = transcription
        self.modeProcessor = modeProcessor
        self.paste = paste
        self.persistence = persistence
        self.requestRecordPermission = requestRecordPermission
        self.cloudAPIKey = cloudAPIKey
        self.captureContext = captureContext
        self.makeCloudTranscriber = makeCloudTranscriber
        self.secureInputEnabled = secureInputEnabled
        self.accessibilityTrusted = accessibilityTrusted
        self.focusedElement = focusedElement
        self.workspaceNotifications = workspaceNotifications
    }

    /// The focused UI element system-wide (Accessibility), compared to tell
    /// when the user moves to another field or window during a review.
    static func systemFocusedElement() -> AnyHashable? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value
        )
        guard result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AnyHashable(value as! AXUIElement)
    }

    /// The AVCaptureDevice path is what zMeet (same team ID) ships — proven to
    /// register with TCC on both dev machines, unlike
    /// AVAudioApplication.requestRecordPermission, whose async variant never
    /// produced a prompt/entry on the Mac Studio.
    static func requestSystemRecordPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            logToStderr("mic permission undetermined — requesting (TCC prompt)")
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            logToStderr("mic permission request → \(granted)")
            return granted
        default: return false
        }
    }

    // MARK: Model & vocabulary (M3)

    /// First-launch model download (with progress) + load, then vocabulary (§6.5).
    /// Loads the persisted §6.4 active model when one is set and downloaded.
    func prepareTranscription() async {
        guard case .notStarted = modelStatus else { return }
        modelStatus = .downloading(0)
        do {
            await loadModelPreferences()
            await finishPartialActiveModel()
            if let activeID = modelPreferences.activeLocalID,
               ModelDownloadManager.isDownloaded(variant: activeID)
            {
                do {
                    try await transcription.loadModel(activeID)
                } catch let error as ModelIntegrityError {
                    // The files failed their hash check and were deleted:
                    // start over like a fresh install (pinned download).
                    Self.logToStderr("model integrity check failed (\(activeID)): \(error)")
                    if activeCloudProvider == nil {
                        try await transcription.load { [weak self] fraction in
                            Task { @MainActor in self?.modelStatus = .downloading(fraction) }
                        }
                    }
                } catch where activeCloudProvider != nil {
                    // Cloud transcribes; the local model is only the preview.
                }
            } else if activeCloudProvider != nil {
                // Cloud needs no download; a model already on disk still gives
                // the live preview and the fallback.
                if let installed = ModelCatalogEntry.locals.first(where: { ModelDownloadManager.isDownloaded(variant: $0.id) }) {
                    try? await transcription.loadModel(installed.id)
                }
            } else {
                try await transcription.load { [weak self] fraction in
                    Task { @MainActor in self?.modelStatus = .downloading(fraction) }
                }
            }
            modelStatus = .ready
        } catch {
            modelStatus = .failed
        }
        await loadVocabulary()
    }

    /// The chosen local model is on disk but lacks files this build pins: an
    /// interrupted download, or an update that needs a new file (Nemotron's
    /// v2 encoder in FluidAudio 0.18.4). Finish its pinned download, which
    /// fetches only the gap, instead of falling back to the default model.
    private func finishPartialActiveModel() async {
        guard let activeID = modelPreferences.activeLocalID,
              !ModelDownloadManager.isDownloaded(variant: activeID),
              ModelPins.hasPartialInstall(activeID)
        else { return }
        Self.logToStderr("finishing the download of \(activeID)")
        do {
            _ = try await ModelDownloadManager().download(variant: activeID) { [weak self] update in
                Task { @MainActor in self?.modelStatus = .downloading(update.fraction) }
            }
        } catch {
            Self.logToStderr("finishing \(activeID) failed: \(error)")
        }
        await loadModelPreferences()
    }

    func loadVocabulary() async {
        vocabulary = (try? await persistence.load(VocabularyStore.self, from: "vocabulary.json")) ?? .empty
        await transcription.setVocabulary(vocabulary.customWords.map(\.text))
    }

    // MARK: Vocabulary (M6)

    /// §6.5: add returns false on duplicate (input shakes + red ring).
    @discardableResult
    func addVocabularyWord(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !vocabulary.customWords.contains(where: { $0.text.localizedCaseInsensitiveCompare(trimmed) == .orderedSame })
        else { return false }
        vocabulary.customWords.append(Word(id: UUID(), text: trimmed, useCount: 0, lastUsedAt: nil))
        vocabularyDidChange()
        return true
    }

    func removeVocabularyWord(id: UUID) {
        vocabulary.customWords.removeAll { $0.id == id }
        vocabularyDidChange()
    }

    func addReplacement(trigger: String, replacement: String) {
        vocabulary.replacements.append(Replacement(id: UUID(), trigger: trigger, replacement: replacement))
        vocabularyDidChange()
    }

    func updateReplacement(_ replacement: Replacement) {
        guard let index = vocabulary.replacements.firstIndex(where: { $0.id == replacement.id }) else { return }
        vocabulary.replacements[index] = replacement
        vocabularyDidChange()
    }

    func removeReplacement(id: UUID) {
        vocabulary.replacements.removeAll { $0.id == id }
        vocabularyDidChange()
    }

    /// §6.5 text replacements: deterministic whole-word, case-insensitive swap
    /// applied to the final transcript before mode processing, so both Voice
    /// Note and LLM rewrite modes honor them (and the LLM sees the real value).
    private func applyingReplacements(to text: String) -> String {
        var result = text
        for entry in vocabulary.replacements {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: entry.trigger) + "\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: NSRegularExpression.escapedTemplate(for: entry.replacement)
            )
        }
        return result
    }

    /// §6.5/§7: useCount/lastUsedAt increment when a word appears in a final transcript.
    private func noteVocabularyUsage(in text: String) {
        var changed = false
        for index in vocabulary.customWords.indices {
            let word = vocabulary.customWords[index]
            if text.localizedCaseInsensitiveContains(word.text) {
                vocabulary.customWords[index].useCount += 1
                vocabulary.customWords[index].lastUsedAt = .now
                changed = true
            }
        }
        if changed {
            vocabularyDidChange()
        }
    }

    private func vocabularyDidChange() {
        Task { await persistence.saveDebounced(vocabulary, to: "vocabulary.json") }
        let words = vocabulary.customWords.map(\.text)
        Task { await transcription.setVocabulary(words) }
    }

    // MARK: Models (M6)

    func loadModelPreferences() async {
        modelPreferences = (try? await persistence.load(ModelPreferences.self, from: "models.json")) ?? ModelPreferences()
        if let cloudID = modelPreferences.activeCloudID {
            if let provider = CloudTranscriptionProvider(rawValue: cloudID), isCloudProviderReady(provider) {
                modelStates[cloudID] = .active
            } else {
                modelPreferences.activeCloudID = nil
            }
        }
        for entry in ModelCatalogEntry.locals {
            if modelPreferences.activeCloudID == nil, modelPreferences.activeLocalID == entry.id, ModelDownloadManager.isDownloaded(variant: entry.id) {
                modelStates[entry.id] = .active
            } else if ModelDownloadManager.isDownloaded(variant: entry.id) {
                modelStates[entry.id] = .downloaded
            } else {
                modelStates[entry.id] = .none
            }
        }
    }

    private func saveModelPreferences() {
        Task { await persistence.saveDebounced(modelPreferences, to: "models.json") }
    }

    func toggleModelFavorite(id: String) {
        if modelPreferences.favoriteIDs.contains(id) {
            modelPreferences.favoriteIDs.removeAll { $0 == id }
        } else {
            modelPreferences.favoriteIDs.append(id)
        }
        saveModelPreferences()
    }

    /// §6.4: max 2 concurrent downloads; further taps queue.
    func downloadModel(_ id: String) {
        guard modelStates[id] == .none || modelStates[id] == nil else { return }
        if downloadTasks.count >= 2 {
            modelStates[id] = .queued
            return
        }
        startModelDownload(id)
    }

    private func startModelDownload(_ id: String) {
        modelStates[id] = .downloading(progress: 0, bytesPerSecond: 0)
        let tracker = DownloadSpeedTracker()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await ModelDownloadManager().download(variant: id) { progress in
                    let speed = tracker.sample(bytes: progress.bytes)
                    Task { @MainActor in
                        if case .downloading = self.modelStates[id] {
                            self.modelStates[id] = .downloading(progress: progress.fraction, bytesPerSecond: speed)
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                self.modelStates[id] = .downloaded
            } catch {
                if !Task.isCancelled {
                    Self.logToStderr("model download failed (\(id)): \(error)")
                }
                self.modelStates[id] = .none
            }
            self.downloadTasks.removeValue(forKey: id)
            self.startNextQueuedDownload()
        }
        downloadTasks[id] = task
    }

    private func startNextQueuedDownload() {
        guard downloadTasks.count < 2,
              let next = modelStates.first(where: { $0.value == .queued })?.key
        else { return }
        startModelDownload(next)
    }

    func cancelModelDownload(_ id: String) {
        if modelStates[id] == .queued {
            modelStates[id] = .none
            return
        }
        downloadTasks[id]?.cancel()
        downloadTasks.removeValue(forKey: id)
        modelStates[id] = .none
        startNextQueuedDownload()
    }

    func deleteModelDownload(_ id: String) {
        try? ModelDownloadManager.delete(variant: id)
        if modelStates[id] == .active {
            modelStates[id] = .none
            modelPreferences.activeLocalID = nil
            saveModelPreferences()
        } else {
            modelStates[id] = .none
        }
    }

    /// Replaces the catalog's fallback size labels; a failed fetch keeps the fallback.
    func refreshModelSizes() async {
        guard modelSizeLabels.isEmpty else { return }
        await withTaskGroup(of: (String, String?).self) { group in
            for entry in ModelCatalogEntry.locals {
                group.addTask { (entry.id, await ModelDownloadManager.fetchSizeLabel(forVariant: entry.id)) }
            }
            for await (id, label) in group {
                if let label { modelSizeLabels[id] = label }
            }
        }
    }

    /// §6.4 Set Active: reloads the transcription engine on the new variant.
    func setActiveModel(_ id: String) {
        guard ModelDownloadManager.isDownloaded(variant: id) else { return }
        Task { @MainActor in
            do {
                try await transcription.loadModel(id)
                clearActiveState()
                modelStates[id] = .active
                modelPreferences.activeLocalID = id
                modelPreferences.activeCloudID = nil
                cloudFailureMessage = nil
                saveModelPreferences()
                Self.logToStderr("active model: \(id)")
            } catch {
                Self.logToStderr("setActiveModel failed (\(id)): \(error)")
                // Failed its hash check and was deleted: show it as not downloaded.
                if error is ModelIntegrityError { modelStates[id] = ModelDownloadManager.isDownloaded(variant: id) ? .downloaded : .none }
            }
        }
    }

    var activeCloudProvider: CloudTranscriptionProvider? {
        modelPreferences.activeCloudID.flatMap(CloudTranscriptionProvider.init(rawValue:))
    }

    /// A key for the hosted providers; a valid server URL and model for self-hosted
    /// (whose key is optional).
    func isCloudProviderReady(_ provider: CloudTranscriptionProvider) -> Bool {
        provider == .selfHosted
            ? modelPreferences.selfHostedServer?.isValid == true
            : hasCloudAPIKey(for: provider.keychainAccount)
    }

    func saveSelfHostedServer(_ server: SelfHostedServer, apiKey: String) {
        modelPreferences.selfHostedServer = server
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            KeychainStore.setAPIKey(key, for: CloudTranscriptionProvider.selfHosted.keychainAccount)
        }
        saveModelPreferences()
    }

    func removeSelfHostedServer() {
        modelPreferences.selfHostedServer = nil
        saveModelPreferences()
        removeCloudAPIKey(for: CloudTranscriptionProvider.selfHosted.keychainAccount)
    }

    /// Requires the provider to be ready. From here on, final transcripts go to it.
    func setActiveCloudModel(_ id: String) {
        guard let provider = CloudTranscriptionProvider(rawValue: id), isCloudProviderReady(provider) else { return }
        clearActiveState()
        modelStates[id] = .active
        modelPreferences.activeCloudID = id
        cloudFailureMessage = nil
        // Cloud works even if the local model failed to download.
        if modelStatus == .failed { modelStatus = .ready }
        saveModelPreferences()
        Self.logToStderr("active model: \(id) (cloud)")
    }

    private func clearActiveState() {
        for key in modelStates.keys where modelStates[key] == .active {
            modelStates[key] = CloudTranscriptionProvider(rawValue: key) == nil ? .downloaded : ModelDownloadStatus.none
        }
    }

    /// Back to on-device when the active provider's key goes away.
    func removeCloudAPIKey(for account: String) {
        KeychainStore.deleteAPIKey(for: account)
        if account == CloudProviderConfig.openAI.keychainAccount {
            modeProcessor = ModeProcessor.makeDefault()
        }
        guard activeCloudProvider?.keychainAccount == account else { return }
        clearActiveState()
        modelPreferences.activeCloudID = nil
        cloudFailureMessage = nil
        saveModelPreferences()
        let isInstalled = { (id: String) in ModelDownloadManager.isDownloaded(variant: id) }
        if let local = modelPreferences.activeLocalID.flatMap({ isInstalled($0) ? $0 : nil })
            ?? ModelCatalogEntry.locals.first(where: { isInstalled($0.id) })?.id
        {
            setActiveModel(local)
            return
        }
        modelStatus = .downloading(0)
        Task { @MainActor in
            do {
                try await transcription.load { [weak self] fraction in
                    Task { @MainActor in self?.modelStatus = .downloading(fraction) }
                }
                modelStates[ModelDownloadManager.defaultModelName] = .active
                modelStatus = .ready
            } catch {
                modelStatus = .failed
            }
        }
    }

    /// Cloud when a provider is active. Translate-to-English stays local: only
    /// Groq has a translation endpoint. A failure falls back to the local model
    /// so the dictation isn't lost; if there is none, the failure propagates.
    private func finalTranscript(for audio: AVAudioPCMBuffer) async throws -> Transcript {
        guard let provider = activeCloudProvider, !settings.translateToEnglish, isCloudProviderReady(provider) else {
            return try await transcription.transcribeFinal(audio)
        }
        do {
            let transcriber = makeCloudTranscriber(provider, cloudAPIKey(provider.keychainAccount), modelPreferences.selfHostedServer)
            let text = try await transcriber.transcribe(
                wav: WAVEncoder.data(from: audio),
                language: settings.language == "auto" ? nil : settings.language,
                vocabulary: vocabulary.customWords.map(\.text)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            await transcription.resetStream()
            cloudFailureMessage = nil
            let segments = text.isEmpty ? [] : [TranscriptSegment(text: text, start: 0, end: lastSessionDuration)]
            return Transcript(text: text, segments: segments)
        } catch {
            guard case .transcribing = phase else { throw error } // cancelled
            let message = (error as? CloudTranscriptionError)?.message(for: provider) ?? "\(provider.name) request failed."
            cloudFailureMessage = message
            Self.logToStderr("cloud transcription failed: \(message)")
            let transcript = try await transcription.transcribeFinal(audio)
            usedLocalFallback = true
            return transcript
        }
    }

    /// §6.4 ApiKeyPopover: key → Keychain. Only the rewrite key affects the
    /// rewrite backends (§6); transcription keys leave them alone.
    func saveCloudAPIKey(_ key: String, for account: String) {
        KeychainStore.setAPIKey(key, for: account)
        if account == CloudProviderConfig.openAI.keychainAccount {
            modeProcessor = ModeProcessor.makeDefault()
        }
    }

    func hasCloudAPIKey(for account: String) -> Bool {
        cloudAPIKey(account) != nil
    }

    // MARK: History (M4)

    func loadHistory() async {
        history = (try? await persistence.load([HistoryEntry].self, from: "history.json")) ?? []
        // Recordings no History entry points to (cancelled or failed
        // dictations, including ones older builds left behind) are removed.
        var keep = Set(history.compactMap(\.audioPath))
        if let current = await audio.sessionAudioRelativePath { keep.insert(current) }
        await persistence.removeUnreferencedAudio(keeping: keep)
    }

    /// Newest first, soft-capped at 1000 entries (§7).
    func appendHistory(_ entry: HistoryEntry) {
        history.insert(entry, at: 0)
        if history.count > 1000 {
            // Trimmed rows' session audio must go too — otherwise recordings
            // accumulate in Application Support forever with no UI surface.
            let trimmed = history.suffix(from: 1000)
            for path in trimmed.compactMap(\.audioPath) {
                Task { await persistence.deleteFile(path) }
            }
            history.removeLast(history.count - 1000)
        }
        Task { await persistence.saveDebounced(history, to: "history.json") }
    }

    private func replaceHistory(_ entry: HistoryEntry) {
        guard let index = history.firstIndex(where: { $0.id == entry.id }) else { return }
        history[index] = entry
        Task { await persistence.saveDebounced(history, to: "history.json") }
    }

    func deleteHistory(id: UUID) {
        guard let index = history.firstIndex(where: { $0.id == id }) else { return }
        let entry = history.remove(at: index)
        if let path = entry.audioPath {
            Task { await persistence.deleteFile(path) }
        }
        Task { await persistence.saveDebounced(history, to: "history.json") }
    }

    func audioURL(for entry: HistoryEntry) -> URL? {
        guard let path = entry.audioPath else { return nil }
        return persistence.directory.appendingPathComponent(path)
    }

    // MARK: Modes (M5–M6)

    func mode(for id: UUID) -> Mode {
        modes.first { $0.id == id } ?? BuiltInModes.voiceNote
    }

    func loadModes() async {
        // First launch seeds the §6.2 customs (Slack Update, Support Reply).
        customs = (try? await persistence.load([Mode].self, from: "modes.json")) ?? BuiltInModes.seededCustoms
        modes = BuiltInModes.all + customs
    }

    private func saveModes() {
        Task { await persistence.saveDebounced(customs, to: "modes.json") }
    }

    /// §6.2 editor Save. New modes get the next free ⌘ index (prototype `nextShortcut`).
    @discardableResult
    func addCustomMode(_ mode: Mode) -> Mode {
        var mode = mode
        if mode.shortcutIndex == nil {
            mode.shortcutIndex = nextFreeShortcutIndex()
        }
        customs.append(mode)
        modes = BuiltInModes.all + customs
        saveModes()
        return mode
    }

    func updateCustomMode(_ mode: Mode) {
        guard let index = customs.firstIndex(where: { $0.id == mode.id }) else { return }
        customs[index] = mode
        modes = BuiltInModes.all + customs
        if activeMode.id == mode.id {
            activeMode = mode
        }
        saveModes()
    }

    /// §6.2 delete alert: custom modes only (built-ins can't be deleted).
    func deleteCustomMode(id: UUID) {
        customs.removeAll { $0.id == id }
        modes = BuiltInModes.all + customs
        if activeMode.id == id {
            activeMode = BuiltInModes.voiceNote
        }
        saveModes()
    }

    /// §6.2 ⋯ menu Duplicate.
    @discardableResult
    func duplicateMode(_ mode: Mode) -> Mode {
        var copy = mode
        copy = Mode(
            id: UUID(),
            name: mode.name + " copy",
            icon: mode.icon,
            colorHex: mode.colorHex,
            description: mode.description,
            instructions: mode.instructions,
            readsSelectedText: mode.readsSelectedText,
            readsClipboard: mode.readsClipboard,
            autoActivationRules: mode.autoActivationRules,
            shortcutIndex: nil,
            isBuiltIn: false
        )
        return addCustomMode(copy)
    }

    func nextFreeShortcutIndex() -> Int? {
        (1 ... 9).first { index in !modes.contains { $0.shortcutIndex == index } }
    }

    /// §6.2 live preview "Sample": runs the mode over the generic sample.
    func previewMode(_ mode: Mode) -> AsyncThrowingStream<String, Error> {
        modeProcessor.process(raw: BuiltInModes.newModeSample, mode: mode, context: nil, personalContext: settings.personalContext)
    }

    /// §6.2 auto-activation (app-level v1): first mode with a rule matching the
    /// frontmost app's display name. Pure — unit-tested without NSWorkspace.
    func modeMatchingRules(frontmostApp: String) -> Mode? {
        modes.first { mode in
            mode.autoActivationRules.contains { $0.appName == frontmostApp }
        }
    }

    /// Live mode switch (§4.2 ⌘1–7): updates `activeMode` only — transcription
    /// is mode-agnostic, nothing restarts; processing uses the mode at stop time.
    func setActiveMode(_ mode: Mode) {
        guard mode.id != activeMode.id else { return }
        activeMode = mode
        modePulseTrigger += 1
        switcher?.dismiss()
    }

    /// Mode pill tap → the §3.4 switcher panel below the pill.
    func toggleSwitcher() {
        guard let popover, let switcher else { return }
        switcher.toggle(below: popover.modePillScreenRect())
    }

    func switchMode(shortcutIndex: Int) {
        Self.logToStderr("switchMode ⌘\(shortcutIndex)")
        guard let mode = modes.first(where: { $0.shortcutIndex == shortcutIndex }) else { return }
        setActiveMode(mode)
    }

    /// ⌥⇧K cycle (§3.5) and toast Reprocess advance (§4.3), in ⌘-index order.
    func nextModeInCycle(after mode: Mode) -> Mode {
        let ordered = modes.sorted { ($0.shortcutIndex ?? 99) < ($1.shortcutIndex ?? 99) }
        guard let index = ordered.firstIndex(where: { $0.id == mode.id }) else {
            return ordered.first ?? BuiltInModes.voiceNote
        }
        return ordered[(index + 1) % ordered.count]
    }

    func cycleMode() {
        setActiveMode(nextModeInCycle(after: activeMode))
    }

    /// §4.3 Reprocess (from toast): restore the pre-paste clipboard, advance to
    /// the next mode in cycle order, reprocess the same utterance, re-paste.
    /// Valid from `pasted` (toast is up) and `idle` (toast outlives the popover).
    func reprocess() {
        guard let transcript = lastTranscript, !startInFlight else { return }
        switch phase {
        case .idle, .pasted: break
        default: return
        }
        setActiveMode(nextModeInCycle(after: activeMode))
        toast?.dismiss()
        // Claim the state machine now: a start trigger arriving during the
        // clipboard undo below sees a busy phase and is refused.
        session += 1
        let mine = session
        let context = capturedContext
        phase = .processing
        processedText = ""
        summonPopover()
        transcriptionTask = Task { @MainActor in
            // Only a real ⌘V paste has something to undo (AX-degraded and
            // auto-paste-off paths leave the transcript on the clipboard).
            if let receipt = lastPasteReceipt, receipt.didPaste {
                await paste.undo(receipt)
            }
            _ = await processAndPaste(transcript, context: context, reprocess: true, session: mine)
        }
    }

    // MARK: Dictation actions (architecture §4 triggers)

    /// Spec §4.1: ⌥⇧Space toggle — idle starts recording, recording stops.
    func toggleDictation() {
        switch phase {
        case .idle: startDictation()
        case .recording: stopDictation()
        case .reviewing:
            // A new dictation replaces the one waiting for review.
            discardReview()
            startDictation()
        case .transcribing, .processing, .pasting, .pasted: break
        }
    }

    /// §4.1 push-to-talk: key down (not repeat, no modifiers) starts; key up
    /// stops + pastes. Right ⌘ is the default hold key.
    func startPushToTalk() {
        if case .reviewing = phase { discardReview() }
        guard case .idle = phase, !holdToTalkActive else {
            Self.logToStderr("ptt start ignored (phase: \(phase), holdToTalkActive: \(holdToTalkActive))")
            return
        }
        holdToTalkActive = true
        startDictation(trigger: .pushToTalk)
    }

    func stopPushToTalk() {
        guard holdToTalkActive else { return }
        holdToTalkActive = false
        if case .recording = phase {
            stopDictation()
        }
    }

    func startDictation(trigger: StartTrigger = .toggle) {
        guard case .idle = phase, !startInFlight else {
            Self.logToStderr("dictation start ignored (phase: \(phase), startInFlight: \(startInFlight))")
            return
        }
        startInFlight = true
        Self.logToStderr("dictation start (trigger: \(trigger))")
        Task { @MainActor in
            defer { startInFlight = false }
            audioFailure = nil
            // No input hardware → don't ask TCC (there is nothing to grant;
            // the app would never even appear in System Settings →
            // Microphone). Say what's actually wrong instead (§8).
            guard audio.inputIsAvailable() else {
                Self.logToStderr("dictation start: no input device detected")
                audioFailure = "No microphone found — connect one and try again."
                summonPopover()
                return
            }
            guard await requestRecordPermission() else {
                Self.logToStderr("dictation start: mic permission denied")
                micDenied = true
                summonPopover()
                return
            }
            micDenied = false
            guard modelStatus == .ready else {
                Self.logToStderr("dictation start: model not ready (\(modelStatus))")
                summonPopover()
                return
            }
            // §6.2 auto-activation rules (app-level in v1; Safari domain inert):
            // a mode whose rule matches the frontmost app becomes active.
            let frontmost = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
            if let matched = modeMatchingRules(frontmostApp: frontmost), matched.id != activeMode.id {
                setActiveMode(matched)
            }
            do {
                try await audio.start()
            } catch {
                Self.logToStderr("audio start failed: \(error)")
                audioFailure = "Couldn't start the microphone — try again."
                summonPopover()
                return
            }
            // §4.1/§10.1: a PTT release that landed while the engine was
            // starting must not leave a held-less recording running.
            if trigger == .pushToTalk, !holdToTalkActive {
                await audio.cancel()
                return
            }
            // Something else took over while the engine started: this start loses.
            guard case .idle = phase else {
                Self.logToStderr("dictation start abandoned (phase: \(phase))")
                await audio.cancel()
                return
            }
            session += 1
            phase = .recording(startedAt: .now)
            ZWSoundEffects.play(.recordStart, style: settings.soundEffectsStyle)
            if isDocked {
                // Recording always shows the recording pill's content — even
                // from the right-click "Expand window" state, which otherwise
                // squishes the full Main chrome into the pill frame.
                dockedExpanded = false
                popover?.animateDockedFrame(expanded: true)
            }
            partialText = ""
            transcriptText = ""
            processedText = ""
            transcriptionFailed = false
            modeProcessingFailed = false
            contextCaptured = false
            capturedContext = nil
            summonPopover()
            waveform.beginLive()
            startLevelForwarding()
            startBufferForwarding()
            startPartialForwarding()
            startContextCapture()
            scheduleAutoStop()
        }
    }

    /// §3.7: context capture runs in parallel with recording start against the
    /// 600ms §7 CONTEXT_MS budget; the dot lights when capture lands.
    private func startContextCapture() {
        let mode = activeMode
        guard mode.readsSelectedText || mode.readsClipboard else { return }
        Task { @MainActor in
            let context = await captureContext(mode.readsSelectedText, mode.readsClipboard)
            guard case .recording = phase else { return }
            capturedContext = context
            contextCaptured = context != nil
        }
    }

    /// §4: stop → settle → transcribing → (processing) → pasting → pasted.
    func stopDictation() {
        guard case .recording = phase else { return }
        autoStopTask?.cancel()
        // Leave .recording synchronously: a second stop inside the audio.stop()
        // await below would otherwise start a duplicate transcription pipeline
        // and orphan this task's cancellation handle.
        phase = .transcribing
        let mine = session
        transcriptionTask = Task { @MainActor in
            let sessionAudio = await audio.stop()
            ZWSoundEffects.play(.recordStop, style: settings.soundEffectsStyle)
            lastSessionDuration = Double(sessionAudio.frameLength) / 16_000
            let audioPath = await audio.sessionAudioRelativePath
            lastAudioPath = audioPath
            // Every exit that leaves no History entry (and no pending review,
            // which records one) deletes this dictation's recording.
            var kept = false
            defer { if !kept { discardRecording(audioPath) } }
            guard case .transcribing = phase, session == mine else { return } // cancelled during stop
            waveform.beginSettle(now: .now, barCount: popoverSize == .main ? 48 : 28)
            do {
                let started = ContinuousClock.now
                let transcript = try await finalTranscript(for: sessionAudio)
                let elapsed = ContinuousClock.now - started
                Self.logToStderr("final transcription pass: \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)ms, \(transcript.text.count) chars")
                guard case .transcribing = phase else { return } // cancelled meanwhile
                // §6.5: deterministic replacements land before processing.
                let replaced = applyingReplacements(to: transcript.text)
                lastTranscript = Transcript(text: replaced, segments: transcript.segments)
                transcriptText = replaced
                partialText = ""
                noteVocabularyUsage(in: replaced)
            } catch {
                guard case .transcribing = phase else { return }
                transcriptionFailed = true
                phase = .idle
                return
            }
            guard let transcript = lastTranscript else {
                phase = .idle
                return
            }
            // The context this pipeline sends is fixed here; later writes to
            // capturedContext (a new dictation) can't change what it reviews.
            kept = await processAndPaste(transcript, context: capturedContext, reprocess: false, session: mine)
        }
    }

    /// A dictation that ends without a History entry takes its recording
    /// with it (nothing else could ever reach or delete the file).
    private func discardRecording(_ path: String?) {
        guard let path else { return }
        if lastAudioPath == path { lastAudioPath = nil }
        Task { await persistence.deleteFile(path) }
    }

    /// §4: Voice Note short-circuits to pasting (§7 identity); other modes
    /// stream the rewrite into the teleprompter (≤700ms to first token, §7).
    /// Returns true when the result reached History or a pending review.
    /// `context` is what this pipeline sends to the model; it alone decides
    /// whether the result is reviewed, and the output is accumulated here,
    /// never read back from shared state another pipeline could write.
    private func processAndPaste(_ transcript: Transcript, context: CapturedContext?, reprocess: Bool, session mine: Int) async -> Bool {
        let mode = activeMode
        let sent = PasteGuard.sentContext(mode: mode, context: context)
        guard !mode.isIdentity else {
            guard session == mine else { return false }
            return await pasteAndFinish(raw: transcript.text, processed: transcript.text, mode: mode, reprocess: reprocess, sent: sent)
        }
        phase = .processing
        processedText = ""
        modeProcessingFailed = false
        let started = ContinuousClock.now
        var loggedFirstToken = false
        var output = ""
        do {
            for try await chunk in modeProcessor.process(raw: transcript.text, mode: mode, context: context, personalContext: settings.personalContext) {
                guard case .processing = phase, session == mine else { return false } // cancelled or superseded
                if !loggedFirstToken {
                    let elapsed = ContinuousClock.now - started
                    Self.logToStderr("processing first token: \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)ms (\(mode.name))")
                    loggedFirstToken = true
                }
                output = chunk
                processedText = chunk
            }
        } catch {
            guard case .processing = phase, session == mine else { return false }
            modeProcessingFailed = true
            failedModeName = mode.name
            phase = .idle
            return false
        }
        guard case .processing = phase, session == mine else { return false }
        let accumulated = output.isEmpty ? transcript.text : output
        let processed = OutputScrub.stripChatWrappers(accumulated, fallback: transcript.text)
        transcriptText = processed
        return await pasteAndFinish(raw: transcript.text, processed: processed, mode: mode, reprocess: reprocess, sent: sent)
    }

    /// §4.3 stop → paste sequence: paste at the caret, "Pasted to {app}",
    /// history entry, result toast (6s), popover closes 700ms after pasted.
    private func pasteAndFinish(raw: String, processed: String, mode: Mode, reprocess: Bool, sent: PasteGuard.SentContext) async -> Bool {
        // Nothing usable came back (silence, hallucination-free empty pass):
        // no paste, no history entry (§4: cancel-like no-op) — but the flow
        // is over, so close/collapse like any other completion. The caller
        // deletes the recording (a reprocess keeps its entry's).
        guard !processed.isEmpty else {
            phase = .idle
            dismissPopover()
            return false
        }
        // Screen context is untrusted: when a mode sent the selection or the
        // clipboard to the model, nothing is typed until the user has read
        // the result and pressed Return (PasteGuard).
        if sent.any {
            beginReview(PendingReview(
                raw: raw, processed: processed, mode: mode, reprocess: reprocess,
                targetPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                targetApp: NSWorkspace.shared.frontmostApplication?.localizedName ?? "",
                sent: sent
            ))
            return true
        }
        await deliver(raw: raw, processed: processed, mode: mode, reprocess: reprocess)
        return true
    }

    /// Paste (or copy), history, toast, auto-close: the end of every dictation
    /// that isn't discarded.
    private func deliver(raw: String, processed: String, mode: Mode, reprocess: Bool) async {
        phase = .pasting
        var receipt: PasteReceipt?
        if settings.autoPaste {
            receipt = try? await paste.paste(text: processed, restoreClipboard: settings.restoreClipboard)
        } else {
            await paste.copy(text: processed)
        }
        lastPasteReceipt = receipt

        if let receipt, receipt.didPaste {
            pasteSubtitle = receipt.targetApp.isEmpty ? "Pasted" : "Pasted to \(receipt.targetApp)"
        } else if settings.autoPaste, receipt != nil {
            pasteSubtitle = "Press ⌘V to paste" // AX degraded path (§8)
        } else {
            pasteSubtitle = "Saved to clipboard"
        }
        if usedLocalFallback {
            pasteSubtitle += " · used on-device"
            usedLocalFallback = false
        }
        phase = .pasted(appName: receipt?.targetApp ?? "")

        recordHistory(raw: raw, processed: processed, mode: mode, reprocess: reprocess, targetApp: receipt?.targetApp)

        let words = processed.split(separator: " ").count
        if settings.showResultToast {
            toast?.show(ResultToast(
                words: words,
                duration: lastSessionDuration,
                subtitle: pasteSubtitle,
                canUndo: receipt?.didPaste == true,
                canReprocess: lastTranscript != nil
            )) { [weak self] in
                self?.undoLastPaste()
            } onReprocess: { [weak self] in
                self?.reprocess()
            }
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, case .pasted = self.phase else { return }
            self.phase = .idle
            // §6.6 "Always close window after dictation"; the docked indicator
            // always collapses (otherwise Esc/⌘-digits would stay claimed at idle).
            if self.settings.alwaysCloseWindowAfterDictation || self.isDocked {
                self.dismissPopover(style: .pasted)
            }
        }
    }

    /// `unreviewed`: a context-mode result discarded from review, never
    /// approved; History marks it and shows it the way the review does.
    private func recordHistory(raw: String, processed: String, mode: Mode, reprocess: Bool, targetApp: String?, unreviewed: Bool = false) {
        if reprocess {
            // §6.3 per-entry reprocess history (undo stack). Target the entry
            // this toast belongs to — the user may have deleted it from the
            // History window while the toast was up.
            if let id = lastHistoryEntryID, let last = history.first(where: { $0.id == id }) {
                var updated = last
                updated.undoStack.append(ProcessedVersion(modeID: last.modeID, text: last.processedText, createdAt: .now))
                updated.modeID = mode.id
                updated.processedText = processed
                updated.unreviewed = unreviewed ? true : nil
                replaceHistory(updated)
            }
        } else {
            let entry = HistoryEntry(
                id: UUID(),
                createdAt: Date.now,
                duration: lastSessionDuration,
                modeID: mode.id,
                rawTranscript: raw,
                processedText: processed,
                audioPath: lastAudioPath,
                segments: lastTranscript?.segments ?? [],
                undoStack: [],
                targetApp: targetApp,
                unreviewed: unreviewed ? true : nil
            )
            lastHistoryEntryID = entry.id
            appendHistory(entry)
        }
    }

    // MARK: Review before paste (PasteGuard)

    /// Shows the result and waits. Switching apps or typing anything but
    /// Return/Esc discards it, so a later Return elsewhere can't paste it.
    private func beginReview(_ review: PendingReview) {
        Self.logToStderr("review before paste (\(review.mode.name) read screen context)")
        pendingReview = review
        transcriptText = review.processed
        phase = .reviewing
        if isDocked, !dockedExpanded {
            expandDockedWindow()
        } else if !isPopoverOpen {
            summonPopover()
        }
        // Every size gets the full review layout (Mini has no room for it);
        // the user's size comes back when the review ends.
        popover?.animateReviewFrame()
        reviewReturnArmed = false
        reviewClickOnly = !keystrokesVisible()
        setReviewKeys?(.watching)
        watchReview(review)
        let ownPID = NSRunningApplication.current.processIdentifier
        reviewAppObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            Task { @MainActor in
                guard let self, let review = self.pendingReview,
                      pid != review.targetPID, pid != ownPID else { return }
                Self.logToStderr("review discarded: another app became active (pid \(pid.map(String.init) ?? "?"))")
                self.discardReview(dismiss: true)
            }
        }
    }

    /// Arms Return after a short delay, and only while keystrokes can be
    /// watched: under Secure Input the discard monitors see nothing, so Return
    /// stays unclaimed and only the Paste button confirms. Moving focus to
    /// another field or window, or leaving the review unanswered, discards it.
    private func watchReview(_ review: PendingReview) {
        reviewWatchTask?.cancel()
        let focus = focusedElement()
        let started = ContinuousClock.now
        let armDelay = reviewArmDelay
        // Holds AppState only for each check, never across the sleeps.
        reviewWatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: armDelay)
            while !Task.isCancelled, self?.checkReview(review, focus: focus, started: started) == true {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// One watcher tick; false once the review has ended.
    private func checkReview(_ review: PendingReview, focus: AnyHashable?, started: ContinuousClock.Instant) -> Bool {
        guard pendingReview?.id == review.id else { return false }
        if ContinuousClock.now - started >= reviewExpiry {
            Self.logToStderr("review expired; discarded to History")
            discardReview(dismiss: true)
            return false
        }
        if let focus, let now = focusedElement(), now != focus {
            Self.logToStderr("review discarded: focus moved")
            discardReview(dismiss: true)
            return false
        }
        // Sticky: keys typed while hidden were never seen by the discard
        // monitor, so the review can't trust Return again once they were.
        if !keystrokesVisible() { reviewClickOnly = true }
        let arm = !reviewClickOnly
        if reviewReturnArmed != arm {
            reviewReturnArmed = arm
            setReviewKeys?(arm ? .armed : .watching)
        }
        return true
    }

    /// zWhisper sees other keystrokes right now: the global key monitor
    /// needs Accessibility trust, and Secure Input hides keys from it.
    private func keystrokesVisible() -> Bool {
        accessibilityTrusted() && !secureInputEnabled()
    }

    private func endReview() -> PendingReview? {
        guard case .reviewing = phase, let review = pendingReview else { return nil }
        pendingReview = nil
        reviewWatchTask?.cancel()
        reviewWatchTask = nil
        reviewReturnArmed = false
        reviewClickOnly = false
        setReviewKeys?(.off)
        popover?.animateFrame(to: popoverSize)
        if let observer = reviewAppObserver {
            workspaceNotifications.removeObserver(observer)
            reviewAppObserver = nil
        }
        return review
    }

    /// The Return hotkey. Checked again at the keypress itself, which closes
    /// the gap between watcher ticks: if keys are hidden now (or were at any
    /// point), Return does nothing and only the Paste button can confirm.
    func confirmReviewWithReturn() {
        guard pendingReview != nil else { return }
        if !keystrokesVisible() { reviewClickOnly = true }
        guard reviewReturnArmed, !reviewClickOnly else {
            Self.logToStderr("review: Return ignored (keystrokes were hidden; click Paste)")
            if reviewReturnArmed {
                reviewReturnArmed = false
                setReviewKeys?(.watching)
            }
            return
        }
        confirmReview()
    }

    /// The Paste button (and an armed Return): types the reviewed result into
    /// the app it was for.
    func confirmReview() {
        guard let review = endReview() else { return }
        Task { @MainActor in
            await deliver(raw: review.raw, processed: review.processed, mode: review.mode, reprocess: review.reprocess)
        }
    }

    /// Esc / "Discard" / switching away: nothing is typed or copied; the
    /// result is kept in History so it isn't lost.
    func discardReview(dismiss: Bool = false) {
        guard let review = endReview() else { return }
        recordHistory(raw: review.raw, processed: review.processed, mode: review.mode, reprocess: review.reprocess, targetApp: nil, unreviewed: true)
        phase = .idle
        if dismiss { dismissPopover() }
    }

    /// §4.3 "Undo paste": restores the pre-paste clipboard snapshot. Only
    /// meaningful after a real paste — in the AX-degraded path the transcript
    /// is still on the clipboard and restoring would destroy it.
    func undoLastPaste() {
        guard let receipt = lastPasteReceipt, receipt.didPaste else { return }
        Task { await paste.undo(receipt) }
    }

    /// Esc / ✕ (spec §4.2): discard audio, no paste, shake, close at 420ms.
    /// Esc works in recording, transcribing, and processing alike.
    func cancel() {
        holdToTalkActive = false
        switch phase {
        case .recording:
            autoStopTask?.cancel()
            phase = .idle
            waveform.reset()
            // The live preview must not carry this audio into the next session.
            Task {
                await audio.cancel()
                await transcription.resetStream()
            }
        case .transcribing, .processing:
            transcriptionTask?.cancel()
            phase = .idle
            partialText = ""
            transcriptText = ""
            processedText = ""
            // Capture has already stopped; the pipeline sees the phase change
            // and deletes its own recording (a reprocess keeps its entry's).
        case .reviewing:
            discardReview()
        case .idle, .pasting, .pasted:
            break
        }
        guard isPopoverOpen else { return }
        cancelShakeTrigger += 1
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(420))
            self?.dismissPopover()
        }
    }

    /// Menu-bar icon (both buttons) opens the app menu (§3.3); its "Dictate"
    /// item summons the popover and starts recording immediately (§4.1).
    func dictateFromMenu() {
        guard case .idle = phase else { return }
        summonPopover()
        startDictation()
    }

    /// Settings → Sound input meter (§6.6): levels-only capture while the pane is visible.
    func startMetering() {
        Task { @MainActor in
            guard await requestRecordPermission() else {
                micDenied = true
                return
            }
            guard !metering, case .idle = phase else { return }
            metering = true
            try? await audio.startMetering()
            startLevelForwarding()
        }
    }

    func stopMetering() {
        guard metering else { return }
        metering = false
        Task { await audio.stopMetering() }
        currentLevel = 0
    }

    // MARK: Settings persistence (architecture §7)

    func loadSettings() async {
        if let loaded = try? await persistence.load(SettingsStore.self, from: "settings.json") {
            settings = loaded
        }
        // 1.0.8: "Active duration" changed from a wall-clock recording length
        // to a backstop ceiling (trailing silence ends dictations normally).
        // Bump legacy short caps (the 15/30/60s defaults) to 5 minutes, once.
        if !UserDefaults.standard.bool(forKey: "zw.migratedSilenceStop"),
           let cap = settings.activeDuration, cap < 300 {
            settings.activeDuration = 300
        }
        UserDefaults.standard.set(true, forKey: "zw.migratedSilenceStop")
        applyAudioSettings()
        applyGeneralSettings()
    }

    func settingsDidChange() {
        applyAudioSettings()
        applyGeneralSettings()
        Task { await persistence.saveDebounced(settings, to: "settings.json") }
    }

    /// §6.6 General pane: theme override, Dock visibility, launch at login, language.
    private func applyGeneralSettings() {
        switch settings.theme {
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .system: NSApp.appearance = nil
        }
        if NSApp.activationPolicy() != (settings.showInDock ? .regular : .accessory) {
            NSApp.setActivationPolicy(settings.showInDock ? .regular : .accessory)
        }
        // Only an installed copy may register as a login item — a build run
        // from DerivedData or a DMG would otherwise add a second startup
        // entry pointing at a path that eventually disappears.
        let installedLocation = Bundle.main.bundleURL.path.hasPrefix("/Applications/")
            || Bundle.main.bundleURL.path.hasPrefix(NSHomeDirectory() + "/Applications/")
        if installedLocation, LaunchAtLogin.isEnabled != settings.launchAtLogin {
            LaunchAtLogin.isEnabled = settings.launchAtLogin
        }
        let code = settings.language == "auto" ? nil : settings.language
        let translate = settings.translateToEnglish
        Task { await transcription.setLanguage(code, translateToEnglish: translate) }

        // Docked indicator placement (SuperWhisper-style bottom-right pill).
        popover?.placement = settings.popoverPlacement
        updateModeDigitClaim()
        if isDocked {
            popover?.animateDockedFrame(expanded: false)
            popover?.presentPersistent()
            popoverAppeared = true
        } else if !isPopoverOpen {
            popoverAppeared = false
            popover?.dismissAfterExitAnimation()
        }
    }

    /// Docked indicator mode: a persistent mini pill at the bottom-right.
    var isDocked: Bool {
        settings.popoverPlacement == .bottomRight
    }

    /// The docked pill is temporarily expanded to the full §3.1 popover
    /// (right-click → "Expand window"); dismiss collapses back to the pill.
    private(set) var dockedExpanded = false {
        didSet { updateModeDigitClaim() }
    }

    /// Right-click "Expand window": opens the full popover at dock level.
    func expandDockedWindow() {
        guard isDocked, !dockedExpanded else { return }
        dockedExpanded = true
        popoverSize = .main
        popover?.animateFrame(to: .main)
        summonPopover()
    }

    private func applyAudioSettings() {
        let normalization = settings.dynamicNormalization
        let removal = settings.silenceRemoval
        let aggressiveness = settings.silenceAggressiveness
        let inputUID = settings.inputDeviceUID
        Task {
            await audio.setNormalizationEnabled(normalization)
            await audio.setSilenceRemoval(enabled: removal, aggressiveness: aggressiveness)
            await audio.setInputDevice(uid: inputUID)
        }
    }

    /// Settings → Sound input picker: current audio input devices.
    nonisolated func inputDevices() -> [(id: String, name: String)] {
        AudioCaptureEngine.availableInputs()
    }

    // MARK: Popover actions (M1)

    func togglePopover() {
        isPopoverOpen ? dismissPopover() : summonPopover()
    }

    func summonPopover() {
        guard !isPopoverOpen else { return }
        isPopoverOpen = true
        popoverExitStyle = .standard
        popover?.present()
        // Defer one tick so the hidden state renders before the entrance animates.
        Task { @MainActor in
            withAnimation(Self.popAnimation) { self.popoverAppeared = true }
        }
    }

    func dismissPopover(style: PopoverExitStyle = .standard) {
        guard isPopoverOpen else { return }
        isPopoverOpen = false
        popoverExitStyle = style
        // Dismiss clears the teleprompter — a stale transcript must not greet
        // the next summon (results live in History).
        // Closing the popover on a pending review discards it (kept in History).
        if case .reviewing = phase { discardReview() }
        transcriptText = ""
        partialText = ""
        processedText = ""
        if isDocked {
            // Docked indicator: collapse to the rest pill, never hide.
            dockedExpanded = false
            popover?.animateDockedFrame(expanded: false)
            return
        }
        withAnimation(Self.popAnimation) { popoverAppeared = false }
        popover?.dismissAfterExitAnimation()
    }

    /// Spec §3.1: double-click or the chevron toggle switches Main ↔ Mini
    /// (floating placement only — the docked pill has its own two states).
    func togglePopoverSize() {
        // The review layout is fixed until it ends: shrinking would hide the result.
        guard !isDocked, phase != .reviewing else { return }
        popoverSize = popoverSize == .main ? .mini : .main
        popover?.animateFrame(to: popoverSize)
    }

    /// §3.5 "Dictation" sidebar row: close the management window, summon the popover.
    func dismissManagementWindow() {
        NSApp.windows.first(where: { $0.title == "zWhisper" })?.close()
        summonPopover()
    }

    /// Flushes debounced persistence writes (app termination).
    func flushPersistence() async {
        await persistence.flush()
    }

    // MARK: Internals

    static func logToStderr(_ message: String) {
        let stamp = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))
        let line = "\(stamp) [zWhisper] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
        // Mirror to a support log (metadata only — no transcript content) so
        // LSUIElement launches (stderr discarded) stay diagnosable.
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("zWhisper/zwhisper.log")
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // createFile truncates, so only (re)create when missing or past 1 MB.
        let path = url.path(percentEncoded: false)
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
        if (size ?? .max) > 1_000_000 {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    private func startLevelForwarding() {
        guard levelForwardingTask == nil else { return }
        levelForwardingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await rms in self.audio.levels {
                let level = Self.normalize(rms)
                self.currentLevel = level
                if case .recording = self.phase, level > Self.voiceThreshold {
                    self.lastVoicedAt = .now
                    self.didHearVoice = true
                }
            }
        }
    }

    /// Voiced 16kHz buffers → the transcription streaming window (§5).
    private func startBufferForwarding() {
        guard bufferForwardingTask == nil else { return }
        bufferForwardingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await buffer in self.audio.buffers {
                await self.transcription.feed(buffer)
            }
        }
    }

    private func startPartialForwarding() {
        guard partialForwardingTask == nil else { return }
        partialForwardingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await partial in self.transcription.partials {
                if case .recording = self.phase {
                    self.partialText = partial
                }
            }
        }
    }

    /// RMS → 0…1 display level over a −55dB…−12dB window (§3.2 amplitude feed).
    static func normalize(_ rms: Float) -> Float {
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 55) / 43))
    }

    /// §6.6 "Active duration" is a backstop ceiling, not the normal ending:
    /// recording stops after `trailingSilence` seconds of quiet once speech
    /// has been heard, so thinking pauses don't cut a dictation off. While
    /// PTT is held, release is the stop signal and silence is ignored.
    private var lastVoicedAt = Date.distantPast
    private var didHearVoice = false
    /// Seconds of continuous quiet (after speech) that end a dictation.
    var trailingSilence: TimeInterval = 8
    /// Normalized RMS (0…1, -55…-12dB window) above which audio counts as voice.
    private static let voiceThreshold: Float = 0.15

    private func scheduleAutoStop() {
        autoStopTask?.cancel()
        lastVoicedAt = .now
        didHearVoice = false
        autoStopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard case .recording = self.phase else { return }
                // Backstop: the §6.6 ceiling bounds stuck/lost-stop recordings.
                if let cap = self.settings.activeDuration,
                   ContinuousClock.now - startedAt > .seconds(cap) {
                    self.stopDictation()
                    return
                }
                if !self.holdToTalkActive, self.didHearVoice,
                   Date.now.timeIntervalSince(self.lastVoicedAt) > self.trailingSilence {
                    self.stopDictation()
                    return
                }
            }
        }
    }
}
