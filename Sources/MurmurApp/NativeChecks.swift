#if KEYDOWN_FIXTURE
import AppKit
@preconcurrency import AVFoundation
import Carbon
import IOKit.hidsystem
import MurmurCore

@MainActor enum NativeChecks {
    static func run(audioURL: URL? = nil, withCleanup: Bool = false, previewDirectory: URL? = nil) async -> [String: Any] {
        var results = await shortcutGestures()
        results.merge(await windowIntegration(previewDirectory: previewDirectory)) { _, new in new }
        do {
            let shortcuts = Hotkeys()
            let testKey = UInt32(kVK_F20)
            shortcuts.configure(keyCode: testKey)
            results["shortcut_initial_registration"] = shortcuts.availabilityMessage == nil
            shortcuts.suspend()

            var blocker: EventHotKeyRef?
            let testIdentity = EventHotKeyID(signature: 0x4B44544B, id: 1)
            let reservation = RegisterEventHotKey(testKey, UInt32(controlKey | optionKey), testIdentity, GetApplicationEventTarget(), 0, &blocker)
            results["shortcut_suspend_releases_chord"] = reservation == noErr && blocker != nil
            if let blocker {
                shortcuts.resume()
                results["shortcut_registration_conflict_reported"] = shortcuts.availabilityMessage?.hasPrefix("Could not register the dictation shortcut.") == true
                UnregisterEventHotKey(blocker)
                shortcuts.refresh()
                results["shortcut_registration_recovers"] = shortcuts.availabilityMessage == nil
            }
        }
        do {
            let center = NotificationCenter()
            var changes: [Bool] = []
            let lifecycle = BackgroundLifecycle(center: center) { changes.append($0) }
            withExtendedLifetime(lifecycle) {
                center.post(name: NSWorkspace.willSleepNotification, object: nil)
                center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
                center.post(name: NSWorkspace.didWakeNotification, object: nil)
                center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
                results["background_waits_for_all_interruptions"] = changes == [true]
                center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
                results["background_resumes_once"] = changes == [true, false]
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 220))
        window.contentView = text; text.isEditable = true; text.isRichText = false; text.allowsUndo = true
        window.makeFirstResponder(text)
        text.string = "Alpha and Ω"; text.setSelectedRange(NSRange(location: 0, length: 5))
        text.insertText("Beta", replacementRange: text.selectedRange())
        results["native_selected_replacement"] = text.string == "Beta and Ω"
        text.undoManager?.undo(); results["native_undo"] = text.string == "Alpha and Ω"
        text.undoManager?.redo(); results["native_redo"] = text.string == "Beta and Ω"
        let board = NSPasteboard(name: .init("local.murmur.delivery." + UUID().uuidString))
        let item = NSPasteboardItem(); let custom = NSPasteboard.PasteboardType("local.murmur.fixture")
        item.setString("Saved fixture", forType: .string); item.setData(Data([0, 1, 128, 255]), forType: custom); board.writeObjects([item])
        let delivery = ClipboardDelivery()
        do {
            text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
            try await delivery.deliver("Hello, 世界 👋", board: board, delay: 0.02) {
                results["native_paste_accepted"] = text.readSelection(from: board, type: .string)
            }
            results["native_unicode_paste"] = text.string == "Hello, 世界 👋"
            results["restored_text"] = board.string(forType: .string) == "Saved fixture"
            results["restored_binary"] = board.pasteboardItems?.first?.data(forType: custom) == Data([0, 1, 128, 255])
            let delayedText = "Delayed paste 世界"
            text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
            let delayedObserved = try await delivery.deliver(delayedText, board: board, delay: 0.35, verifyPaste: {
                text.string == delayedText
            }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700)) {
                    _ = text.readSelection(from: board, type: .string)
                }
            }
            results["delayed_paste_uses_offered_text"] = delayedObserved && text.string == delayedText
            results["delayed_paste_restores_clipboard"] = board.string(forType: .string) == "Saved fixture"
            let structured = "Reference 123 : 456 actually make that 789."
            text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
            try await delivery.deliver(RuleCleanup().apply(structured), board: board, delay: 0.02) {
                _ = text.readSelection(from: board, type: .string)
            }
            results["native_structured_correction_stays_literal"] = text.string == structured
            results["native_structured_delivery_restores_clipboard"] = board.string(forType: .string) == "Saved fixture" && board.pasteboardItems?.first?.data(forType: custom) == Data([0, 1, 128, 255])
            try await delivery.deliver("Transient", board: board, delay: 0.02) { board.clearContents(); board.setString("A newer copy", forType: .string) }
            results["new_owner_preserved"] = board.string(forType: .string) == "A newer copy"
            do { try await delivery.deliver("Failure fixture", board: board, delay: 0.02) { throw MurmurError.empty }; results["failure_recovery"] = false }
            catch { results["failure_recovery"] = board.string(forType: .string) == "A newer copy" }

