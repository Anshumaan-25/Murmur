import AppKit
import AVFoundation
import Carbon
import MurmurCore

@MainActor final class DictationController {
    enum StopReason { case holdRelease, toggle, handsFreeSilence, limitOrInterruption }

    let indicator: Indicator
    lazy var presentation = AppPresentation(onFailure: { [weak self] in
        self?.status?("macOS could not update Keydown’s Dock presence.")
    })
    var sessions = SessionGate()
    let microphone = Microphone()
    private let pauseMediaRequest: () -> Bool
    private let captureStartOverride: (() throws -> Void)?
    private let fixtureRetentionCleanup: (() throws -> Void)?
    private let captureAuthorized: () -> Bool
    private let appIsActive: () -> Bool
    private(set) var mediaPauseStatus = "not_requested"
    private(set) var speechDiagnostic: [String: Any] = [:]
    private(set) var lastDictationNotice: String?
    let hotkeys: Hotkeys
    let inserter = TextInserter()
    private let fixtureClipboard: ClipboardDelivery?
    var destination: Destination?
    private var destinationResolution: Task<Destination, Never>?
    var focusContinuity: FocusContinuity?
    var preferences: Preferences
    var history: HistoryStore?
    var status: ((String) -> Void)?
    var phaseChanged: ((CapturePhase) -> Void)?
    var trace = SessionTrace()
    private var drawingSession: UUID?
    private var lastSignal: AudioSignal?
    private var listeningFeedback = ListeningFeedback()
    var received: ((String) -> Void)?
    var changed: (() -> Void)?
    var activeTask: Task<Void, Never>?
    var validationTask: Task<Void, Never>?
    var validationChanged: (() -> Void)?
    var began = ProcessInfo.processInfo.systemUptime
    var timer: Timer?
    var retentionTimer: Timer?
    var lastText = ""
    private var lastRaw = ""
    private var lastOutcome = ""
    private var reviewWindow: ResultReviewController?
    private var reviewedHistoryID: UUID?
    private var suggestionWindow: ResultReviewController?
    let ephemeral: Bool
    private var practiceWindow: ResultReviewController?
    private var practicing = false
    private var lastHistoryID: UUID?
    private var pastingHistoryID: UUID?
    private var suggestedEdit: (id: UUID, text: String, original: String)?
    var commandMode = false
    var holdSession: UUID?
    private var holdCandidate: (target: Destination, continuity: FocusContinuity?)?
    private var captureRequested = false
    private var pendingHoldRelease: UInt64?
    private(set) var intent = UUID()
    private(set) var isSuspended = false
    private var dictationActivity: NSObjectProtocol?
    var hasDictationActivity: Bool { dictationActivity != nil }
    var measurements = SessionMeasurements()
    var shortcutTitle: String { preferences.toggleKey == 2 ? "Control Option D" : "Control Option Space" }
    var shortcutSymbols: String { preferences.toggleKey == 2 ? "⌃  ⌥  D" : "⌃  ⌥  Space" }
    var modelPassValidated: Bool { CleanupQualification.load()?.eligible == true && SystemCleanup.available }
    func announce(_ text: String) {
        let phase = sessions.phase
        if phase == .starting || phase == .listening { indicator.show(text, phase: phase) }
        else { indicator.hide() }
        status?(text)
        phaseChanged?(phase)
    }
    private func reportDictationOutcome(_ message: String, canCopy: Bool = false, reason: DeliveryReason? = nil) {
        lastDictationNotice = message
        announce(message)
        let copy: (() -> Void)? = canCopy ? { [weak self] in self?.copyLast(showConfirmation: true) } : nil
        let notice: IndicatorNotice = reason == .insertionUnconfirmed && message == DeliveryReason.insertionUnconfirmed.explanation ? .unconfirmed : .attention
        indicator.show(message, phase: sessions.phase, notice: notice, copyResult: copy, duration: canCopy ? 10 : 5)
    }
    var provider: any SpeechProvider {
        if preferences.speechEngine == .systemAnalyzer { return SystemSpeechProvider() }
        if preferences.speechEngine == .systemLegacy { return LegacySystemSpeechProvider() }
        let resources = Bundle.main.resourceURL!
        let bundledExecutable = resources.appendingPathComponent("speech-decode")
        let bundledModel = resources.appendingPathComponent("speech-model.bin")
        if preferences.speechEngine == .custom {
            guard let approval = preferences.decoderApproval, !preferences.customSpeechExecutable.isEmpty else {
                return UnavailableSpeechProvider("Select and approve a custom decoder in Settings.")
            }
            let executable = URL(fileURLWithPath: preferences.customSpeechExecutable)
            let model = preferences.customSpeechModel.isEmpty ? bundledModel : URL(fileURLWithPath: preferences.customSpeechModel)
            guard FileManager.default.fileExists(atPath: model.path) else {
                return UnavailableSpeechProvider("Choose an available local speech model.")
            }
            return ExecutableSpeechProvider(executable: executable, model: model, timestampDecoding: false, approval: approval)
        }
        if FileManager.default.isExecutableFile(atPath: bundledExecutable.path), FileManager.default.fileExists(atPath: bundledModel.path) {
            return ExecutableSpeechProvider(executable: bundledExecutable, model: bundledModel, privateProtocol: FileManager.default.fileExists(atPath: resources.appendingPathComponent("speech-protocol.json").path))
        }
        if preferences.speechEngine == .bundled { return UnavailableSpeechProvider("Install the bundled decoder and model, or switch to Automatic.") }
        return SystemSpeechProvider()
    }
    init(ephemeral: Bool = false, pauseMedia: (() -> Bool)? = nil, captureStart: (() throws -> Void)? = nil, captureAuthorized: (() -> Bool)? = nil, clipboard: ClipboardDelivery? = nil, retentionCleanup: (() throws -> Void)? = nil,
         appIsActive: (() -> Bool)? = nil) {
        self.appIsActive = (ephemeral ? appIsActive : nil) ?? { NSApp.isActive }
        fixtureRetentionCleanup = ephemeral ? retentionCleanup : nil
        hotkeys = Hotkeys(suspended: ephemeral)
        fixtureClipboard = ephemeral ? clipboard : nil
        indicator = Indicator(defaults: ephemeral ? nil : .standard)
        pauseMediaRequest = pauseMedia ?? (ephemeral ? { true } : { SystemMediaPause.shared.pause() })
        captureStartOverride = ephemeral ? captureStart : nil
        self.captureAuthorized = ephemeral ? (captureAuthorized ?? { true }) : { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
        self.ephemeral = ephemeral
        preferences = ephemeral ? Preferences() : Preferences.load()
        if ephemeral { preferences.holdEnabled = false; preferences.toggleKey = 90 }
        do {
            if !ephemeral { try PrivateStorage.directory(Preferences.directory) }
            history = try HistoryStore(path: ephemeral ? ":memory:" : Preferences.directory.appendingPathComponent("history.sqlite").path)
            try history?.prune(preferences.retention)
            let latest = try history?.records().first
            lastText = latest?.cleaned ?? ""
            lastRaw = latest?.raw ?? ""
            lastOutcome = latest?.outcome ?? ""
            lastHistoryID = latest?.id
        } catch { status?("Local history is unavailable.") }
        hotkeys.toggle = { [weak self] in guard let self else { return }; self.toggle(triggerUptime: self.hotkeys.lastTriggerUptime) }
        hotkeys.cancel = { [weak self] in self?.cancel() }
        hotkeys.command = { [weak self] in self?.start(command: true) }
        hotkeys.pasteLast = { [weak self] in self?.pasteLast() }
        hotkeys.beginPreRoll = { [weak self] in self?.primeHold() }
        hotkeys.discardPreRoll = { [weak self] in self?.discardHoldCandidate() }
        hotkeys.hold = { [weak self] down in
            guard let self else { return }
            if down {
                guard self.ephemeral || self.holdCandidate != nil else { return }
                self.start(triggerUptime: self.hotkeys.lastTriggerUptime, fromHold: true)
            } else {
                if let owned = self.holdSession, owned == self.sessions.id {
                    self.finish(.holdRelease, through: AVAudioTime.hostTime(forSeconds: self.hotkeys.lastTriggerUptime))
                }
            }
        }
        hotkeys.holdInterrupted = { [weak self] in
            guard let self, [.starting, .listening].contains(self.sessions.phase), let owned = self.holdSession, owned == self.sessions.id else { return }
            self.cancel(message: "Hold shortcut interrupted. Start dictation again.")
        }
        microphone.configurationChanged = { [weak self] in
            guard let self, [.starting, .listening].contains(self.sessions.phase) else { return }
            if self.microphone.meter().received { self.finish() }
            else { self.cancel(message: "Microphone changed. Start dictation again.") }
        }
        indicator.inputLevel = { [weak microphone] in microphone?.meter().rms ?? 0 }
        applyPreferences()
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in guard let self, !self.isSuspended else { return }; self.runRetention() }
        }
        retentionTimer?.tolerance = 300
    }
    private func pruneHistory() throws {
        guard let history else { return }
        // Row deletion may succeed even if an orphan recording could not be removed.
        defer {
            if let id = reviewedHistoryID, (try? history.contains(id)) == false { reviewWindow?.clear(); reviewWindow?.close(); reviewedHistoryID = nil }
            if let id = lastHistoryID, (try? history.contains(id)) == false { clearPrevious(id) }
            changed?()
        }
        try history.prune(preferences.retention)
    }

    private func runRetention() {
        do { try pruneHistory() }
        catch { status?("Some local history or recordings could not be removed.") }
    }

    func clearPrevious(_ id: UUID) {
        if reviewedHistoryID == id { reviewWindow?.clear(); reviewWindow?.close(); reviewedHistoryID = nil }
        guard id == lastHistoryID else { return }
        if pastingHistoryID == id {
            activeTask?.cancel()
            pastingHistoryID = nil
        }
        lastText = ""; lastRaw = ""; lastOutcome = ""
        lastDictationNotice = nil
        indicator.hide()
        reviewWindow?.clear(); reviewWindow?.close()
        lastHistoryID = nil
        received?("")
    }

    func savePreferences(_ proposed: Preferences) throws -> String? {
        if !ephemeral { try proposed.save() }
        preferences = proposed
        applyPreferences()
        do {
            if ephemeral {
                try fixtureRetentionCleanup?()
            } else {
                UserDefaults.standard.set(proposed.holdEnabled, forKey: "holdEnabled")
                try pruneHistory()
            }
            return nil
        } catch {
            return "Settings saved, but some local history or recordings could not be removed."
        }
    }

    private func applyPreferences() {
        if !ephemeral {
            switch preferences.appearance {
            case .system: NSApp.appearance = nil
            case .light: NSApp.appearance = NSAppearance(named: .aqua)
            case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
            }
        }
        microphone.inputDevice = preferences.microphone
        hotkeys.enableHold(preferences.holdEnabled, key: preferences.holdKey)
        hotkeys.configure(keyCode: preferences.toggleKey)
    }

    private(set) var preparingToQuit = false
    var hasLocalDialog: Bool {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
    }

    private var hasFocusedLocalDialog: Bool { appIsActive() && hasLocalDialog }

    func beginQuit() {
        preparingToQuit = true
        stopWork()
        indicator.hide()
        phaseChanged?(.idle)
    }

    func cancelQuit() { preparingToQuit = false }

    private func persist(_ record: Utterance, frames: [AudioFrame], previous: Bool) throws {
        guard preferences.retention != .never else { return }
        guard let history else { throw MurmurError.unavailable("Local history is unavailable.") }
        try history.save(record, retention: preferences.retention)
        if previous { lastHistoryID = record.id }
        if preferences.keepAudio, !frames.isEmpty { try history.saveRecording(AudioTools.wav(frames), for: record.id) }
    }

    func validateCleanup() {
        guard !isSuspended, !preparingToQuit, !hasLocalDialog else { return }
        guard validationTask == nil, ![CapturePhase.starting, .listening, .processing, .inserting].contains(sessions.phase) else { announce("Finish the current task before validation."); return }
        status?("Checking on-device cleanup against the text suite…"); hotkeys.escape(true)
        validationTask = Task {
            defer { validationTask = nil; hotkeys.escape(false); validationChanged?() }
            do {
                let report = try await CleanupValidation.run(CleanupFixture.bundled())
                try Task.checkCancellation(); try report.qualification.save()
                if !report.qualification.eligible { preferences.useModel = false; try preferences.save() }
                status?(report.qualification.eligible ? "Local cleanup passed its quality and timing gates." : "Local cleanup did not qualify; rules remain active.")
            } catch {
                if !isSuspended { status?(error is CancellationError ? "Validation cancelled" : error.localizedDescription) }
            }
        }
    }
    func toggle(triggerUptime: Double? = nil) { intent = UUID(); if [.starting, .listening].contains(sessions.phase) { finish(.toggle) } else { start(triggerUptime: triggerUptime) } }
    private func primeHold() {
        guard !ephemeral, sessions.canStart, validationTask == nil, !isSuspended, !preparingToQuit,
              !hasFocusedLocalDialog else { return }
        if captureAuthorized() && !IsSecureEventInputEnabled() { microphone.prime() }
        let continuity = FocusContinuity(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
                                        toggleKey: UInt16(clamping: preferences.toggleKey), holdKey: UInt16(preferences.holdKey.code))
        let target = Destination.capture()
        holdCandidate = (target, continuity)
        if target.protected { microphone.cancel() }
    }
    private func discardHoldCandidate() {
        guard let candidate = holdCandidate else { return }
        holdCandidate = nil
        candidate.continuity?.stop()
        microphone.cancel()
    }
    func start(command: Bool = false, triggerUptime: Double? = nil, expectedPID: pid_t? = nil, fromHold: Bool = false) {
        intent = UUID()
        defer { if fromHold { discardHoldCandidate() } }
        guard !isSuspended, !preparingToQuit, !hasFocusedLocalDialog else { return }
        guard validationTask == nil else { announce("Cleanup validation is running. Escape cancels it."); return }
        guard sessions.canStart else { trace.record(.busy, session: sessions.id); announce("Finish this dictation first · Esc cancels it"); return }
        let triggered = triggerUptime ?? ProcessInfo.processInfo.systemUptime
        let candidate = fromHold ? holdCandidate : nil
        if candidate != nil { holdCandidate = nil }
        stopWork(keepingPreRoll: candidate != nil)
        commandMode = command
        speechDiagnostic = [:]
        lastDictationNotice = nil
        let identity = sessions.prepare(); began = ProcessInfo.processInfo.systemUptime
        if fromHold { holdSession = identity }
        if !ephemeral && !command && !fromHold && captureAuthorized() && !IsSecureEventInputEnabled() {
            microphone.prime()
        }
        trace.record(.starting, session: identity); drawingSession = nil; lastSignal = nil; listeningFeedback = ListeningFeedback(); indicator.preferredPoint = nil
        indicator.didDraw = { [weak self] in
            guard let self, self.sessions.id == identity, self.drawingSession != identity else { return }
            self.drawingSession = identity
            self.measurements.feedback(trigger: triggered, painted: ProcessInfo.processInfo.systemUptime)
            self.trace.record(.drawDispatched, session: identity)
        }
        announce(command ? "Preparing edit…" : "Starting microphone…")
        practicing = !command && practiceWindow?.window?.isKeyWindow == true
        if let candidate { focusContinuity = candidate.continuity }
        else if !practicing && !ephemeral {
            focusContinuity = FocusContinuity(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0, toggleKey: UInt16(clamping: preferences.toggleKey), holdKey: preferences.holdEnabled ? UInt16(preferences.holdKey.code) : nil)
        }
        let target = (practicing || ephemeral) ? Destination(pid: ProcessInfo.processInfo.processIdentifier, bundle: "local.murmur.practice", element: nil, windowElement: nil, value: nil, selection: nil, selectedText: "", protected: false, editable: false, role: "") : candidate?.target ?? Destination.capture()
        guard !target.protected && !IsSecureEventInputEnabled() else { microphone.cancel(); focusContinuity?.stop(); _ = sessions.transition(.failed, session: identity); announce("Protected fields cannot receive dictation."); return }
        if let expectedPID, target.pid != expectedPID || NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedPID {
            microphone.cancel()
            focusContinuity?.stop()
            _ = sessions.transition(.failed, session: identity)
            announce("The previous app lost focus. Start dictation again.")
            return
        }
        destination = target; indicator.preferredPoint = target.screenPoint; hotkeys.escape(true)
        dictationActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Keydown dictation")
        let pausePlayback = preferences.pauseMedia
        activeTask = Task { [self] in
            do {
                guard !Task.isCancelled, sessions.id == identity, sessions.phase == .starting else { return }
                let maximum = preferences.maximumSeconds
                guard captureAuthorized() else {
                    throw MurmurError.unavailable("Enable Keydown microphone access in System Settings.")
                }
                if command {
                    let resolved = await target.resolveEditor(continuity: focusContinuity)
                    guard !Task.isCancelled, sessions.id == identity, sessions.phase == .starting else { return }
                    guard !resolved.protected else { throw MurmurError.protectedTarget }
                    guard resolved.editable, !resolved.selectedText.isEmpty, resolved.selection != nil else {
                        throw MurmurError.unavailable("Select text before starting an editing command.")
                    }
                    destination = resolved
                } else if !target.editable, let continuity = focusContinuity {
                    // Let the accessibility tree warm up while the microphone starts.
                    destinationResolution = Task { await target.resolveEditor(continuity: continuity) }
                }
                mediaPauseStatus = "disabled"
                if !ephemeral { microphone.prime() }
                if pausePlayback {
                    let sent = pauseMediaRequest()
                    mediaPauseStatus = sent ? "requested_unconfirmed" : "unavailable"
                }
                guard !Task.isCancelled, sessions.id == identity, sessions.phase == .starting else { return }
                try beginCapture(maximumSeconds: maximum, onReady: { [weak self] in
                    guard let self, self.sessions.transition(.listening, session: identity) else { return }
                    self.trace.record(.firstSample, session: identity)
                    self.lastSignal = .active
                    self.announce(command ? "Speak your edit…" : "Listening…")
                }) { [weak self] in
                    guard let self, self.sessions.id == identity else { return }
                    self.finish()
                }
                captureRequested = true
                if let released = pendingHoldRelease {
                    pendingHoldRelease = nil
                    finish(.holdRelease, through: released)
                    return
                }
                let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, [.starting, .listening].contains(self.sessions.phase) else { return }
                        let meter = self.microphone.meter()
                        let now = ProcessInfo.processInfo.systemUptime
                        if (!meter.received && now - self.began > 3) || (meter.received && now - meter.lastBuffer > 2) {
                            if meter.received {
                                self.finish()
                            } else {
                                self.stopWork()
                                self.reportDictationOutcome("Microphone stopped sending audio. Check the input device.")
                            }
                            return
                        }
                        if self.sessions.phase == .listening && !self.commandMode {
                            let signal = self.listeningFeedback.update(meter.signal, at: now)
                            if signal != self.lastSignal {
                                self.lastSignal = signal
                                self.announce(signal.message)
                            }
                        }
                        let elapsed = now - self.began
                        if RecordingPolicy.shouldFinish(
                            duration: elapsed,
                            silence: meter.speechSilence,
                            heardSpeech: meter.heardSpeech,
                            handsFree: self.preferences.handsFree,
                            silenceLimit: self.preferences.silenceSeconds,
                            maximum: maximum,
                            holdToTalk: self.holdSession == self.sessions.id
                        ) {
                            self.finish(elapsed >= max(1, maximum) ? .limitOrInterruption : .handsFreeSilence)
                        }
                    }
                }
                self.timer = timer
                RunLoop.main.add(timer, forMode: .common)
            } catch {
                if !Task.isCancelled { captureFailed(error, session: identity) }
            }
        }
    }
    private func captureFailed(_ error: Error, session: UUID) {
        guard sessions.id == session, [.starting, .listening].contains(sessions.phase) else { return }
        microphone.cancel()
        timer?.invalidate(); timer = nil
        destinationResolution?.cancel(); destinationResolution = nil
        focusContinuity?.stop()
        endDictationActivity()
        _ = sessions.transition(.failed, session: session)
        trace.record(.failed, session: session)
        reportDictationOutcome(error.localizedDescription)
        hotkeys.escape(false)
    }
    private func beginCapture(maximumSeconds: Double, onReady: @escaping @MainActor () -> Void, onLimit: @escaping @MainActor () -> Void) throws {
        if ephemeral {
            guard let captureStartOverride else { throw MurmurError.unavailable("Fixture microphone is disabled.") }
            try captureStartOverride()
            onReady()
        } else {
            guard let identity = sessions.id else { throw CancellationError() }
            microphone.start(maximumSeconds: maximumSeconds, onReady: onReady, onLimit: onLimit) { [weak self] error in
                self?.captureFailed(error, session: identity)
            }
        }
    }
    func finish(_ stopReason: StopReason = .limitOrInterruption, through cutoff: UInt64 = mach_absolute_time()) {
        guard !isSuspended, [.starting, .listening].contains(sessions.phase), let identity = sessions.id else { return }
        if !captureRequested && stopReason == .holdRelease {
            pendingHoldRelease = cutoff
            microphone.markRelease(through: cutoff)
            return
        }
        if !captureRequested {
            stopWork()
            reportDictationOutcome("Microphone was still starting. Wait for Listening before speaking.")
            return
        }
        indicator.hide()
        let held = holdSession == identity
        holdSession = nil
        timer?.invalidate(); timer = nil
        let duration = ProcessInfo.processInfo.systemUptime - began
        let draining = microphone.stop(through: cutoff)
        _ = sessions.transition(.processing, session: identity)
        let released = Date(); let releasedUptime = ProcessInfo.processInfo.systemUptime; let initialTarget = destination; let continuity = focusContinuity; let editing = commandMode; let prefs = preferences; let practice = practicing
        let resolution = destinationResolution
        destinationResolution = nil
        trace.record(.processing, session: identity)
        announce("Recognizing locally…")
        let selected = provider
        activeTask = Task { [self] in
            let capture = await draining.value
            let frames = AudioTools.trimmed(capture.frames)
            defer {
                resolution?.cancel()
                capture.speech?.cancel()
                continuity?.stop()
                if sessions.id == identity { endDictationActivity() }
            }
            var recognized = ""; var prepared = ""; var app = initialTarget?.bundle ?? ""
            do {
                async let finalizedEvidence = Self.finishEvidence(capture.speech)
                let target = await resolution?.value ?? initialTarget
                guard !Task.isCancelled, sessions.accepts(identity) else { return }
                guard target?.protected != true else { throw MurmurError.protectedTarget }
                if editing && (target?.selectedText.isEmpty ?? true) { throw MurmurError.unavailable("Select text before starting an editing command.") }
                let dictionary = (try? history?.dictionary()) ?? []
                let caret = target?.caret
                let vocabulary = SpeechRequest.vocabulary(dictionary, near: prefs.contextEnabled ? caret : nil)
                let expansions = (try? history?.values(table: "expansions")) ?? [:]
                let styles = (try? history?.values(table: "app_styles")) ?? [:]
                app = target?.bundle ?? ""
                let context = TextContext(application: app, preserveCode: prefs.preserveCode, style: WritingStyle(rawValue: styles[app] ?? "neutral") ?? .neutral, dictionary: dictionary, expansions: expansions, mode: prefs.dictationMode, caret: caret)
                guard !capture.frames.isEmpty else { throw MurmurError.invalidAudio }
                guard !frames.isEmpty else { throw MurmurError.empty }
                guard !Task.isCancelled, sessions.accepts(identity) else { return }
                let result = try await selected.transcribe(frames, language: prefs.language, vocabulary: vocabulary)
                let evidence = await finalizedEvidence
                guard !Task.isCancelled, sessions.accepts(identity) else { return }
                trace.record(.decoded, session: identity)
                recognized = result.text
                let raw = result.text
                if reviewIfUncertain(evidence: evidence, raw: raw, identity: identity, application: app,
                                     duration: duration, frames: capture.frames, practice: practice, editing: editing,
                                     held: held, stop: stopReason) { return }
                let cleaned: String
                if editing {
                    let resources = Bundle.main.resourceURL!
                    let executable = resources.appendingPathComponent("text-complete")
                    let model = resources.appendingPathComponent("editing-model.gguf")
                    let available = FileManager.default.isExecutableFile(atPath: executable.path) && FileManager.default.fileExists(atPath: model.path)
                    announce("Editing locally…")
                    let result = try await CommandRewrite(executable: available ? executable : nil, model: available ? model : nil).rewrite(instruction: raw, selected: target?.selectedText ?? "", protectedTerms: context.dictionary)
                    guard !Task.isCancelled, sessions.accepts(identity) else { return }
                    switch result {
                    case .replacement(let text): cleaned = text
                    case .suggestion(let text):
                        suggestedEdit = (identity, text, target?.selectedText ?? "")
                        _ = sessions.transition(.inserting, session: identity)
                        _ = sessions.transition(.idle, session: identity)
                        hotkeys.escape(false)
                        announce("Suggested edit ready · choose Review Suggested Edit from the menu")
                        return
                    }
                }
                else if prefs.useModel && modelPassValidated { cleaned = try await SystemCleanup().clean(raw, context: context) }
                else { cleaned = RuleCleanup().apply(raw, context: context) }
                guard !cleaned.isEmpty else { throw MurmurError.empty }
                guard !Task.isCancelled, sessions.accepts(identity) else { return }
                _ = sessions.transition(.inserting, session: identity)
                trace.record(.cleaned, session: identity)
                prepared = cleaned
                if practice {
                    practiceWindow?.update(raw: raw, cleaned: cleaned, outcome: "Practice only · not saved")
                    _ = sessions.transition(.idle, session: identity); hotkeys.escape(false)
                    announce("Practice result ready in the practice window")
                    return
                }
                let outcome: TextInserter.Outcome
                if let target {
                    outcome = try await inserter.insert(cleaned, destination: target, requireSelection: editing,
                                                        continuity: continuity)
                } else {
                    outcome = .available
                }
                guard sessions.accepts(identity) else { return }
                let reason = target == nil ? .unreadable : inserter.lastReason
                let deliveryStatus = outcome == .available ? "available: " + reason.rawValue : outcome.rawValue
                trace.record(outcome == .inserted ? .inserted : outcome == .unconfirmed ? .insertionUnconfirmed : .available, session: identity)
                lastText = cleaned; lastRaw = raw; lastOutcome = reason.explanation; lastHistoryID = nil; received?(cleaned)
                reviewWindow?.clear()
                if outcome == .inserted { measurements.insertion(released: releasedUptime, finished: ProcessInfo.processInfo.systemUptime) }
                let record = Utterance(id: identity, application: app, duration: duration, raw: result.text, cleaned: cleaned, inserted: outcome == .inserted ? cleaned : "", outcome: deliveryStatus, latency: Date().timeIntervalSince(released))
                var message = reason.explanation
                do { try persist(record, frames: frames, previous: true) }
                catch { message += " · Some local data could not be saved." }
                _ = sessions.transition(.idle, session: identity)
                if outcome == .inserted {
                    announce(message)
                    indicator.show(message, phase: .idle, notice: message == reason.explanation ? .inserted : .attention, copyResult: { [weak self] in
                        self?.copyLast(showConfirmation: true)
                    }, duration: 2.5)
                }
                else { reportDictationOutcome(message, canCopy: true, reason: reason) }
                hotkeys.escape(false); changed?()
            } catch MurmurError.empty where recognized.isEmpty {
                guard sessions.transition(.idle, session: identity) else { return }
                hotkeys.escape(false)
                indicator.hide()
                announce("No speech detected")
            } catch {
                guard sessions.accepts(identity) else { return }
                var message = error.localizedDescription
                if !recognized.isEmpty && !practice {
                    let recovery = prepared.isEmpty ? recognized : prepared
                    lastText = recovery; lastRaw = recognized; lastOutcome = "Delivery failed · result available"; lastHistoryID = nil
                    reviewWindow?.clear()
                    let failure = Utterance(id: identity, application: app, duration: duration, raw: recognized, cleaned: recovery, inserted: "", outcome: "failed · available for copy", latency: Date().timeIntervalSince(released))
                    do { try persist(failure, frames: [], previous: true) }
                    catch { message += " · History could not be saved." }
                    changed?()
                }
                _ = sessions.transition(.failed, session: identity)
                trace.record(.failed, session: identity)
                reportDictationOutcome(message, canCopy: !recognized.isEmpty && !practice)
                hotkeys.escape(false)
            }
        }
    }
    private nonisolated static func finishEvidence(_ monitor: SoundSpeechMonitor?) async -> SpeechEvidence {
        guard let monitor else { return SpeechEvidence() }
        return (try? await Deadline.run(seconds: 3) { await monitor.finish() }) ?? SpeechEvidence()
    }

    func reviewIfUncertain(evidence: SpeechEvidence, raw: String, identity: UUID, application: String, duration: Double, frames: [AudioFrame], practice: Bool, editing: Bool, held: Bool = false,
                           stop: StopReason = .limitOrInterruption) -> Bool {
        speechDiagnostic = evidence.diagnostic(held: held && !editing)
        let eligible = held && !editing ? evidence.allowsHeldDictationDelivery : evidence.allowsAutomaticDelivery
        if eligible { return false }
        if stop != .limitOrInterruption && !editing && !practice {
            if held, stop == .holdRelease, let reason = evidence.releaseReason(text: raw, frames: frames) {
                speechDiagnostic["reason"] = reason
                return false
            }
            if evidence.supportsOrdinaryDictation(frames: frames) {
                speechDiagnostic["reason"] = "speech_supported_dictation"
                return false
            }
        }
        // This gate precedes cleanup, edit interpretation and insertion. Review
        // retains raw text; no cropping or word loss is used to qualify a clip.
        retainUncertain(raw: raw, identity: identity, application: application, duration: duration, frames: frames, practice: practice, editing: editing)
        return true
    }
    func retainUncertain(raw: String, identity: UUID, application: String, duration: Double, frames: [AudioFrame], practice: Bool, editing: Bool) {
        guard sessions.accepts(identity) else { return }
        trace.record(.speechUncertain, session: identity)
        var message = editing ? "Speech uncertain · edit not applied · review recognized instruction" : "Speech uncertain · review before copying"
        _ = sessions.transition(.inserting, session: identity)
        _ = sessions.transition(.idle, session: identity)
        hotkeys.escape(false)
        if practice {
            practiceWindow?.update(raw: raw, cleaned: raw, outcome: message)
        } else {
            lastRaw = raw; lastText = raw; lastOutcome = message; lastHistoryID = nil
            reviewWindow?.clear()
            let record = Utterance(id: identity, application: application, duration: duration, raw: raw, cleaned: raw, inserted: "", outcome: message, latency: 0)
            do { try persist(record, frames: frames, previous: true) }
            catch { message += " · History could not be saved." }
        }
        if practice { announce(message) }
        else { reportDictationOutcome(message, canCopy: true) }
        changed?()
    }
    func pasteLast() {
        intent = UUID()
        guard !isSuspended, !preparingToQuit, !hasFocusedLocalDialog, !lastText.isEmpty, sessions.canStart else { return }
        activeTask?.cancel()
        focusContinuity?.stop()
        let continuity = FocusContinuity(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0, toggleKey: UInt16(clamping: preferences.toggleKey), holdKey: preferences.holdEnabled ? UInt16(preferences.holdKey.code) : nil)
        focusContinuity = continuity
        let target = Destination.capture()
        let text = lastText
        let request = intent
        pastingHistoryID = lastHistoryID
        activeTask = Task {
            defer {
                if intent == request { pastingHistoryID = nil }
                continuity.stop()
            }
            do {
                try Task.checkCancellation()
                let resolved = await target.resolveEditor(continuity: continuity)
                try Task.checkCancellation()
                let outcome = try await inserter.insert(text, destination: resolved, continuity: continuity)
                try Task.checkCancellation()
                if outcome == .inserted { announce(inserter.lastReason.explanation) }
                else { reportDictationOutcome(inserter.lastReason.explanation, canCopy: true, reason: inserter.lastReason) }
            } catch {
                if !Task.isCancelled { announce(error.localizedDescription) }
            }
        }
    }

    func reviewLast() {
        guard !lastText.isEmpty, !isSuspended, !preparingToQuit, !hasLocalDialog else { return }
        if reviewWindow == nil { reviewWindow = makeReviewWindow(role: .historyReview) }
        reviewedHistoryID = lastHistoryID
        reviewWindow?.update(raw: lastRaw, cleaned: lastText, outcome: lastOutcome)
        reviewWindow?.present()
    }
    func reviewRecord(_ record: Utterance) {
        guard !isSuspended, !preparingToQuit, !hasLocalDialog else { return }
        if reviewWindow == nil { reviewWindow = makeReviewWindow(role: .historyReview) }
        reviewedHistoryID = record.id
        reviewWindow?.update(raw: record.raw, cleaned: record.cleaned, outcome: record.outcome)
        reviewWindow?.present()
    }
    func showPractice() {
        guard !isSuspended, !preparingToQuit, !hasLocalDialog else { return }
        guard sessions.canStart else { announce("Finish this dictation before opening practice"); return }
        if practiceWindow == nil {
            practiceWindow = makeReviewWindow(role: .practice)
            practiceWindow?.practiceAction = { [weak self] in self?.toggle() }
            practiceWindow?.closed = { [weak self] in
                guard let self, self.practicing else { return }; self.cancel(message: "Practice cancelled")
            }
        }
        practiceWindow?.present()
    }
    private func makeReviewWindow(role: WorkspaceRole) -> ResultReviewController {
        let view = ResultReviewController(role: role, presentation: presentation, geometryDefaults: ephemeral ? nil : .standard)
        view.learnTerm = { [weak self] term in
            guard let history = self?.history else { throw MurmurError.unavailable("Vocabulary storage is unavailable.") }
            var terms = try history.dictionary(); terms.append(term); try history.setDictionary(terms)
        }
        return view
    }

    func reviewSuggestedEdit() {
        guard !isSuspended, !preparingToQuit, !hasLocalDialog else { return }
        guard let suggestion = suggestedEdit else { announce("No suggested edit is waiting."); return }
        if suggestionWindow == nil { suggestionWindow = makeReviewWindow(role: .suggestionReview) }
        suggestionWindow?.update(raw: suggestion.original, cleaned: suggestion.text, outcome: "Suggested edit · review wording and facts before copying")
        suggestionWindow?.present()
    }

    func copyLast(board: NSPasteboard = .general, showConfirmation: Bool = false) {
        intent = UUID()
        guard !isSuspended, !preparingToQuit, !hasLocalDialog, !lastText.isEmpty else { return }
        board.clearContents()
        if board.setString(lastText, forType: .string) {
            lastDictationNotice = nil
            announce("Copied previous text")
            if showConfirmation { indicator.show("Copied previous text", phase: .idle) }
        } else {
            reportDictationOutcome("Could not copy this text. Try Copy Text again.", canCopy: true)
        }
    }

    func setSuspended(_ suspended: Bool) {
        guard suspended != isSuspended else { return }
        isSuspended = suspended
        if suspended {
            practiceWindow?.clear(); reviewWindow?.close()
            trace.record(.suspended, session: sessions.id)
            hotkeys.suspend()
            stopWork()
            status?("Dictation paused"); phaseChanged?(.idle)
        } else {
            sessions.reset()
            trace.record(.resumed, session: nil)
            indicator.prepareAfterWake()
            if !ephemeral { hotkeys.resume() }
            status?("Ready · \(shortcutTitle)")
            runRetention()
        }
    }

    func cancel(message: String = "Cancelled") {
        stopWork()
        if !isSuspended { announce(message) }
    }

    private func stopWork(keepingPreRoll: Bool = false) {
        indicator.hide()
        intent = UUID()
        suggestedEdit = nil
        suggestionWindow?.clear(); suggestionWindow?.close()
        practicing = false
        pastingHistoryID = nil
        trace.record(.cancelled, session: sessions.id)
        sessions.cancel()
        holdSession = nil
        pendingHoldRelease = nil
        captureRequested = false
        discardHoldCandidate()
        validationTask?.cancel()
        timer?.invalidate()
        timer = nil
        activeTask?.cancel()
        activeTask = nil
        destinationResolution?.cancel()
        destinationResolution = nil
        destination = nil
        focusContinuity?.stop()
        focusContinuity = nil
        if !keepingPreRoll { microphone.cancel() }
        fixtureClipboard?.finish()
        hotkeys.escape(false)
        endDictationActivity()
    }

    private func endDictationActivity() {
        guard let activity = dictationActivity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        dictationActivity = nil
    }
}
