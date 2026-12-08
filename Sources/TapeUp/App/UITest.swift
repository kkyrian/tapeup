import AVFoundation
import AppKit
import SwiftUI
import TapeUpCore

/// `TapeUp uitest --out <dir> [--record]`: drives the real panel, the real
/// window and the real model through the flows a person uses, and after each
/// step checks that the window is exactly as tall as its content and that its
/// top stays put. With `--record` it also records, pauses, resumes and stops
/// for real (run it from the app bundle, which holds the permissions).
/// Saves a picture of every step and exits non-zero on any failure.
@MainActor
enum UITest {
    private static let keys = [
        "recordingsRoot", "recordMicrophone", "recordComputer", "floatingControls", "floatingControlsOrigin",
        "transcribe", "floatingTranscript",
    ]

    private static func textField(placeholder: String, in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
        for child in view.subviews {
            if let found = textField(placeholder: placeholder, in: child) { return found }
        }
        return nil
    }

    /// Silent stereo AAC, standing in for a recording's audio.
    private static func writeSilence(seconds: Int, to url: URL) {
        let rate = 16_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)),
            let file = try? AVAudioFile(
                forWriting: url,
                settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2])
        else { return }
        buffer.frameLength = buffer.frameCapacity
        for _ in 0..<seconds { try? file.write(from: buffer) }
    }

    static func run(out: String, record: Bool, agent: AgentKind? = nil) {
        let outURL = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        let defaults = Settings.store
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tapeup-uitest-\(UUID().uuidString)")
        let root = base.appendingPathComponent("recordings")
        Snapshot.seed(root)
        defaults.set(root.path, forKey: "recordingsRoot")
        for key in keys.dropFirst() { defaults.removeObject(forKey: key) }

        EditMenu.install()
        ClickTargets.recording = true
        let model = AppModel()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "UITest"
        let panel = PanelController(model: model, anchor: item.button!)
        model.showPanel = { panel.show(takingFocus: false) }
        FloatingControls.capturable = true
        let floating = FloatingControls(model: model) {
            model.stop()
            if !panel.isVisible { panel.show(takingFocus: false) }
        }
        var failures: [String] = []
        var step = 0
        var top: CGFloat?

        func settle(_ seconds: Double = 0.6) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func expect(_ ok: Bool, _ what: String) {
            if !ok { failures.append("step \(step): \(what)") }
            print(ok ? "  ok  \(what)" : "  FAIL \(what)")
        }

        func check(_ name: String) {
            step += 1
            settle()
            for _ in 0..<40 where panel.isResizing { settle(0.05) }
            floating.update()
            print(String(format: "%02d %@", step, name))
            let window = panel.window
            guard window.isVisible else { return expect(false, "panel is visible") }
            let natural = naturalHeight(model: model)
            expect(
                abs(window.frame.height - natural) <= 1,
                "window height \(Int(window.frame.height)) matches content \(Int(natural))")
            if let content = window.contentView, let host = content.subviews.first {
                expect(
                    host.frame == content.bounds,
                    "content fills the window exactly (host \(host.frame), window \(content.bounds))")
            }
            expect(
                abs(PanelView.laidOutHeight - window.frame.height) <= 1,
                "SwiftUI lays out at the window height (\(Int(PanelView.laidOutHeight)))")
            if let top { expect(abs(window.frame.maxY - top) <= 1, "top edge stays put") }
            top = window.frame.maxY
            if floating.window.isVisible {
                let pill = Process()
                pill.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                pill.arguments = [
                    "-x", "-o", "-l\(floating.window.windowNumber)",
                    outURL.appendingPathComponent(String(format: "%02d-%@-floating.png", step, name)).path,
                ]
                try? pill.run()
                pill.waitUntilExit()
            }
            roundedOnScreen(
                window, file: outURL.appendingPathComponent(String(format: "%02d-%@-shadow.png", step, name)),
                expect: expect)
            let shot = Process()
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = [
                "-x", "-o", "-l\(window.windowNumber)",
                outURL.appendingPathComponent(String(format: "%02d-%@-screen.png", step, name)).path,
            ]
            try? shot.run()
            shot.waitUntilExit()
            let shotURL = outURL.appendingPathComponent(String(format: "%02d-%@-screen.png", step, name))
            if let data = try? Data(contentsOf: shotURL), let image = NSBitmapImageRep(data: data) {
                // What is really on screen: the panel's edges must be painted,
                // not left see-through by a stale layout.
                let x = image.pixelsWide / 2
                let edges = [2, image.pixelsHigh / 2, image.pixelsHigh - 3]
                let clear = edges.filter { (image.colorAt(x: x, y: $0)?.alphaComponent ?? 0) < 0.5 }
                expect(clear.isEmpty, "panel painted at top, middle and bottom on screen")
            }
            if let content = window.contentView,
                let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds)
            {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?
                    .write(to: outURL.appendingPathComponent(String(format: "%02d-%@.png", step, name)))
            }
        }

        panel.show()
        check("idle")
        let idleHeight = panel.window.frame.height
        // The import bar moves within a file, not only between files.
        let file = { (state: Imports.State, copied: Double) in
            Imports.Item(url: URL(fileURLWithPath: "/x/\(UUID())"), state: state, copied: copied)
        }
        expect(
            abs(Imports.copiedShare(of: [file(.copying, 0.85)]) - 0.85) < 0.001,
            "one file 85% copied fills 85% of the bar")
        expect(
            abs(Imports.copiedShare(of: [file(.copied, 1), file(.copying, 0.5), file(.ready, 0)]) - 0.5) < 0.001,
            "a file and a half of three fills half the bar")
        expect(
            abs(Imports.copiedShare(of: [file(.failed("x"), 0), file(.copying, 0), file(.duplicate, 0)]) - 0.5) < 0.001,
            "a failed file counts as done and a duplicate not at all")
        expect(Imports.copiedShare(of: []) == 0, "nothing to copy leaves the bar empty")
        expect(file(.copying, 0).copyStatus == "Copying… 0%", "a file not being encoded says Copying")
        expect(file(.copying, 0.42).copyStatus == "Encoding… 42%", "a file reporting progress says Encoding")
        // From a recording, Get names from your AI opens on the steps.
        model.openPeople(filling: true)
        settle(0.3)
        expect(ClickTargets.frame("Copy request") != nil, "Get names from your AI opens People on its steps")
        model.closePeople()
        settle(0.2)
        model.openPeople()
        settle(0.3)
        expect(ClickTargets.frame("Copy request") == nil, "People from the menu opens on the list")
        check("people")
        let seeded = model.peopleList
        // ⌘V the way a person pastes a name copied from an email, through
        // the key equivalent, not by setting the text.
        if let field = textField(placeholder: "Add a person", in: panel.window.contentView) {
            let board = NSPasteboard.general
            let kept = board.pasteboardItems?.map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
            }
            board.clearContents()
            board.setString("Priya Shah", forType: .string)
            panel.window.makeFirstResponder(field)
            settle(0.2)
            let paste = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: panel.window.windowNumber, context: nil, characters: "v",
                charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)
            expect(NSApp.mainMenu?.performKeyEquivalent(with: paste!) == true, "⌘V reaches the text field")
            settle(0.2)
            let locked = NSApp.keyWindow == nil ? ": no window has the keyboard; is the screen locked?" : ""
            expect(
                field.stringValue == "Priya Shah", "a pasted name lands in Add a person (\(field.stringValue))\(locked)"
            )
            field.stringValue = ""
            panel.window.makeFirstResponder(nil)
            board.clearContents()
            for item in kept ?? [] {
                let restored = NSPasteboardItem()
                for (type, data) in item { restored.setData(data, forType: type) }
                board.writeObjects([restored])
            }
        } else {
            expect(false, "the Add a person field is on the page")
        }
        expect(model.addPerson("Nora Quinn", note: "advisor"), "a person is added by hand")
        expect(!model.addPerson("nora quinn", note: nil), "a listed name is refused")
        expect(model.peopleNotice == .taken("nora quinn"), "and the page says so")
        expect(model.updatePerson("Nora Quinn", to: "Nora Quinn-Lee", note: "lab"), "a person is edited in place")
        if let you = seeded.you {
            expect(!model.updatePerson("Nora Quinn-Lee", to: you, note: nil), "no one can take the user's name")
        }
        check("people-edited")
        expect(
            model.peopleList.people.last == .init(name: "Nora Quinn-Lee", context: "lab"),
            "people.json holds the edit (\(model.peopleList.people.last.map(\.name) ?? "none"))")
        model.removePerson("Nora Quinn-Lee")
        expect(model.peopleList == seeded, "removing them leaves the list as it was")
        model.closePeople()
        check("people-back")
        model.openSettings()
        check("settings")
        if Updates.isSetUp {
            let automatic = model.automaticUpdates
            expect(click("Automatic updates", in: panel), "Settings has an Automatic updates switch")
            settle(0.2)
            expect(
                model.automaticUpdates != automatic, "the switch turns automatic updates \(automatic ? "off" : "on")")
            model.automaticUpdates = automatic
        }
        model.closeSettings()
        check("settings-back")
        expect(abs(panel.window.frame.height - idleHeight) <= 1, "back from Settings at the same height")
        expect(abs(panel.window.frame.height - idleHeight) <= 1, "back to the same height as before")

        model.toggleTesting()
        check("checking-levels")
        model.toggleTesting()
        check("checking-off")

        model.toggleMicrophone()
        check("mic-off")
        expect(!model.microphoneOn, "mic is off")
        model.toggleComputer()
        expect(model.computerOn, "the last source on cannot be turned off")
        model.toggleMicrophone()
        check("mic-on")

        model.transcription.toggle()
        check("transcript-off")
        expect(!model.transcription.enabled && model.transcription.status == "Off", "transcript row says Off")
        model.transcription.toggle()
        check("transcript-on")
        expect(model.transcription.enabled, "transcripts back on")

        // An old recording with no audio: Transcribe, then the failure turns
        // the button into Try again.
        if let old = model.recent.last {
            model.open(old)
            check("card-no-transcript")
            expect(old.transcript == .none, "old recording has no transcript")
            model.makeTranscript(old)
            for _ in 0..<80 where model.card?.entry.transcript != .failed { settle(0.25) }
            check("card-transcript-failed")
            expect(model.card?.entry.transcript == .failed, "a recording with no audio fails and offers Try again")
            model.closeCard()
        }

        let entry = model.recent[1]
        model.open(entry)
        check("card")
        model.copy(entry)
        check("card-copied")
        model.setTitle("Lab sync renamed")
        check("card-renamed")
        let renamed = model.card?.entry.folder ?? entry.folder
        expect(RecordingLibrary.entry(at: renamed)?.title == "Lab sync renamed", "title saved to meta.json")
        expect(
            renamed.lastPathComponent.hasSuffix(" Lab sync renamed"), "folder renamed (\(renamed.lastPathComponent))")
        var people = entry.people
        people.names.append("Ana")
        model.setPeople(people)
        check("card-people")
        model.closeCard()
        check("card-back")
        expect(abs(panel.window.frame.height - idleHeight) <= 8, "list height close to before")

        // Speaker labels from voices already heard: the count sets how many,
        // without one the estimate is shown on its chip, names rewrite the file.
        if let labeled = model.recent.first(where: { VoicePrints.read(in: $0.folder) != nil }) {
            // A made title may rename the folder at any point; follow the card.
            func current() -> RecordingEntry { model.card?.entry ?? labeled }
            model.open(labeled)
            check("card-speakers-offered")
            expect(labeled.transcript == .done, "the seeded recording is transcribed")
            model.labelSpeakers()
            check("card-speakers-two")
            let two = model.speakers.result(for: current())
            expect(two?.voices.count == 2 && two?.estimated == false, "the count of 2 finds 2 voices")
            var people = labeled.people
            people.count = nil
            model.setPeople(people)
            check("card-speakers-estimated")
            let estimate = model.speakers.result(for: current())
            expect(estimate?.estimated == true && estimate?.voices.count == 3, "without a count, 3 voices estimated")
            model.nameVoice(1, "Priya Shah", in: current())
            check("card-speakers-named")
            expect(
                model.card?.entry.people.names.contains("Priya Shah") == true && model.card?.entry.people.count == nil,
                "naming a voice adds them to who was there, leaving the count")
            expect(model.peopleList.contains("Priya Shah"), "and to the people list")
            let file = current().folder.appendingPathComponent(SpeakerLabels.fileName)
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            expect(text.contains("Priya Shah: Thanks for making time"), "the name is in the labeled transcript")
            model.copyTranscript(current())
            expect(
                NSPasteboard.general.string(forType: .string)?.contains("Voice 2:") == true,
                "Copy transcript copies the labeled one")
            people.count = 3
            model.setPeople(people)
            check("card-speakers-same-count")
            expect(
                model.speakers.result(for: current())?.names[1] == "Priya Shah", "tapping the same number keeps names")
            // Play: a voice's turns back to back, its quote following the
            // line heard; another voice or a second click stops it, naming
            // keeps it going, and the row never moves. The seeded audio is
            // silence just long enough for the first two voices' first turns.
            let player = model.speakers.player
            if let result = model.speakers.result(for: current()), result.voices.count >= 2 {
                let (first, second) = (result.voices[0].id, result.voices[1].id)
                let lines = TranscriptDocument.lines(in: current().folder) ?? []
                let turns = SpeakerLabels.turns(
                    of: result, heard: VoicePrints.read(in: current().folder), lines: lines)
                let starts = [first, second].map { turns[$0]?.map(\.start).min() ?? 0 }
                writeSilence(seconds: Int(starts.max() ?? 0) + 10, to: current().audio)
                let opening = zip(lines, result.assigned).first { $0.1 == first }?.0.text
                player.toggle(first, in: current(), result: result)
                check("card-speakers-playing")
                let playingHeight = panel.window.frame.height
                expect(player.isPlaying(first, in: current()), "Play plays the voice")
                expect((player.playedSeconds() ?? 0) > 0.2, "its audio is heard (\(player.playedSeconds() ?? -1) s)")
                expect(
                    player.line != nil && player.line == opening,
                    "the quote is the line heard (\(player.line ?? "none"))")
                model.speakers.name(second, "Mei", in: current())
                settle(0.2)
                expect(player.isPlaying(first, in: current()), "naming a voice keeps it playing")
                player.toggle(second, in: current(), result: result)
                settle(0.3)
                expect(
                    player.isPlaying(second, in: current()) && !player.isPlaying(first, in: current()),
                    "playing another voice stops the first")
                expect((player.playedSeconds() ?? 9) < 0.6, "and plays the second from its start")
                player.toggle(second, in: current(), result: result)
                check("card-speakers-stopped")
                expect(player.playing == nil && player.line == nil, "clicking again stops")
                expect(panel.window.frame.height == playingHeight, "playing or stopped, the rows stay put")
                model.speakers.name(second, nil, in: current())
                // Another count makes other voices: what was playing stops.
                player.toggle(first, in: current(), result: result)
                var recount = current().people
                recount.count = 2
                model.setPeople(recount)
                settle(0.3)
                expect(player.playing == nil, "a recount stops the voice playing")
                recount.count = 3
                model.setPeople(recount)
                settle(0.3)
            } else {
                expect(false, "the seeded recording has two voices to play")
            }
            // A title made by the on-device model names the recording.
            if Titles.available {
                for _ in 0..<80 where model.card?.entry.title == nil { settle(0.25) }
                check("card-title-made")
                let title = model.card?.entry.title
                expect(title != nil, "the recording is named from its transcript (\(title ?? "none"))")
            }
            if let result = model.speakers.result(for: current()), let voice = result.voices.first {
                player.toggle(voice.id, in: current(), result: result)
                settle(0.2)
                expect(player.playing != nil, "a voice plays before the card closes")
            }
            let sourceStamp = RecordingLibrary.stamp(of: current().folder)
            model.closeCard()
            expect(player.playing == nil, "closing the card stops the voice")

            // Remembered voices: two later copies of this meeting fill in the
            // name given here; correcting the later one offers the earlier one.
            // A made title renamed the folder: find it by its stamp.
            let source =
                RecordingLibrary(root: model.root).folder(withStamp: sourceStamp).flatMap(RecordingLibrary.entry(at:))
                ?? labeled
            func copy(after hours: Double) -> URL? {
                let library = RecordingLibrary(root: model.root)
                guard let folder = try? library.newFolder(at: source.started.addingTimeInterval(hours * 3600))
                else { return nil }
                let skip: Set<String> = [
                    "meta.json", ".speakers.json", SpeakerLabels.fileName, "events.jsonl",
                ]
                for name in (try? FileManager.default.contentsOfDirectory(atPath: source.folder.path)) ?? []
                where !skip.contains(name) {
                    try? FileManager.default.copyItem(
                        at: source.folder.appendingPathComponent(name), to: folder.appendingPathComponent(name))
                }
                var meta = MetaFile.read(source.folder) ?? [:]
                for key in ["title", "title_suggestion", "who_was_there", "speaker_labels", "keep_audio"] {
                    meta[key] = nil
                }
                meta["started"] = ISO8601DateFormatter().string(from: source.started.addingTimeInterval(hours * 3600))
                try? MetaFile.update(folder) { $0 = meta }
                return folder
            }
            let named = model.speakers.result(for: source)?.names ?? [:]
            expect(named.values.contains("Priya Shah"), "the meeting has a named voice to remember (\(named))")
            let peopleBefore = model.peopleList
            var later: [String] = []
            for hours in [1.0, 2.0] {
                guard let folder = copy(after: hours) else { continue }
                let stamp = RecordingLibrary.stamp(of: folder)
                later.append(stamp)
                model.reload()
                guard let entry = model.allEntries.first(where: { RecordingLibrary.stamp(of: $0.folder) == stamp })
                else { continue }
                model.open(entry)
                model.labelSpeakers()
                for _ in 0..<40 where model.speakers.result(for: model.card?.entry ?? entry) == nil { settle(0.1) }
                let result = model.speakers.result(for: model.card?.entry ?? entry)
                let voice = named.first { $0.value == "Priya Shah" }?.key ?? -1
                expect(
                    result?.names[voice] == "Priya Shah" && result?.provenance(for: voice).origin == .filled,
                    "a later meeting fills in the remembered voice (\(result?.names ?? [:]))")
                expect(
                    model.card?.entry.people.names.contains("Priya Shah") == true,
                    "and puts them in who was there")
                model.closeCard()
            }
            expect(model.peopleList == peopleBefore, "filling in names adds no one to the people list")
            if later.count == 2, let folder = RecordingLibrary(root: model.root).folder(withStamp: later[1]),
                let entry = RecordingLibrary.entry(at: folder),
                let voice = named.first(where: { $0.value == "Priya Shah" })?.key
            {
                model.open(entry)
                settle(0.3)
                model.nameVoice(voice, "Nora Quinn", in: entry)
                settle(0.3)
                check("card-past-fills")
                let offer = model.speakers.offer
                expect(
                    offer?.from == "Priya Shah" && offer?.hits.map(\.stamp) == [later[0]],
                    "correcting a fill offers the earlier unchecked one (\(offer?.hits.map(\.stamp) ?? []))")
                expect(
                    model.card?.entry.people.names.contains("Priya Shah") == false,
                    "the wrong name leaves who was there")
                expect(click("Change all past fills", in: panel), "Change all clicks")
                settle(0.3)
                check("card-past-fills-changed")
                let earlier = RecordingLibrary(root: model.root).folder(withStamp: later[0])
                expect(
                    earlier.flatMap { SpeakerLabels.result(in: $0)?.names[voice] } == "Nora Quinn",
                    "and changes it too")
                model.speakers.undoOffer()
                expect(
                    earlier.flatMap { SpeakerLabels.result(in: $0)?.names[voice] } == "Priya Shah",
                    "Undo puts the earlier name back")
                model.closeCard()

                // Renaming a person rewrites every recording, with Undo.
                expect(model.updatePerson("Nora Quinn", to: "Nora Quinn-Lee", note: nil), "a person is renamed")
                let renamedFolder = RecordingLibrary(root: model.root).folder(withStamp: later[1]) ?? folder
                let renamedText =
                    (try? String(
                        contentsOf: renamedFolder.appendingPathComponent(SpeakerLabels.fileName), encoding: .utf8))
                    ?? ""
                expect(
                    renamedText.contains("Nora Quinn-Lee:") && (model.lastRename?.recordings ?? 0) >= 1,
                    "the rename reaches the labeled transcripts (\(model.lastRename?.recordings ?? 0))")
                model.undoRename()
                expect(model.peopleList.contains("Nora Quinn"), "Undo puts the old name back")
                // A name already listed asks to merge, then merges.
                _ = model.addPerson("Priya Sha", note: nil)
                expect(!model.updatePerson("Priya Sha", to: "priya shah", note: nil), "a listed name asks first")
                expect(model.mergeAsk?.into == "Priya Shah", "to merge into the one listed")
                model.confirmMerge()
                expect(!model.peopleList.contains("Priya Sha"), "merging leaves one of them")
            } else {
                expect(false, "two later meetings were made from the labeled one")
            }
        } else {
            expect(false, "a seeded recording has voices to label")
        }

        // The user's own agent, called for real (only with --agent): a title
        // through the fallback after a failing tuned call, then names said
        // aloud, suggested from the known people only.
        if let agent,
            let folder = try? RecordingLibrary(root: model.root).newFolder(at: Date().addingTimeInterval(-600))
        {
            model.agents.testing = agent
            model.agents.testingModel = "no-such-model"
            Snapshot.seedNamesSaidAloud(folder)
            model.reload()
            if let entry = model.recent.first(where: { $0.folder.lastPathComponent == folder.lastPathComponent }) {
                let began = Date()
                model.open(entry)
                for _ in 0..<600 where model.card?.entry.title == nil { settle(0.25) }
                let title = model.card?.entry.title
                expect(
                    title != nil,
                    "\(agent.name) names the recording after the tuned call fails (\(title ?? "none"), \(Int(Date().timeIntervalSince(began))) s)"
                )
                // Named, the recording's folder carries its title.
                let entry = model.card?.entry ?? entry
                model.agents.testingModel = nil
                let events =
                    (try? String(contentsOf: entry.folder.appendingPathComponent("events.jsonl"), encoding: .utf8))
                    ?? ""
                expect(events.contains("\"by\":\"\(agent.rawValue)\""), "the title is logged as the agent's")
                expect(
                    events.components(separatedBy: "agent failed").count == 1,
                    "only the failing tuned call is retried, nothing logged (\(events.suffix(1500)))")
                model.closeCard()
            }
            // Signed out, or out of its weekly limit: nothing shows but a
            // dot on ···, the reason is logged, and the next recording tries again.
            let fake = base.appendingPathComponent("fake-agent")
            try? "#!/bin/sh\necho 'Weekly limit reached' >&2\nexit 1\n".write(
                to: fake, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            AgentRunner.testingBinary = fake
            if let other = try? RecordingLibrary(root: model.root).newFolder(at: Date().addingTimeInterval(-300)) {
                Snapshot.seedNamesSaidAloud(other)
                model.reload()
                if let entry = model.recent.first(where: { $0.folder.lastPathComponent == other.lastPathComponent }) {
                    model.open(entry)
                    model.labelSpeakers()
                    // The made title renames the folder; follow it by its stamp.
                    let stamp = RecordingLibrary.stamp(of: entry.folder)
                    func current() -> RecordingEntry {
                        RecordingLibrary(root: model.root).folder(withStamp: stamp).flatMap(RecordingLibrary.entry(at:))
                            ?? entry
                    }
                    func failures() -> Int {
                        let events = current().folder.appendingPathComponent("events.jsonl")
                        return ((try? String(contentsOf: events, encoding: .utf8)) ?? "").components(
                            separatedBy: "agent failed"
                        ).count - 1
                    }
                    for _ in 0..<120 where failures() < 1 { settle(0.25) }
                    model.closeCard()
                    check("list-agent-signed-out")
                    expect(failures() == 1, "a failing agent is logged once, for the title (\(failures()))")
                    expect(model.agents.needsAttention, "a signed-out agent puts a dot on ···")
                    expect(
                        model.agents.settingsTitle == "Settings… · \(agent.name) Signed Out",
                        "the Settings item says the agent is signed out")
                } else {
                    expect(false, "the second agent recording is listed (\(other.lastPathComponent))")
                }
            } else {
                expect(false, "a second agent recording can be made")
            }
            AgentRunner.testingBinary = nil
            model.agents.testing = nil
            model.agents.refreshNow()
        }

        // Exercise app-routed requests directly. Staged CLI subprocesses must
        // always work alone, so they cannot contact the user's running app.
        func command(_ request: [String: String], timeout: TimeInterval = 120) -> (status: Int32, out: String) {
            var finished = false
            var refusal: Refusal?
            var folder: URL?
            var output: String?
            model.handle(request) { error, target, result in
                refusal = error
                folder = target
                output = result
                finished = true
            }
            let deadline = Date().addingTimeInterval(timeout)
            while !finished && Date() < deadline { settle(0.1) }
            guard finished else { return (1, "app request timed out") }
            if output == nil, refusal == nil, let folder, request["command"] == "transcribe" {
                while RecordingLibrary.entry(at: folder)?.transcript == .pending && Date() < deadline { settle(0.1) }
                if RecordingLibrary.entry(at: folder)?.transcript == .failed { return (1, "transcription_failed") }
            }
            if let refusal { return (refusal.code == "usage" ? 2 : 1, refusal.code + ": " + refusal.message) }
            return (0, output ?? folder?.path ?? "")
        }
        do {
            _ = try CLIWork.decode(nil)
            expect(false, "an old app's missing output is refused")
        } catch let refusal as Refusal {
            expect(
                refusal.code == "app_outdated" && !refusal.retryable && refusal.suggestion != nil,
                "old app output has a permanent, actionable refusal")
        } catch { expect(false, "old app output uses a CLI refusal") }
        expect(!CommandLink.accepts(["output": "{}"]), "a valid-looking legacy reply cannot bypass the safety protocol")
        expect(CommandLink.accepts(["protocol": CommandLink.version]), "the current reply protocol is recognized")
        do {
            let foreign = try model.importLibrary.newFolder(at: Date().addingTimeInterval(3600))
            let worker = Process()
            worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
            worker.arguments = ["30"]
            try worker.run()
            defer {
                worker.terminate()
                worker.waitUntilExit()
                try? FileManager.default.removeItem(at: foreign)
            }
            try MetaFile.update(foreign) {
                $0 = [
                    "status": "recorded", "started": ISO8601DateFormatter().string(from: Date()),
                    "transcript": ["status": "waiting", "pid": worker.processIdentifier],
                ]
            }
            let entry = RecordingLibrary.entry(at: foreign)!
            model.transcription.start(pending: [entry])
            expect(
                !model.transcription.working.contains(RecordingLibrary.stamp(of: foreign)),
                "startup does not adopt a live CLI worker")
            do {
                try model.transcription.ensure(entry)
                expect(false, "live transcription owner must be respected")
            } catch { expect(true, "an explicit request cannot steal a live CLI transcript") }
            do {
                try model.speakers.ensureLabels(entry, count: nil)
                expect(false, "live worker must be respected")
            } catch { expect(true, "speaker work cannot steal a live CLI recording") }
        } catch { expect(false, "the live worker ownership fixture can be created") }
        if let target = model.recent.first(where: { $0.title == nil && $0.transcript == .none }) {
            let stamp = RecordingLibrary.stamp(of: target.folder)
            let named = command(["command": "title", "recording": stamp, "value": "Budget review"])
            expect(
                named.status == 0 && model.recent.contains { $0.title == "Budget review" },
                "app-routed title refreshes the list")
            let absent = command(["command": "speakers", "recording": stamp])
            expect(
                absent.status == 1 && absent.out.contains("no_transcript"), "app-routed speakers requires a transcript")
            // The seed has an empty audio file. Remove that fixture file to
            // exercise the missing-audio preflight rather than a decoder error.
            if let current = model.importLibrary.folder(withStamp: stamp),
                let audio = RecordingLibrary.entry(at: current)?.audio
            {
                try? FileManager.default.removeItem(at: audio)
            }
            let transcribed = command(["command": "transcribe", "recording": stamp])
            expect(
                transcribed.status == 1 && transcribed.out.contains("no_audio"),
                "app-routed transcription reports missing audio")
            let home = model.root
            let away = home.deletingLastPathComponent().appendingPathComponent("moved-by-command")
            let moved = command(["command": "folder", "value": away.path, "move": "1"])
            expect(
                moved.status == 0 && model.root.standardizedFileURL == away.standardizedFileURL,
                "app-routed folder moves recordings")
            let back = command(["command": "folder", "value": home.path, "move": "1"])
            expect(
                back.status == 0 && model.root.standardizedFileURL == home.standardizedFileURL,
                "app-routed folder moves them back")
        }
        // Accepting the request binds its root before its async task starts.
        let acceptedRoot = model.root
        var switchedDone = false
        var switchedCode: String?
        model.handle(["command": "import", "value": base.appendingPathComponent("not-opened.wav").path]) {
            refusal, _, _ in
            switchedCode = refusal?.code
            switchedDone = true
        }
        model.changeRoot(to: base.appendingPathComponent("import-root-switch"), moving: false)
        for _ in 0..<50 where !switchedDone { settle(0.1) }
        expect(
            switchedDone && switchedCode == "folder_changed",
            "an accepted import cannot switch roots before its task starts")
        model.changeRoot(to: acceptedRoot, moving: false)
        let cliSource = base.appendingPathComponent("cli-import.m4a")
        writeSilence(seconds: 1, to: cliSource)
        let imported = command(["command": "import", "value": cliSource.path, "title": "Mei interview"])
        expect(
            imported.status == 0 && imported.out.contains("true"),
            "app-routed import completes all stages (\(imported.out))")
        if let entry = model.allEntries.first(where: { $0.title == "Mei interview" }) {
            let stamp = RecordingLibrary.stamp(of: entry.folder)
            expect(
                entry.transcript == .done && CLIWork.labelsCurrent(entry.folder, count: nil),
                "import ensures transcript and labels")
            let again = command(["command": "import", "value": cliSource.path])
            expect(again.status == 0 && again.out.contains("false"), "app-routed import retry reuses the recording")
            let wasEnabled = model.transcription.enabled
            if wasEnabled { model.transcription.toggle() }
            try? RecordingLibrary.markTranscript("waiting", in: entry.folder)
            if let pending = RecordingLibrary.entry(at: entry.folder) { model.transcription.start(pending: [pending]) }
            expect(model.transcription.working.contains(stamp), "a disabled pending transcript is queued")
            let resumed = command(["command": "import", "value": cliSource.path], timeout: 30)
            expect(
                resumed.status == 0 && RecordingLibrary.entry(at: entry.folder)?.transcript == .done,
                "import makes a disabled queued transcript explicit and finishes")
            if wasEnabled { model.transcription.toggle() }
            let lines = [TranscriptLine(start: 0, end: 1, text: "A short interview.")]
            try? TranscriptDocument.render(lines: lines, labeled: false, model: "test").write(
                to: entry.folder.appendingPathComponent(TranscriptDocument.fileName), atomically: true, encoding: .utf8)
            try? JSONEncoder().encode(lines).write(
                to: entry.folder.appendingPathComponent(TranscriptDocument.linesFileName))
            let heard = VoicePrints(turns: [.init(start: 0, end: 1, voice: 1)], prints: [:])
            try? SpeakerLabels.save(
                SpeakerLabels.label(lines: lines, heard: heard, count: 1), lines: lines, in: entry.folder)
            let listed = command(["command": "voices", "recording": stamp])
            expect(listed.status == 0 && listed.out.contains("A short interview."), "app route lists voices")
            let wire = CommandLink.wireRequest([
                "command": "voices", "action": "name", "recording": stamp, "voice": "1", "value": "Mei",
            ])
            let legacy = command(wire)  // an old handler sees an unknown command, never 'voices'
            expect(
                legacy.status != 0 && SpeakerLabels.result(in: entry.folder)?.names[1] == nil,
                "old handlers reject the versioned mutation without changing a voice")
            expect(
                CommandLink.appRequest(["command": "voices"]) == nil
                    && CommandLink.appRequest(wire)?["command"] == "voices",
                "only versioned requests enter the app bridge")
            do {
                let center = DistributedNotificationCenter.default()
                let listener = CommandLink.listen(model)
                defer { center.removeObserver(listener) }
                func bridge(_ request: [String: String]) -> [String: String]? {
                    let id = UUID().uuidString
                    var answer: [String: String]?
                    let observer = center.addObserver(forName: CommandLink.reply, object: nil, queue: .main) { note in
                        guard let reply = note.userInfo as? [String: String], reply["id"] == id,
                            reply["taken"] == nil, reply["progress"] == nil
                        else { return }
                        MainActor.assumeIsolated { answer = reply }
                    }
                    defer { center.removeObserver(observer) }
                    var message = request
                    message["id"] = id
                    message["root"] = model.root.standardizedFileURL.path
                    center.postNotificationName(
                        CommandLink.request, object: nil, userInfo: message, deliverImmediately: true)
                    let deadline = Date().addingTimeInterval(5)
                    while answer == nil && Date() < deadline { settle(0.1) }
                    return answer
                }
                let bridged = bridge(CommandLink.wireRequest(["command": "voices", "recording": stamp]))
                expect(
                    bridged.map(CommandLink.accepts) == true
                        && bridged?["output"]?.contains("A short interview.") == true,
                    "the versioned notification bridge decodes and answers the CLI request")
                let rejected = bridge([
                    "command": "voices", "action": "name", "recording": stamp, "voice": "1", "value": "Mei",
                ])
                expect(
                    rejected?["error"] == "app_outdated" && SpeakerLabels.result(in: entry.folder)?.names[1] == nil,
                    "the real notification listener refuses a legacy mutation before it reaches the model")
            }
            let named = command([
                "command": "voices", "action": "name", "recording": stamp, "voice": "1", "value": "José Ortiz",
            ])
            expect(
                named.status == 0 && model.peopleList.contains("José Ortiz"), "app-routed voice naming refreshes People"
            )
            let labels = command(["command": "speakers", "recording": stamp])
            expect(
                labels.status == 0 && labels.out.contains("false")
                    && SpeakerLabels.result(in: entry.folder)?.names[1] == "José Ortiz",
                "app-routed speakers preserves a named voice")
            let cleared = command([
                "command": "voices", "action": "name", "recording": stamp, "voice": "José Ortiz", "value": "",
            ])
            expect(
                cleared.status == 0 && SpeakerLabels.result(in: entry.folder)?.names[1] == nil,
                "app route clears a voice name")
            let added = command(["command": "people", "action": "add", "value": "Ana", "context": "lab mate"])
            expect(added.status == 0 && model.peopleList.contains("Ana"), "app route adds people")
            let renamed = command([
                "command": "people", "action": "rename", "value": "Ana", "new": "Nora Quinn", "merge": "1",
            ])
            expect(renamed.status == 0 && !model.peopleList.contains("Ana"), "app route renames people")
            model.undoRename()
            expect(model.peopleList.contains("Ana"), "the app can Undo its CLI-requested rename")
            let removed = command(["command": "people", "action": "remove", "value": "Ana"])
            expect(removed.status == 0 && !model.peopleList.contains("Ana"), "app route removes people")
            let locked = command(["command": "keep", "recording": stamp, "value": "on"])
            expect(
                locked.status == 0
                    && model.allEntries.first(where: { RecordingLibrary.stamp(of: $0.folder) == stamp })?.keepAudio
                        == true,
                "app route refreshes keep state")
            let refused = command(["command": "remove-audio", "recording": stamp])
            expect(refused.status == 1 && refused.out.contains("kept"), "app route respects kept audio")
            let unlocked = command(["command": "keep", "recording": stamp, "value": "off"])
            expect(
                unlocked.status == 2 && RecordingLibrary.entry(at: entry.folder)?.keepAudio == true,
                "app route cannot unlock audio")
            model.setKeep(entry, false)  // represents the user's Free up space action
            if let held = FolderLock(folder: entry.folder) {
                let busy = command(["command": "remove-audio", "recording": stamp])
                expect(
                    busy.status == 1 && busy.out.contains("busy") && entry.hasAudio,
                    "app route respects the folder lock")
                held.release()
            } else {
                expect(false, "the CLI fixture can be locked")
            }
            let savedTrash = Settings.store.object(forKey: "fixtureTrash")
            let badTrash = base.appendingPathComponent("trash-is-a-file")
            try? Data("fixture".utf8).write(to: badTrash)
            Settings.store.set(badTrash.path, forKey: "fixtureTrash")
            var trashFailure: Refusal?
            model.handle(["command": "remove-audio", "recording": stamp]) { refusal, _, _ in trashFailure = refusal }
            expect(
                trashFailure?.code == "write_failed" && trashFailure?.retryable == false
                    && trashFailure?.suggestion != nil && entry.hasAudio,
                "a failed Trash move gives its cause and does not promise a blind retry")
            if let savedTrash {
                Settings.store.set(savedTrash, forKey: "fixtureTrash")
            } else {
                Settings.store.removeObject(forKey: "fixtureTrash")
            }
            let audio = command(["command": "remove-audio", "recording": stamp])
            expect(audio.status == 0 && !entry.hasAudio, "app route moves audio to the Trash")
            let noAudio = command(["command": "remove-audio", "recording": stamp])
            expect(noAudio.status == 0 && noAudio.out.contains("false"), "app route audio removal is idempotent")
            model.undoRemoveAudio()
            expect(entry.hasAudio, "the app can Undo CLI-requested audio removal")
            check("cli-saved-recording")
        } else {
            expect(false, "app-routed import refreshes the list")
        }

        let victim = model.recent[2]
        model.trash(victim)
        check("trashed")
        expect(!model.recent.contains { $0.folder == victim.folder }, "trashed recording left the list")
        model.undoTrash()
        check("undone")
        expect(model.recent.contains { $0.folder == victim.folder }, "undo put it back")

        importRecordings(model: model, panel: panel, base: base, out: outURL, expect: expect, settle: settle)

        panel.close()
        settle(0.3)
        panel.show()
        check("reopened")

        if record {
            let began = Date()
            // A busy main thread delays the start of a recording; the model
            // loading beside it must never cause one.
            let beats = Beats()
            let beat = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated { beats.times.append(Date().timeIntervalSince(began)) }
            }
            model.start()
            settle(3)
            // Screenshots are the test's own main-thread work; leave them out.
            var shots: [ClosedRange<Double>] = []
            func timedCheck(_ name: String) {
                let from = Date().timeIntervalSince(began)
                check(name)
                shots.append(from...Date().timeIntervalSince(began))
            }
            timedCheck("recording")
            expect(model.isRecording, "recording started")
            if model.transcription.download == .ready {
                expect(model.transcription.liveRunning, "transcribing while recording")
            }
            expect(floating.window.isVisible, "floating controls show")
            let pausedAt = Date()
            model.togglePause()
            settle(2)
            timedCheck("paused")
            model.togglePause()
            let pausedFor = Date().timeIntervalSince(pausedAt)
            settle(2)
            // Named while recording, from the panel or the floating window.
            model.liveTitle = "Beta launch plan"
            let pill = floating.window.frame
            model.showsFloatingTranscript = true
            timedCheck("recording-transcript")
            expect(
                floating.window.frame.width == FloatingTranscriptView.width
                    && floating.window.frame.height == FloatingTranscriptView.height,
                "floating transcript opens (\(floating.window.frame.size))")
            expect(floating.window.frame.minX == pill.minX, "it opens from the pill's left edge")
            expect(floating.window.sharingType == .readOnly, "capturable only while testing")
            model.showsFloatingTranscript = false
            timedCheck("recording-pill")
            expect(floating.window.frame == pill, "closing puts the pill back where it was")
            let wall = Date().timeIntervalSince(began)
            beat.invalidate()
            let stalls = zip(beats.times, beats.times.dropFirst()).filter { gap in
                gap.1 - gap.0 > 0.25 && !shots.contains { $0.overlaps(gap.0...gap.1) }
            }
            expect(
                stalls.isEmpty,
                "main thread never stalls while recording \(stalls.map { String(format: "%.1fs at %.1fs", $1 - $0, $0) })"
            )
            model.stop()
            check("saving")
            for _ in 0..<40 where model.card?.finishing == true { settle(0.25) }
            check("saved")
            if model.transcription.download == .ready {
                for _ in 0..<120 where model.card?.entry.transcript != .done { settle(0.25) }
                check("saved-transcribed")
                let transcript = model.card?.entry.transcriptFile
                expect(model.card?.entry.transcript == .done, "transcript written after stop")
                expect(
                    transcript.map { FileManager.default.fileExists(atPath: $0.path) } == true,
                    "transcript.md beside the audio")
                expect(
                    model.card?.entry.clipboardText.contains("\ntranscript: ") == true, "Copy path names the transcript"
                )
                // The speaker model, for real, inside the app.
                model.labelSpeakers()
                // A count tapped while voices are being found is the one used.
                if let card = model.card {
                    var people = card.entry.people
                    people.count = 2
                    model.setPeople(people)
                }
                for _ in 0..<240 where model.card.flatMap({ model.speakers.work(on: $0.entry) }) != nil { settle(0.25) }
                check("saved-speakers")
                expect(
                    model.card.flatMap { model.speakers.result(for: $0.entry) } != nil,
                    "speakers labeled on the recording just made")
                expect(
                    model.card.flatMap { model.speakers.result(for: $0.entry) }?.estimated == false,
                    "the count tapped while finding voices was used")
            }
            expect(!floating.window.isVisible, "floating controls hide after stop")
            expect(model.card?.entry.title == "Beta launch plan", "the name typed while recording is kept")
            expect(
                model.card?.entry.folder.lastPathComponent.hasSuffix(" Beta launch plan") == true,
                "the folder is named after it")
            if let saved = model.card?.entry, let meta = MetaFile.read(saved.folder) {
                let duration = meta["duration_seconds"] as? Double ?? 0
                let paused = meta["paused_seconds"] as? Double ?? 0
                print("  duration \(duration)s, paused \(paused)s")
                expect(abs(paused - pausedFor) < 0.3, "paused time recorded (\(paused)s of \(pausedFor)s)")
                // The file starts at the first audio, a little after the click.
                let expected = wall - pausedFor
                expect(
                    duration > expected - 1 && duration <= expected + 0.2,
                    "paused time left out of the audio (\(duration)s, expected about \(expected)s)")
                expect(
                    FileManager.default.fileExists(atPath: saved.audio.path), "audio.m4a exists")
            } else {
                expect(false, "saved recording has meta.json")
            }
            panel.close()
            settle(0.3)
            panel.show()
            check("reopened-after-recording")
            expect(model.card == nil, "reopening shows the list, not the old card")

            // Mac audio only, stopped while paused.
            model.toggleMicrophone()
            model.start()
            settle(2)
            check("recording-mac-only")
            model.togglePause()
            settle(0.5)
            model.stop()
            for _ in 0..<40 where model.card?.finishing != false { settle(0.25) }
            if let saved = model.card?.entry, let meta = MetaFile.read(saved.folder) {
                expect(
                    meta["sources"] as? [String] == ["computer audio"],
                    "only Mac audio recorded (\(meta["sources"] ?? "none"))")
                expect(saved.duration > 1, "stopping while paused keeps the audio (\(saved.duration)s)")
            } else {
                expect(false, "Mac-only recording saved")
            }
            model.toggleMicrophone()
            model.closeCard()
            check("after-mac-only")
        }

        allRecordings(model: model, panel: panel, check: check, expect: expect, settle: settle)

        let moved = base.appendingPathComponent("moved")
        let count = model.allEntries.count
        model.changeRoot(to: moved, moving: true)
        for _ in 0..<20 where model.root != moved { settle(0.2) }
        check("moved-folder")
        expect(model.allEntries.count == count, "all \(count) recordings moved")

        panel.close()
        for (key, value) in saved {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        try? FileManager.default.removeItem(at: base)
        print(failures.isEmpty ? "PASS \(step) steps" : "FAILED\n" + failures.joined(separator: "\n"))
        exit(failures.isEmpty ? 0 : 1)
    }

    /// With its shadow, as it sits on screen: the panel's corners must be
    /// round, not a square of window behind them (a shadow taken from the
    /// window's rectangle showed white corners).
    private static func roundedOnScreen(_ window: NSWindow, file: URL, expect: (Bool, String) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-l\(window.windowNumber)", file.path]
        try? process.run()
        process.waitUntilExit()
        guard let data = try? Data(contentsOf: file), let image = NSBitmapImageRep(data: data) else {
            return expect(false, "the panel can be captured with its shadow")
        }
        // The opaque body's bounds. Just inside its corner, outside the
        // rounding, the shadow must fall as it does along an edge; a shadow
        // cut from the window's rectangle leaves that spot see-through.
        func alpha(_ x: Int, _ y: Int) -> CGFloat { image.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
        let middleX = image.pixelsWide / 2
        let middleY = image.pixelsHigh / 2
        let rows = (0..<image.pixelsHigh).filter { alpha(middleX, $0) > 0.99 }
        let columns = (0..<image.pixelsWide).filter { alpha($0, middleY) > 0.99 }
        guard let top = rows.first, let left = columns.first, left > 2 else {
            return expect(false, "the panel body is found in its shadow capture")
        }
        let edge = alpha(left - 2, middleY)
        let corner = alpha(left + 2, top + 2)
        expect(
            corner > edge / 10,
            String(format: "the shadow is round at the corners (corner %.2f, edge %.2f)", corner, edge))
    }

    /// Import: a mono phone memo, the same file again, and a text file are
    /// dropped; only the memo comes in, as 48 kHz stereo named after itself,
    /// and dropping it once more marks it already in TapeUp.
    /// A sine tone, mono at 44.1 kHz: a file that imports, and differs by pitch.
    private static func writeTone(hertz: Double, seconds: Int, to url: URL) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44_100 * seconds)),
            let file = try? AVAudioFile(forWriting: url, settings: format.settings)
        else { return }
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData?[0][index] = 0.3 * Float(sin(Double(index) * 2 * .pi * hertz / 44_100))
        }
        try? file.write(from: buffer)
    }

    private static func importRecordings(
        model: AppModel, panel: PanelController, base: URL, out: URL, expect: (Bool, String) -> Void,
        settle: (Double) -> Void
    ) {
        let files = base.appendingPathComponent("to-import")
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let memo = files.appendingPathComponent("Interview with Mei.wav")
        writeTone(hertz: 330, seconds: 3, to: memo)
        let twin = files.appendingPathComponent("Interview with Mei copy.wav")
        try? FileManager.default.copyItem(at: memo, to: twin)
        try? "notes".write(to: files.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let window = ImportWindow(model: model)
        let imports = window.imports
        func shot(_ name: String) {
            settle(0.6)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l\(window.window.windowNumber)", out.appendingPathComponent(name).path]
            try? process.run()
            process.waitUntilExit()
        }
        func waitWhile(_ busy: () -> Bool) {
            let deadline = Date().addingTimeInterval(20)
            while busy() && Date() < deadline { settle(0.1) }
        }
        window.show()
        shot("import-empty.png")
        expect(
            window.window.firstResponder === window.window,
            "nothing is focused when the window opens (\(String(describing: window.window.firstResponder)))")
        window.show(adding: [files])
        waitWhile { imports.items.count < 2 || imports.reading }
        expect(imports.items.count == 2, "a dropped folder lists its two audio files, not the text file")
        expect(imports.ready.count == 1, "the copy of the same file is marked a duplicate")
        expect(imports.items.last?.state == .duplicate, "the second, identical file is the duplicate")
        if let first = imports.items.first {
            imports.rename(first, to: "  Mei, first interview ")
            expect(imports.items.first?.shownName == "Mei, first interview", "a file is renamed before import")
        }
        shot("import-list.png")
        imports.transcribe = false
        shot("import-no-transcript.png")
        imports.start()
        waitWhile { imports.importing }
        expect(imports.copiedCount == 1, "one recording imported")
        // Of two identical files, the first listed comes in.
        let entry = model.allEntries.first { $0.title == "Mei, first interview" }
        expect(entry != nil, "it is in the list, with the name given")
        expect(
            entry?.folder.lastPathComponent.hasSuffix(" Mei, first interview") == true,
            "its folder carries the name")
        if let entry, let audio = try? AVAudioFile(forReading: entry.audio) {
            expect(
                audio.fileFormat.sampleRate == 48_000 && audio.fileFormat.channelCount == 2,
                "its audio is 48 kHz stereo (\(audio.fileFormat.sampleRate), \(audio.fileFormat.channelCount))")
        } else {
            expect(false, "its audio can be read")
        }
        expect(FileManager.default.fileExists(atPath: memo.path), "the original is left where it was")
        if let copied = imports.items.first(where: { $0.state == .copied }) {
            expect(imports.stage(of: copied) == .imported, "with no transcript asked for, the row says imported")
            imports.rename(copied, to: "Mei, first talk")
            expect(
                copied.stamp.flatMap(model.importedEntry)?.title == "Mei, first talk",
                "a row can be renamed after import")
            // One click with the panel closed: it opens on the recording,
            // not on the list.
            panel.close()
            settle(0.3)
            imports.open(copied)
            settle(0.3)
            expect(
                panel.isVisible && model.card?.entry.title == "Mei, first talk",
                "one click opens the panel on that recording")
            model.closeCard()
        }
        shot("import-done.png")
        window.window.close()
        window.show(adding: [memo])
        waitWhile { imports.items.isEmpty || imports.reading }
        expect(imports.items.first?.state == .duplicate, "importing it again is marked already in TapeUp")
        shot("import-again.png")

        // More while one comes in, and more after: each joins or starts its own import.
        let tones = [440, 550, 660].map { hertz in
            let url = files.appendingPathComponent("Talk at \(hertz).wav")
            writeTone(hertz: Double(hertz), seconds: 2, to: url)
            return url
        }
        imports.transcribe = false
        imports.add([tones[0]])
        waitWhile { imports.reading }
        imports.start()
        imports.add([tones[1]])
        waitWhile { imports.importing }
        expect(imports.copiedCount == 2, "a file added during an import joins it (\(imports.copiedCount) in)")
        imports.add([tones[2]])
        waitWhile { imports.reading }
        expect(imports.ready.count == 1, "a file added after an import waits for Import again")
        imports.start()
        expect(imports.earlier.count == 2, "the new import counts only its own files")
        waitWhile { imports.importing }
        expect(imports.copiedCount == 3, "the second import brings it in")
        shot("import-more.png")
        // A file that needs encoding says so while it does.
        let long = files.appendingPathComponent("Long talk.wav")
        writeTone(hertz: 770, seconds: 600, to: long)
        imports.add([long])
        waitWhile { imports.reading }
        expect(imports.ready.first?.candidate?.needsEncoding == true, "a mono WAV needs encoding")
        imports.start()
        waitWhile { imports.importing && imports.items.last?.copied == 0 }
        shot("import-encoding.png")
        waitWhile { imports.importing }
        window.window.close()
        // Gone again, without going through the user's Trash.
        let stamps =
            imports.items.compactMap(\.stamp) + [entry.map { RecordingLibrary.stamp(of: $0.folder) }].compactMap { $0 }
        for stamp in Set(stamps) {
            if let folder = model.importedEntry(stamp)?.folder { try? FileManager.default.removeItem(at: folder) }
        }
        model.reload()
    }

    /// Clicks the control the views named `name` on the panel, with the
    /// mouse events a person's click sends, at its middle.
    private static func click(_ name: String, in panel: PanelController) -> Bool {
        guard let frame = ClickTargets.frame(name), let content = panel.window.contentView else { return false }
        // SwiftUI's frames run down from the top; the window's run up.
        let point = NSPoint(x: frame.midX, y: content.bounds.height - frame.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0)
            else { return false }
            panel.window.sendEvent(event)
            // SwiftUI sees the press before the release, as with a hand.
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        return true
    }

    /// All recordings: more recordings than Recent shows bring Show all,
    /// which opens the page; a person's chip narrows it, a word said in one
    /// transcript finds that recording, a card opened from it comes back to
    /// it, and Back returns to Recent at the height it had.
    private static func allRecordings(
        model: AppModel, panel: PanelController, check: (String) -> Void, expect: (Bool, String) -> Void,
        settle: (Double) -> Void
    ) {
        let library = RecordingLibrary(root: model.root)
        var said: URL?
        for day in 0..<4 {
            let started = Date().addingTimeInterval(-Double(40 + day) * 86_400)
            guard let folder = try? library.newFolder(at: started) else { continue }
            let meta: [String: Any] = [
                "status": "recorded", "audio": "audio.m4a", "duration_seconds": 600.0,
                "started": ISO8601DateFormatter().string(from: started),
            ]
            try? JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("meta.json"))
            // An empty audio file: the rows mark only recordings without one.
            FileManager.default.createFile(atPath: folder.appendingPathComponent("audio.m4a").path, contents: Data())
            try? RecordingLibrary.save(people: .init(count: 2, names: ["Nora Quinn"]), in: folder)
            if day == 1 {
                let lines = [TranscriptLine(start: 0, end: 5, text: "The zebra crossing study starts in March.")]
                try? TranscriptDocument.save(lines: lines, failures: 0, pieces: 1, model: .large, in: folder)
                said = folder
            }
        }
        model.reload()
        let recentHeight = panel.window.frame.height
        check("recent-show-all")
        expect(model.allEntries.count > model.recent.count, "more recordings than Recent shows")
        expect(click("Show all", in: panel), "Show all is on Recent and clicks")
        check("all-recordings")
        expect(model.showingAllRecordings, "Show all opens All recordings")
        let pageHeight = panel.window.frame.height
        expect(
            model.allEntries.contains { $0.people.names.contains("Nora Quinn") }
                && click("Nora Quinn", in: panel),
            "the chip for someone met four times clicks")
        check("all-recordings-chip")
        expect(model.recordingsFilter.people == ["Nora Quinn"], "the chip narrows the list to them")
        expect(abs(panel.window.frame.height - pageHeight) <= 1, "narrowing keeps the page's height")
        if let field = textField(placeholder: "Titles, names, transcripts", in: panel.window.contentView) {
            panel.window.makeFirstResponder(field)
            settle(0.2)
            field.currentEditor()?.insertText("zebra")
            settle(0.2)
            expect(
                model.recordingsFilter.query == "zebra", "typing reaches the search (\(model.recordingsFilter.query))")
        } else {
            expect(false, "the search field is on the page")
        }
        func shown() -> [RecordingEntry] {
            model.allEntries.filter {
                model.recordingsFilter.matches($0, transcript: model.transcriptIndex.text(for: $0))
            }
        }
        for _ in 0..<40 where model.transcriptIndex.loading || shown().count != 1 { settle(0.1) }
        check("all-recordings-search")
        expect(
            shown().map { RecordingLibrary.stamp(of: $0.folder) } == said.map { [RecordingLibrary.stamp(of: $0)] },
            "a word said in one transcript finds that recording (\(shown().count) shown)")
        model.recordingsFilter.query = "no such words anywhere"
        check("all-recordings-nothing")
        expect(abs(panel.window.frame.height - pageHeight) <= 1, "nothing found keeps the page's height")
        model.recordingsFilter.query = "zebra"
        panel.window.makeFirstResponder(nil)
        settle(0.3)
        if let found = shown().first {
            let stamp = RecordingLibrary.stamp(of: found.folder)
            expect(click("row " + stamp, in: panel), "the row found clicks")
            check("all-recordings-card")
            expect(model.card.map { RecordingLibrary.stamp(of: $0.entry.folder) } == stamp, "and opens its card")
            if let entry = model.card?.entry {
                expect(model.canRemoveAudio(entry), "a transcribed recording offers Remove audio")
                expect(click("Remove audio", in: panel), "Remove audio is beside the trash and clicks")
                check("card-audio-removed")
                let after = model.card?.entry
                expect(
                    after?.hasAudio == false && after?.transcript == .done && model.removedAudio != nil
                        && FileManager.default.fileExists(atPath: entry.transcriptFile.path),
                    "the audio went to the Trash and the transcript stayed")
                expect(after.map { !model.canRemoveAudio($0) } ?? false, "and the button is gone")
                model.undoRemoveAudio()
                check("card-audio-restored")
                expect(model.card?.entry.hasAudio == true && model.removedAudio == nil, "Undo put the audio back")
                // Removed again, then opened later: the card says so, and Undo is gone.
                // A title may have renamed the folder meanwhile: use the card's entry.
                if let current = model.card?.entry { model.removeAudio(current) }
                // Back's own click is tested below; here only the reopening matters.
                model.closeCard()
                settle(0.3)
                if let reopened = model.allEntries.first(where: { RecordingLibrary.stamp(of: $0.folder) == stamp }) {
                    model.open(reopened)
                }
                settle(0.3)
                check("card-transcript-only")
                expect(
                    model.card?.entry.hasAudio == false && model.removedAudio == nil,
                    "a recording without audio opens as transcript only")
            }
            expect(click("Back", in: panel), "the card's Back clicks")
            check("all-recordings-card-back")
            expect(model.card == nil && model.showingAllRecordings, "a card opened from the page goes back to it")
            expect(model.recordingsFilter.query == "zebra", "with the search kept")
            expect(abs(panel.window.frame.height - pageHeight) <= 1, "at the page's height")
        }
        // No transcript, then the one action: every recording shown joins the queue.
        model.recordingsFilter = RecordingFilter()
        settle(0.2)
        expect(click("No transcript", in: panel), "the No transcript chip clicks")
        check("all-recordings-no-transcript")
        let missing = shown()
        expect(
            !missing.isEmpty && missing.allSatisfy { $0.transcript != .done },
            "it keeps recordings without a transcript")
        let asked = missing.filter { !model.transcription.isWorking(on: $0) }
        expect(click("Transcribe all", in: panel), "Transcribe all is there and clicks")
        settle(0.2)
        // Recordings with no audio fail at once, so taken up means queued,
        // being made, or already tried.
        func takenUp(_ entry: RecordingEntry) -> Bool {
            let now = model.allEntries.first {
                RecordingLibrary.stamp(of: $0.folder) == RecordingLibrary.stamp(of: entry.folder)
            }
            return model.transcription.isWorking(on: entry) || (now.map { $0.transcript != .none } ?? false)
        }
        expect(!asked.isEmpty && asked.allSatisfy(takenUp), "every one of them is taken up (\(asked.count))")
        check("all-recordings-transcribing")
        expect(abs(panel.window.frame.height - pageHeight) <= 1, "the action keeps the page's height")
        // The seeded recordings have no audio: each fails in turn, and the
        // queue is empty again before anything else moves the folders.
        let stamps = Set(asked.map { RecordingLibrary.stamp(of: $0.folder) })
        for _ in 0..<480 where !model.transcription.working.isDisjoint(with: stamps) { settle(0.25) }
        expect(model.transcription.working.isDisjoint(with: stamps), "the queue finishes")
        expect(click("Back", in: panel), "Back is on the page and clicks")
        check("all-recordings-back")
        expect(!model.showingAllRecordings, "Back returns to Recent")
        expect(abs(panel.window.frame.height - recentHeight) <= 1, "at the height it had")

        // Free up space: a recording locked on its row stays in place and is
        // left out; the rest that are ready lose their audio after one
        // confirming click, and Undo puts it back.
        let withAudio = model.spaceCandidates
        expect(!withAudio.isEmpty, "some recordings still hold audio (\(withAudio.count))")
        let keep = withAudio.first(where: { model.spaceGroup($0) == .ready }) ?? withAudio.first
        model.openFreeUpSpace()
        settle(1.0)
        check("free-up-space")
        if let keep {
            let stamp = RecordingLibrary.stamp(of: keep.folder)
            expect(click("keep " + stamp, in: panel), "the row's lock clicks")
            settle(0.3)
            check("free-up-space-locked")
            let locked = model.library.folder(withStamp: stamp).flatMap(RecordingLibrary.entry(at:))
            expect(
                locked?.keepAudio == true,
                "and keeps the recording's audio (\(model.problem ?? "no problem"))")
            expect(
                model.spaceCandidates.contains { RecordingLibrary.stamp(of: $0.folder) == stamp },
                "the locked row stays on the page, under Locked")
        }
        let spaceHeight = panel.window.frame.height
        let kept = model.spaceCandidates.filter(\.keepAudio)
        let ready = model.spaceCandidates.filter {
            !$0.keepAudio && model.spaceGroup($0) == .ready && model.canRemoveAudio($0)
        }
        expect(kept.count == 1, "the kept recording is counted apart (\(kept.count))")
        expect(!ready.isEmpty, "a labeled recording is ready (\(ready.count))")
        expect(click("Remove audio from ready", in: panel), "the footer action clicks")
        settle(0.2)
        check("free-up-space-confirm")
        expect(abs(panel.window.frame.height - spaceHeight) <= 1, "confirming keeps the page's height")
        expect(click("Confirm remove audio", in: panel), "Remove audio confirms")
        settle(0.3)
        check("free-up-space-removed")
        let gone = ready.allSatisfy { !$0.hasAudio && FileManager.default.fileExists(atPath: $0.transcriptFile.path) }
        expect(gone, "the ready ones lost their audio and kept their transcripts")
        expect(kept.allSatisfy(\.hasAudio), "the kept one still has its audio")
        expect(model.freedAudio?.count == ready.count, "Undo is offered for all of them")
        model.undoFreeAudio()
        settle(0.2)
        expect(ready.allSatisfy(\.hasAudio), "Undo put every file back")
        for entry in kept { model.setKeep(entry, false) }
        expect(click("Back", in: panel), "Free up space's Back clicks")
        expect(!model.showingFreeUpSpace, "and returns to Recent")
    }

    /// The panel content's own height, measured apart from the window.
    private static func naturalHeight(model: AppModel) -> CGFloat {
        let real = PanelView.laidOutHeight
        defer { PanelView.laidOutHeight = real }
        let host = NSHostingView(
            rootView: PanelView(model: model, close: {}, resized: { _ in }).environment(\.measuringPanel, true))
        return host.fittingSize.height
    }
}