            let center = NotificationCenter()
            let lifecycle = BackgroundLifecycle(center: center) { suspended in
                if suspended { delivery.finish() }
            }
            try await delivery.deliver("Clipboard during interruption", board: board, delay: 0.05) {
                DispatchQueue.main.async {
                    center.post(name: NSWorkspace.willSleepNotification, object: nil)
                    results["background_restores_pending_clipboard"] = board.string(forType: .string) == "A newer copy"
                }
            }
            withExtendedLifetime(lifecycle) {}
        } catch { results["clipboard_delivery"] = false }
        var pipelineTimes: [Double] = []; var modelUses = 0
        if let audioURL {
            do {
                let resources = Bundle.main.resourceURL!
                let provider = ExecutableSpeechProvider(executable: resources.appendingPathComponent("speech-decode"), model: resources.appendingPathComponent("speech-model.bin"), privateProtocol: FileManager.default.fileExists(atPath: resources.appendingPathComponent("speech-protocol.json").path))
                let frames = try AudioTools.readFile(audioURL)
                if withCleanup, CleanupQualification.load()?.eligible != true { throw MurmurError.unavailable("Qualify local cleanup before measuring it.") }
                for _ in 0..<3 {
                    let began = ProcessInfo.processInfo.systemUptime
                    let raw = try await provider.transcribe(AudioTools.trimmed(frames), language: "en-US", vocabulary: [])
                    let prepared: String
                    if withCleanup { let attempt = await SystemCleanup().attempt(raw.text, context: TextContext()); prepared = attempt.text; if attempt.usedModel { modelUses += 1 } }
                    else { prepared = RuleCleanup().apply(raw.text) }
                    text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
                    try await delivery.deliver(prepared, board: board, delay: 0.35) { _ = text.readSelection(from: board, type: .string) }
                    results["fixture_pipeline"] = !prepared.isEmpty && text.string == prepared
                    pipelineTimes.append((ProcessInfo.processInfo.systemUptime - began) * 1000)
                }
            } catch { results["fixture_pipeline"] = false }
        }
        board.releaseGlobally()
        let indicator = Indicator(defaults: nil)
        results["panel_final_window_level"] = indicator.panel.level == .statusBar
        let previouslyFocused = NSApp.keyWindow
        let before = ProcessInfo.processInfo.systemUptime
        indicator.show("Listening…", phase: .listening); indicator.panel.displayIfNeeded()
        results["panel_nonactivating"] = !indicator.panel.canBecomeKey && !indicator.panel.canBecomeMain && NSApp.keyWindow === previouslyFocused
        results["panel_spaces"] = indicator.panel.collectionBehavior.contains([.canJoinAllSpaces, .canJoinAllApplications])
        let elapsed = (ProcessInfo.processInfo.systemUptime - before) * 1000
        indicator.inputLevel = { 0.03 }
        try? await Task.sleep(nanoseconds: 350_000_000)
        results["panel_audio_response"] = indicator.content.amplitude > 0.1 && indicator.animating
        let frameMedian = SessionMeasurements.median(indicator.frameIntervals.map { $0 * 1000 }) ?? 0
        let listeningFrame = indicator.panel.frame
        if let previewDirectory {
            results["listening_preview"] = preview(indicator.content, "listening", in: previewDirectory)
        }
        var copies = 0
        indicator.show(DeliveryReason.inserted.explanation, phase: .idle, notice: .inserted, copyResult: { copies += 1 })
        let success = indicator.panel.frame
        results["inserted_compact_static_manual_copy"] = success.height < listeningFrame.height && success.width < listeningFrame.width
            && !indicator.animating && !indicator.content.copyButton.isHidden && copies == 0
            && indicator.content.copyButton.imagePosition == .imageOnly
        if let previewDirectory { results["inserted_preview"] = preview(indicator.content, "inserted", in: previewDirectory) }
        indicator.content.copyButton.performClick(nil)
        indicator.show(DeliveryReason.insertionUnconfirmed.explanation, phase: .idle, notice: .unconfirmed, copyResult: { copies += 1 })
        results["attention_keeps_dock_and_copy_label"] = !indicator.animating
            && indicator.panel.frame.size.width > success.width && copies == 1
            && indicator.panel.frame.maxX == success.maxX && indicator.panel.frame.maxY == listeningFrame.maxY
            && !indicator.content.closeButton.isHidden && indicator.content.copyButton.title == "Copy Text"
            && indicator.content.copyButton.imagePosition == .noImage
        if let previewDirectory {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                indicator.panel.appearance = NSAppearance(named: appearance)
                results["attention_preview_" + name] = preview(indicator.content, "attention-" + name, in: previewDirectory)
            }
            indicator.panel.appearance = nil
        }
        indicator.hide(); results["panel_timer_stops"] = !indicator.animating && !indicator.panel.isVisible; window.orderOut(nil)
        let lifecycleCenter = NotificationCenter()
        let panelLifecycle = BackgroundLifecycle(center: lifecycleCenter) { suspended in
            if suspended { indicator.hide() }
            else { indicator.prepareAfterWake() }
        }
        indicator.show("Completed", phase: .idle)
        let panelBeforeSleep = indicator.panel
        lifecycleCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        results["panel_suspension_hides"] = !indicator.panel.isVisible && !indicator.animating
        lifecycleCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        results["wake_does_not_imply_recording"] = !indicator.panel.isVisible
        indicator.panel.alphaValue = 0
        indicator.panel.level = .floating
        indicator.show("Listening after wake", phase: .listening)
        results["wake_recreates_window_server_panel"] = indicator.panel !== panelBeforeSleep && !panelBeforeSleep.isVisible
        indicator.panel.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(600))
        results["active_indicator_recovers_if_ordered_out"] = indicator.panel.isVisible && indicator.animating
        try? await Task.sleep(for: .milliseconds(1500))
        results["panel_recovers_after_wake"] = indicator.panel.isVisible && indicator.panel.alphaValue == 1 && indicator.panel.level == .statusBar
        results["old_dismissal_cannot_hide_new_capture"] = indicator.animating
        results["panel_frame_on_display"] = NSScreen.screens.contains { $0.visibleFrame.contains(indicator.panel.frame) }
        indicator.hide()
        withExtendedLifetime(panelLifecycle) {}
        let reviewBoard = NSPasteboard(name: .init("local.murmur.review." + UUID().uuidString))
        reviewBoard.setString("Original clipboard", forType: .string)
        let review = ResultReviewController(board: reviewBoard)
        review.update(raw: "recognized fixture", cleaned: "Formatted fixture.", outcome: "Available for copy")
        if let previewDirectory, let view = review.window?.contentView {
            review.update(raw: "Schedule our meeting at 5.15 p.m. Actually make that 5.50 p.m.", cleaned: "Schedule our meeting at 5:50 PM.", outcome: "Available for copy")
            results["review_preview_rendered"] = preview(view, "result-review", in: previewDirectory)
            review.update(raw: "recognized fixture", cleaned: "Formatted fixture.", outcome: "Available for copy")
        }
        results["review_keeps_both_stages"] = review.rawText == "recognized fixture" && review.formattedText == "Formatted fixture."
        results["review_does_not_copy_automatically"] = reviewBoard.string(forType: .string) == "Original clipboard"
        review.copyFormatted()
        results["review_explicit_copy"] = reviewBoard.string(forType: .string) == "Formatted fixture."
        review.clear()
        results["review_deletion_clears_content"] = review.rawText.isEmpty && review.formattedText.isEmpty
        reviewBoard.releaseGlobally()
        do {
            let controller = DictationController(ephemeral: true)
            let owned = controller.sessions.prepare()
            _ = controller.sessions.transition(.processing, session: owned)
            let work = Task<Void, Never> { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            controller.activeTask = work
            controller.start()
            results["new_press_preserves_processing_identity"] = controller.sessions.id == owned && controller.sessions.phase == .processing
            results["new_press_does_not_cancel_transcription"] = !work.isCancelled
            controller.setSuspended(true)
            results["sleep_cancels_owned_work"] = work.isCancelled && controller.sessions.id == nil && !controller.indicator.panel.isVisible
            controller.setSuspended(false)
            results["resume_stays_idle_without_microphone"] = controller.sessions.phase == .idle && !controller.microphone.isCapturing && !controller.indicator.panel.isVisible
            controller.setSuspended(true)
        }
        do {
            var pauses = 0
            let controller = DictationController(ephemeral: true, pauseMedia: { pauses += 1; return true }, captureStart: {})
            controller.toggle(); controller.cancel()
            await Task.yield()
            results["cancel_before_preparation_sends_no_pause"] = pauses == 0
            pauses = 0
            controller.toggle()
            await Task.yield()
            results["toggle_requests_media_pause_before_capture"] = pauses == 1 && !controller.microphone.isCapturing
            controller.cancel()
            try? await Task.sleep(nanoseconds: 200_000_000)
            results["cancel_during_media_pause_cannot_start_microphone"] = controller.sessions.phase == .cancelled && !controller.microphone.isCapturing
            controller.hotkeys.hold?(true)
            await Task.yield()
            results["hold_requests_media_pause"] = pauses == 2
            controller.hotkeys.hold?(false)
            try? await Task.sleep(nanoseconds: 200_000_000)
            results["released_hold_finalizes_empty_fixture"] = controller.sessions.phase == .failed && !controller.microphone.isCapturing
            controller.preferences.pauseMedia = false
            controller.toggle(); await Task.yield()
            results["disabled_media_pause_sends_no_command"] = pauses == 2
            controller.setSuspended(true)
            controller.start(); await Task.yield()
            results["suspended_session_does_not_pause_media"] = pauses == 2
            let unavailable = DictationController(ephemeral: true, pauseMedia: { false })
            unavailable.start(); await Task.yield()
            results["failed_pause_dispatch_is_not_reported_as_success"] = unavailable.mediaPauseStatus == "unavailable"
            unavailable.setSuspended(true)
            try? await Task.sleep(nanoseconds: 200_000_000)
            results["sleep_during_media_pause_stays_stopped"] = !unavailable.microphone.isCapturing && unavailable.isSuspended
        }
        let links = ["Privacy_Microphone", "Privacy_Accessibility", "Privacy_ListenEvent"]
        for editing in [false, true] {
            let controller = DictationController(ephemeral: true)
            let session = controller.sessions.prepare()
            _ = controller.sessions.transition(.processing, session: session)
            var evidence = SpeechEvidence()
            for i in 0..<240 {
                let start = Double(i) * 0.25
                evidence.observe(start: start, end: start + 0.5, confidence: i < 20 ? 0.95 : 0.4)
            }
            evidence.complete()
            var delivered = false; controller.received = { _ in delivered = true }
            let reviewed = controller.reviewIfUncertain(evidence: evidence, raw: "Synthetic mixed audio", identity: session, application: "fixture", duration: 60, frames: [], practice: false, editing: editing)
            results[editing ? "mixed_audio_edit_is_reviewed_without_interpretation" : "mixed_audio_dictation_is_reviewed_without_delivery"] = reviewed && !delivered && controller.lastText == "Synthetic mixed audio" && controller.sessions.phase == .idle
            controller.setSuspended(true)
        }
        do {
            var evidence = SpeechEvidence()
            for (index, confidence) in [0.83, 0.76, 0.78, 0.79].enumerated() {
                let start = Double(index) * 0.25
                evidence.observe(start: start, end: start + 0.5, confidence: confidence)
            }
            evidence.complete()
            for (held, editing, review, key) in [
                (true, false, false, "held_soft_speech_can_reach_insertion"),
                (false, false, true, "interrupted_toggle_soft_speech_still_requires_review"),
                (true, true, true, "held_soft_edit_still_requires_review"),
            ] {
                let controller = DictationController(ephemeral: true)
                let session = controller.sessions.prepare()
                _ = controller.sessions.transition(.processing, session: session)
                let requiresReview = controller.reviewIfUncertain(evidence: evidence, raw: "Synthetic soft speech",
                    identity: session, application: "fixture", duration: 1.25, frames: [],
                    practice: false, editing: editing, held: held)
                results[key] = requiresReview == review && controller.sessions.phase == (review ? .idle : .processing)
                controller.setSuspended(true)
            }
        }
        do {
            var uncertain = SpeechEvidence()
            uncertain.observe(start: 0, end: 0.5, confidence: 0.3)
            uncertain.complete()
            var failed = uncertain
            failed.fail()
            var soft = SpeechEvidence()
            for i in 0..<120 {
                let start = Double(i) * 0.25
                soft.observe(start: start, end: start + 0.5, confidence: 0.62)
            }
            soft.complete()
            typealias Stop = DictationController.StopReason
            for (stop, editing, practice, evidence, review, key) in [
                (Stop.holdRelease, false, false, uncertain, true, "silent_hold_cannot_insert_a_decoder_guess"),
                (.holdRelease, false, false, soft, false, "long_lower_confidence_hold_continues_to_delivery"),
                (.toggle, false, false, soft, false, "lower_confidence_toggle_continues_to_delivery"),
                (.handsFreeSilence, false, false, soft, false, "lower_confidence_hands_free_continues_to_delivery"),
                (.limitOrInterruption, false, false, soft, true, "forced_stop_keeps_review"),
                (.holdRelease, true, false, soft, true, "edit_keeps_review"),
                (.holdRelease, false, true, soft, true, "practice_keeps_review"),
                (.holdRelease, false, false, failed, true, "failed_analysis_keeps_review"),
            ] {
                let controller = DictationController(ephemeral: true)
                let session = controller.sessions.prepare()
                _ = controller.sessions.transition(.processing, session: session)
                let needsReview = controller.reviewIfUncertain(evidence: evidence, raw: "Fixture",
                    identity: session, application: "fixture", duration: evidence.analyzedThrough, frames: [], practice: practice,
                    editing: editing, held: stop == .holdRelease, stop: stop)
                results[key] = needsReview == review && controller.sessions.phase == (review ? .idle : .processing)
                controller.setSuspended(true)
            }
        }
        do {
            var events: [String] = []
            let controller = DictationController(ephemeral: true, pauseMedia: { events.append("pause"); return true }, captureStart: { events.append("capture") })
            controller.start(); await Task.yield()
            results["media_capture_spy_starts_without_settling"] = events == ["pause", "capture"]
            try? await Task.sleep(nanoseconds: 220_000_000)
            results["media_capture_spy_observes_positive_order"] = events == ["pause", "capture"]
            controller.cancel(); events = []
            controller.start(); controller.cancel(); await Task.yield()
            results["media_capture_spy_immediate_cancel_has_no_effect"] = events.isEmpty
            controller.start(); await Task.yield(); controller.cancel()
            try? await Task.sleep(nanoseconds: 200_000_000)
            results["media_capture_spy_cancel_stops_committed_capture"] = events == ["pause", "capture"] && controller.sessions.phase == .cancelled
            events = []; controller.hotkeys.hold?(true); await Task.yield(); controller.hotkeys.hold?(false)
            try? await Task.sleep(nanoseconds: 200_000_000)
            results["media_capture_spy_release_finishes_committed_capture"] = events == ["pause", "capture"] && controller.sessions.phase == .failed
            events = []; controller.start(); await Task.yield(); controller.setSuspended(true)
            try? await Task.sleep(nanoseconds: 200_000_000)
            results["media_capture_spy_sleep_stops_committed_capture"] = events == ["pause", "capture"] && controller.isSuspended
            controller.setSuspended(false); controller.preferences.pauseMedia = false; events = []
            controller.start(); await Task.yield()
            results["media_capture_spy_disabled_pause_still_captures"] = events == ["capture"]
            controller.cancel(); controller.preferences.pauseMedia = true; events = []
            controller.start(); await Task.yield(); controller.cancel(); controller.start()
            try? await Task.sleep(nanoseconds: 220_000_000)
            results["media_capture_spy_each_session_starts_once"] = events == ["pause", "capture", "pause", "capture"]
            controller.cancel(); events = []
            let denied = DictationController(ephemeral: true, pauseMedia: { events.append("pause"); return true }, captureStart: { events.append("capture") }, captureAuthorized: { false })
            denied.start(); await Task.yield()
            results["media_capture_spy_permission_denial_has_no_effect"] = events.isEmpty && denied.sessions.phase == .failed
            denied.setSuspended(true); controller.setSuspended(true)
        }
        do {
            // Use the production tap, native-format ring and converter with a known
            // key-up inside a packet. No hardware device or TCC grant is involved.
            let queue = DispatchQueue(label: "local.murmur.test-audio")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            input.frameLength = input.frameCapacity
            let channel = input.floatChannelData![0]
            for i in 0..<4800 { channel[i] = sin(Float(i) * 0.02) * 0.5 }
            for lateRelease in [false, true] {
                let take = MicrophoneTake(queue: queue)
                let tap = try queue.sync { try take.prepareTap(format: format) }
                let start = mach_absolute_time()
                let cutoff = start + AVAudioTime.hostTime(forSeconds: 0.15)
                tap(input, AVAudioTime(hostTime: start))
                let capture: Microphone.Capture = await withCheckedContinuation { continuation in
                    queue.async {
                        tap(input, AVAudioTime(hostTime: start + AVAudioTime.hostTime(forSeconds: 0.1)))
                        if !lateRelease { take.setCutoff(cutoff) }
                        take.commit(limit: 32000, onReady: {}, onLimit: {}, onError: { _ in })
                        if lateRelease { take.setCutoff(cutoff) }
                        take.finish { continuation.resume(returning: $0) }
                    }
                }
                let samples = capture.frames.flatMap(\.samples)
                let retainsTail = abs(samples.count - 2400) <= 2 && samples.last.map { abs($0) > 0.01 } == true
                if lateRelease {
                    results["late_keyup_trims_processed_audio_and_invalidates_extra_evidence"] = retainsTail && capture.speech == nil
                } else {
                    results["preroll_and_resampled_tail_reach_release_boundary"] = retainsTail && capture.speech != nil
                }
                capture.speech?.cancel()
            }
        } catch {
            results["preroll_and_resampled_tail_reach_release_boundary"] = false
        }
        do {
            let controller = DictationController(ephemeral: true)
            let session = controller.sessions.prepare()
            _ = controller.sessions.transition(.processing, session: session)
            var delivered = false; controller.received = { _ in delivered = true }
            let windows = NSApp.windows.filter { $0.isVisible }
            let policy = NSApp.activationPolicy()
            controller.retainUncertain(raw: "Synthetic uncertain instruction", identity: session, application: "fixture", duration: 2, frames: [], practice: false, editing: true)
            results["uncertain_speech_is_retained_without_automatic_delivery"] = !delivered && controller.lastText == "Synthetic uncertain instruction" && controller.sessions.phase == .idle
            results["uncertain_speech_can_show_menu_bar_recovery"] = controller.lastDictationNotice?.contains("Speech uncertain") == true
            results["uncertain_speech_shows_copy_action"] = controller.indicator.panel.isVisible && !controller.indicator.content.copyButton.isHidden
            results["uncertain_speech_copy_panel_does_not_activate_or_open_review"] =
                NSApp.windows.filter { $0.isVisible && $0 !== controller.indicator.panel } == windows
                && NSApp.activationPolicy() == policy && !controller.indicator.panel.canBecomeKey
            let board = NSPasteboard(name: .init("local.murmur.recovery." + UUID().uuidString))
            board.setString("Original clipboard", forType: .string)
            controller.indicator.show("Text ready", phase: .idle, copyResult: { controller.copyLast(board: board) })
            results["recovery_panel_waits_for_explicit_copy"] = board.string(forType: .string) == "Original clipboard"
            controller.indicator.content.closeButton.performClick(nil)
            results["dismiss_preserves_result_and_clipboard"] = !controller.indicator.panel.isVisible
                && !controller.indicator.animating && controller.lastText == "Synthetic uncertain instruction"
                && board.string(forType: .string) == "Original clipboard"
            controller.indicator.show("Listening", phase: .listening)
            results["active_capture_has_no_result_actions"] = controller.indicator.content.copyButton.isHidden
                && controller.indicator.content.closeButton.isHidden
            controller.indicator.show("Text ready", phase: .idle, copyResult: { controller.copyLast(board: board) })
            controller.indicator.content.copyButton.performClick(nil)
            results["recovery_panel_copies_retained_text"] = board.string(forType: .string) == "Synthetic uncertain instruction"
            board.releaseGlobally()
            controller.setSuspended(true)
        }
        do {
            let controller = DictationController(ephemeral: true, captureStart: {})
            controller.start()
            await controller.activeTask?.value
            let showedWhileListening = controller.indicator.panel.isVisible
            controller.finish()
            results["stop_immediately_hides_listening_overlay"] =
                showedWhileListening && controller.sessions.phase == .processing && !controller.indicator.panel.isVisible
            await controller.activeTask?.value
            results["no_audio_shows_an_error_without_a_copy_action"] =
                controller.sessions.phase == .failed && controller.indicator.panel.isVisible
                && controller.indicator.content.copyButton.isHidden && controller.lastDictationNotice?.contains("microphone samples") == true
            controller.setSuspended(true)
        }
        for link in links {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + link) { results["settings_handler_" + link] = NSWorkspace.shared.urlForApplication(toOpen: url) != nil }
        }
        return ["passed":results.values.allSatisfy { $0 }, "checks":results, "indicator_paint_dispatch_ms":elapsed, "indicator_frame_median_ms":frameMedian, "fixture_pipeline_ms":pipelineTimes, "fixture_cleanup":withCleanup, "fixture_model_uses":modelUses, "scope":"App-owned text controls and named clipboard. No microphone or cross-application grant is exercised."]
    }

    private static func preview(_ view: NSView, _ name: String, in directory: URL) -> Bool {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try png.write(to: directory.appendingPathComponent(name + ".png"))
            return true
        } catch { return false }
    }

    private static func shortcutGestures() async -> [String: Bool] {
        let shortcuts = Hotkeys()
        shortcuts.configure(keyCode: UInt32(kVK_F20))
        var actions: [String] = []
        shortcuts.toggle = { actions.append("toggle") }
        shortcuts.command = { actions.append("edit") }
        shortcuts.pasteLast = { actions.append("paste") }
        shortcuts.cancel = { actions.append("cancel") }
        shortcuts.hold = { actions.append($0 ? "hold" : "release") }
        shortcuts.holdInterrupted = { actions.append("interrupt") }
        var results: [String: Bool] = [:]

        func key(_ code: Int, _ flags: CGEventFlags = [], kind: CGEventType = .flagsChanged) {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: kind != .keyUp) else {
                results["shortcut_keyboard_fixture"] = false
                return
            }
            event.type = kind
            event.flags = flags
            shortcuts.handleHoldEvent(kind, event: event)
        }
        func carbon(_ binding: Hotkeys.Shortcut, _ kind: Int) {
            guard let id = shortcuts.eventID(for: binding), sendHotKey(id, kind) == noErr else {
                results["shortcut_carbon_fixture"] = false
                return
            }
        }
        func waitForHold() async { try? await Task.sleep(nanoseconds: 240_000_000) }
        func drainActions() async { await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } } }

        let option = CGEventFlags.maskAlternate.union(CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK)))
        let control = CGEventFlags.maskControl.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK)))
        shortcuts.enableHold(true, key: .rightOption)
        key(kVK_RightOption, option)
        key(kVK_RightControl, option.union(control))
        carbon(.toggle, kEventHotKeyPressed)
        carbon(.toggle, kEventHotKeyReleased)
        await waitForHold()
        results["shortcut_option_first_only_toggles"] = actions == ["toggle"]
        key(kVK_RightOption, control)

        actions = []
        key(kVK_RightOption, option.union(control))
        carbon(.command, kEventHotKeyPressed)
        carbon(.command, kEventHotKeyReleased)
        await waitForHold()
        results["shortcut_control_first_only_edits"] = actions == ["edit"]
        key(kVK_RightOption)

        actions = []
        key(kVK_RightOption, option)
        key(kVK_ANSI_E, option, kind: .keyDown)
        await waitForHold()
        results["shortcut_option_typing_does_not_record"] = actions.isEmpty
        key(kVK_RightOption)

        actions = []
        key(kVK_RightOption, option)
        await waitForHold()
        key(kVK_RightOption)
        await drainActions()
        results["shortcut_solo_hold_releases_once"] = actions == ["hold", "release"]

        actions = []
        key(kVK_RightOption, option)
        await waitForHold()
        carbon(.pasteLast, kEventHotKeyPressed)
        carbon(.pasteLast, kEventHotKeyReleased)
        key(kVK_RightOption)
        await drainActions()
        results["shortcut_chord_interrupts_owned_hold_first"] = actions == ["hold", "interrupt", "paste"]

        actions = []
        key(kVK_RightOption, option)
        await drainActions()
        shortcuts.suspend()
        shortcuts.resume()
        await waitForHold()
        results["shortcut_sleep_discards_pending_hold"] = actions.isEmpty

        actions = []
        carbon(.toggle, kEventHotKeyPressed)
        carbon(.toggle, kEventHotKeyPressed)
        carbon(.toggle, kEventHotKeyReleased)
        carbon(.toggle, kEventHotKeyPressed)
        carbon(.toggle, kEventHotKeyReleased)
        await drainActions()
        results["shortcut_one_action_per_press"] = actions == ["toggle", "toggle"]

        actions = []
        shortcuts.escape(true)
        if let old = shortcuts.eventID(for: .cancel) {
            carbon(.cancel, kEventHotKeyPressed)
            shortcuts.escape(false)
            shortcuts.escape(true)
            let staleRejected = sendHotKey(old, kEventHotKeyPressed) == OSStatus(eventNotHandledErr)
            carbon(.cancel, kEventHotKeyPressed)
            await drainActions()
            results["shortcut_replaced_escape_ignores_stale_events"] = staleRejected && actions == ["cancel"]
        } else {
            results["shortcut_replaced_escape_ignores_stale_events"] = false
        }
        return results
    }

    private static func windowIntegration(previewDirectory: URL?) async -> [String: Bool] {
        var retentionFailure = false
        let controller = DictationController(ephemeral: true, retentionCleanup: {
            if retentionFailure { throw CocoaError(.fileWriteNoPermission) }
        }, appIsActive: { true })
        let hub = Hub(controller: controller)
        guard let window = hub.window else { return ["hub_created": false] }
        AppMenus.install(settingsTarget: hub, settingsAction: #selector(Hub.navigate))
        hub.show()
        await Task.yield()
        var results = ["hub_uses_regular_activation": NSApp.activationPolicy() == .regular]
        func go(_ page: Int) {
            hub.navigation.selectedSegment = page
            hub.navigate()
        }
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            hub.observedActivation(finder)
            hub.observedActivation(.current)
            results["preceding_app_tracks_external_activation"] = hub.previousApp == finder
        }
        go(1)
        hub.words.string = "Synthetic vocabulary"
        window.makeFirstResponder(hub.words)
        hub.words.setSelectedRange(NSRange(location: 0, length: 0))
        let edit = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Edit" }
        let selectAll = edit?.items.first { $0.keyEquivalent == "a" }
        if let selectAll, let action = selectAll.action, selectAll.target == nil {
            // Exercise the responder chain owned by this fixture even when
            // another app is frontmost. The menu supplies the selector.
            window.firstResponder?.tryToPerform(action, with: selectAll)
        }
        results["native_edit_menu_selects_all"] = hub.words.selectedRange().length == 20
        results["sidebar_accessibility_exposes_selection"] =
            hub.sidebarButtons[1].accessibilityValue() as? Int == 1 && hub.sidebarButtons[0].accessibilityValue() as? Int == 0
        go(2)
        hub.snippetRows[0].0.stringValue = "synthetic trigger"
        hub.snippetRows[0].1.string = "Synthetic expansion"
        go(3)
        hub.styleRows[0].0.stringValue = "example.synthetic"
        go(4)
        hub.fields["maximum"]?.stringValue = "47"
        controller.validationChanged?()
        hub.refreshPermissions()
        results["settings_survive_validation_refresh"] = hub.fields["maximum"]?.stringValue == "47"
        results["navigation_does_not_save_settings"] = controller.preferences.maximumSeconds != 47
        go(1)
        results["vocabulary_draft_survives_navigation"] = hub.words.string == "Synthetic vocabulary"
        try? controller.history?.setDictionary(["Spelling added in review"])
        hub.saveCurrentDraft(nil)
        results["vocabulary_save_merges_external_additions"] =
            (try? controller.history?.dictionary()) == ["Spelling added in review", "Synthetic vocabulary"]
        go(2)
        results["snippet_draft_survives_navigation"] = hub.snippetRows[0].0.stringValue == "synthetic trigger" && hub.snippetRows[0].1.string == "Synthetic expansion"
        go(3)
        results["style_draft_survives_navigation"] = hub.styleRows[0].0.stringValue == "example.synthetic"
        go(4)
        hub.fields["maximum"]?.stringValue = "invalid"
        hub.saveCurrentDraft(nil)
        results["invalid_settings_remain_dirty_and_unapplied"] =
            hub.fields["maximum"]?.stringValue == "invalid" && controller.preferences.maximumSeconds != 47
        hub.fields["maximum"]?.stringValue = "47"
        hub.saveCurrentDraft(nil)
        results["valid_settings_save"] = controller.preferences.maximumSeconds == 47

        retentionFailure = true
        hub.fields["maximum"]?.stringValue = "48"
        hub.saveCurrentDraft(nil)
        results["retention_failure_survives_settings_save"] =
            controller.preferences.maximumSeconds == 48 && hub.statusLabel.stringValue.contains("could not be removed")
        retentionFailure = false

        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        let first = Utterance(timestamp: yesterday, application: "com.apple.TextEdit", duration: 1,
                              raw: "Older fixture", cleaned: "Older fixture.", inserted: "", outcome: "fixture", latency: 0)
        let newest = Utterance(application: "com.apple.Terminal", duration: 1, raw: "New fixture",
                               cleaned: "New fixture.", inserted: "", outcome: "fixture", latency: 0)
        try? controller.history?.save(first)
        go(0)
        hub.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        go(1)
        try? controller.history?.save(newest)
        go(0)
        results["history_refresh_preserves_record_identity"] =
            hub.selectedRecord?.id == first.id
                && hub.details.string.contains("Older fixture")

        let headings = [0, 2].compactMap { index in
            (hub.tableView(hub.table, viewFor: nil, row: index) as? NSTextField)?.stringValue
        }
        results["history_groups_today_yesterday"] = headings == ["Today", "Yesterday"]
            && !hub.tableView(hub.table, shouldSelectRow: 0) && hub.tableView(hub.table, shouldSelectRow: 1)
        window.makeFirstResponder(hub.table)
        hub.content.layoutSubtreeIfNeeded()
        if let cell = hub.table.view(atColumn: 0, row: hub.table.selectedRow, makeIfNecessary: true) as? HistoryEntryCell {
            results["keyboard_selected_row_has_copy"] = !cell.copyButton.isHidden
        } else { results["keyboard_selected_row_has_copy"] = false }
        if let previewDirectory, let list = hub.table.enclosingScrollView {
            results["history_preview"] = preview(list, "history", in: previewDirectory)
        }
        hub.search.stringValue = "New fixture"
        hub.reloadHistory()
        results["history_filter_clears_missing_selection"] = hub.table.numberOfRows == 2 && hub.selectedRecord == nil
        hub.search.stringValue = ""
        hub.reloadHistory()

        let layoutSizes = [NSSize(width: 760, height: 560), NSSize(width: 900, height: 650),
                           NSSize(width: 1040, height: 760), NSSize(width: 1140, height: 820)]
        func contained(_ view: NSView) -> Bool {
            if let scroll = view as? NSScrollView, let stack = scroll.documentView as? NSStackView {
                return stack.arrangedSubviews.allSatisfy { $0.frame.maxX <= stack.bounds.maxX + 1 }
            }
            return view.subviews.allSatisfy(contained)
        }
        results["hub_layout_matrix"] = layoutSizes.allSatisfy { size in
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
            return (0...4).allSatisfy { page in
                go(page)
                hub.content.layoutSubtreeIfNeeded()
                return contained(hub.content)
            }
        }

        window.performClose(nil)
        try? await Task.sleep(for: .milliseconds(150))
        if let sheet = window.attachedSheet {
            controller.start()
            results["focused_sheet_blocks_new_recording"] = controller.sessions.id == nil
            window.endSheet(sheet, returnCode: .alertThirdButtonReturn)
            try? await Task.sleep(for: .milliseconds(160))
            go(2)
            results["dirty_close_cancel_preserves_draft"] = window.isVisible && hub.snippetRows[0].0.stringValue == "synthetic trigger"
        } else {
            results["dirty_close_cancel_preserves_draft"] = false
        }
        let storedHistory = controller.history
        controller.history = nil
        window.performClose(nil)
        try? await Task.sleep(for: .milliseconds(120))
        if let sheet = window.attachedSheet {
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            try? await Task.sleep(for: .milliseconds(180))
            results["failed_save_vetoes_close_and_keeps_draft"] = window.isVisible && hub.snippetRows[0].0.stringValue == "synthetic trigger"
        } else {
            results["failed_save_vetoes_close_and_keeps_draft"] = false
        }
        controller.history = storedHistory

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = ResultReviewController(board: board, role: .historyReview, presentation: controller.presentation, geometryDefaults: nil)
        results["review_supports_native_minimize"] = review.window?.styleMask.contains(.miniaturizable) == true
        review.update(raw: "Synthetic review", cleaned: "Synthetic review.", outcome: "Fixture")
        review.present()
        window.orderOut(nil)
        results["parked_hub_keeps_regular_activation"] = NSApp.activationPolicy() == .regular
        review.window?.miniaturize(nil)
        try? await Task.sleep(for: .milliseconds(280))
        results["minimized_review_keeps_content_and_identity"] =
            review.window?.isMiniaturized == true && review.formattedText == "Synthetic review." && NSApp.activationPolicy() == .regular
        hub.close()
        await Task.yield()
        results["review_alone_keeps_regular_activation"] = NSApp.activationPolicy() == .regular
        review.close()
        try? await Task.sleep(for: .milliseconds(100))
        results["last_window_close_returns_to_accessory"] = NSApp.activationPolicy() == .accessory
        results["review_close_clears_content"] = review.formattedText.isEmpty && review.rawText.isEmpty

        let suite = "local.murmur.geometry." + UUID().uuidString
        if let defaults = UserDefaults(suiteName: suite) {
            let probe = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 780, height: 470),
                                 styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let placement = WindowPlacement(window: probe, role: .practice, defaults: defaults)
            var resized = probe.frame
            resized.size.width += 20
            probe.setFrame(resized, display: false)
            results["size_only_resize_persists_normal_frame"] =
                defaults.string(forKey: "workspaceFrame.practice").map(NSRectFromString) == resized
            let next = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 400),
                                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let restored = WindowPlacement(window: next, role: .practice, defaults: defaults)
            results["workspace_frame_restores_without_content"] = next.frame == resized && next.contentView?.subviews.isEmpty == true
            NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: probe)
            var duringTransition = resized
            duringTransition.size.width += 8
            probe.setFrame(duringTransition, display: false)
            let keptNormalSize = defaults.string(forKey: "workspaceFrame.practice").map(NSRectFromString) == resized
            placement.fullscreenTransitionFailed()
            duringTransition.size.width += 8
            probe.setFrame(duringTransition, display: false)
            results["failed_fullscreen_transition_resumes_frame_saving"] =
                keptNormalSize && defaults.string(forKey: "workspaceFrame.practice").map(NSRectFromString) == duringTransition
            withExtendedLifetime((placement, restored)) {}
            defaults.removePersistentDomain(forName: suite)
        }
        let fallback = NSRect(x: 0, y: 20, width: 900, height: 650)
        let negative = NSRect(x: -1600, y: 10, width: 1600, height: 900)
        let saved = NSRect(x: -1500, y: 70, width: 760, height: 560)
        let recover = WindowPlacement.reachable(saved, on: [fallback], fallback: fallback, initial: fallback)
        results["disconnected_display_frame_recovered"] = fallback.contains(recover) && recover.size == saved.size
        results["connected_negative_origin_frame_preserved"] =
            WindowPlacement.reachable(saved, on: [negative, fallback], fallback: fallback, initial: fallback) == saved
        let invalid = NSRect(x: CGFloat.nan, y: 0, width: 10, height: 10)
        results["invalid_frame_uses_initial_frame"] =
            WindowPlacement.reachable(invalid, on: [fallback], fallback: fallback, initial: fallback) == fallback

        let compact = WindowPlacement.reachable(NSRect(x: 10, y: 10, width: 5, height: 5),
                                                 on: [fallback], fallback: fallback, initial: fallback,
                                                 minimum: NSSize(width: 760, height: 560))
        results["corrupt_tiny_saved_frame_recovers_minimum"] = compact.size == NSSize(width: 760, height: 560)

        var status = PermissionStatus.notDetermined
        var requests = 0
        var opens = 0
        var refreshes = 0
        let permission = PermissionAccess(status: { _ in status }, request: { _ in
            requests += 1
            status = .denied
        }, open: { _ in opens += 1; return true })
        _ = await permission.perform(.microphone) { refreshes += 1 }
        _ = await permission.perform(.microphone) { refreshes += 1 }
        status = .restricted
        _ = await permission.perform(.microphone) { refreshes += 1 }
        status = .authorized
        _ = await permission.perform(.microphone) { refreshes += 1 }
        results["permission_request_and_recovery_routes"] = requests == 1 && opens == 1 && refreshes == 2 && permission.pending.isEmpty

        var reduceMotion = false
        let center = NotificationCenter()
        let indicator = Indicator(defaults: nil, workspaceNotifications: center, reducedMotion: { reduceMotion })
        indicator.show("Processing", phase: .processing)
        let animated = indicator.animating
        reduceMotion = true
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        results["live_reduce_motion_stops_processing_animation"] =
            animated && !indicator.animating && indicator.content.reduceMotion && indicator.panel.isVisible
        indicator.show("Listening", phase: .listening)
        results["reduced_motion_keeps_live_meter"] = indicator.animating && !indicator.panel.canBecomeKey
        indicator.hide()
        reduceMotion = false
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        results["display_preference_does_not_show_hidden_indicator"] = !indicator.animating && !indicator.panel.isVisible
        NSApp.mainMenu = nil
        return results
    }

    private static func sendHotKey(_ identity: EventHotKeyID, _ kind: Int) -> OSStatus {
        var event: EventRef?
        let created = CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), GetCurrentEventTime(), UInt32(kEventAttributeNone), &event)
        guard created == noErr, let event else { return created }
        defer { ReleaseEvent(event) }
        var identity = identity
        let parameter = SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identity)
        guard parameter == noErr else { return parameter }
        return SendEventToEventTarget(event, GetApplicationEventTarget())
    }
}

#endif