/// When the main thread was free, for the stall check while recording.
@MainActor private final class Beats {
    var times: [Double] = []
}

/// Where `TapeUp uitest` clicks: named controls' frames in the panel,
/// kept only while the test runs.
@MainActor
enum ClickTargets {
    static var recording = false
    /// Each control on screen by its name, one entry per copy of it shown.
    private static var shown: [String: [UUID: CGRect]] = [:]

    static func set(_ name: String, _ id: UUID, _ frame: CGRect?) { shown[name, default: [:]][id] = frame }

    static func frame(_ name: String) -> CGRect? { shown[name]?.values.first }
}

extension EnvironmentValues {
    /// True in a copy of the panel laid out only to measure it, whose
    /// controls are not the ones on screen.
    @Entry var measuringPanel = false
}

extension View {
    /// Names this control for `TapeUp uitest` to click; nothing otherwise.
    @ViewBuilder
    func clickTarget(_ name: String) -> some View {
        if ClickTargets.recording { modifier(ClickTarget(name: name)) } else { self }
    }
}

private struct ClickTarget: ViewModifier {
    let name: String
    @Environment(\.measuringPanel) private var measuring
    @State private var id = UUID()

    func body(content: Content) -> some View {
        if measuring {
            content
        } else {
            content
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    ClickTargets.set(name, id, $0)
                }
                // Another page's control of the same name may already be showing.
                .onDisappear { ClickTargets.set(name, id, nil) }
        }
    }
}
