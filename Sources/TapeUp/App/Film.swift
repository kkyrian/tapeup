import AppKit
import ScreenCaptureKit
import SwiftUI
import TapeUpCore

/// `TapeUp film --out <dir> [--only <name,…>]`: the README's journeys, each
/// recorded as a movie of the real panel on a made-up desktop, light and
/// dark. A drawn pointer moves and clicks; the panel's own animations play.
/// `scripts/shots.sh` turns the movies into GIFs.
@MainActor
enum Film {
    static func run(out: String, only: [String]) -> Never {
        // In a home of its own, so the settings, the folder and the paths
        // the panel shows are the film's (~/TapeUp), never the user's.
        guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil else { exit(rerunInOwnHome()) }
        let outURL = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        Task { @MainActor in
            for journey in Journey.all where only.isEmpty || only.contains(journey.name) {
                for dark in [false, true] {
                    let file = outURL.appendingPathComponent("\(journey.name)-\(dark ? "dark" : "light").mov")
                    // A capture now and then fails to start; a second take does.
                    var attempt = 0
                    while true {
                        attempt += 1
                        do {
                            try await film(journey, dark: dark, to: file)
                            print(file.path)
                            break
                        } catch {
                            FileHandle.standardError.write(Data("\(journey.name): \(error)\n".utf8))
                            if attempt == 3 {
                                failed = true
                                break
                            }
                        }
                    }
                }
            }
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        exit(failed ? 1 : 0)
    }

    private static var done = false
    private static var failed = false

    private static func rerunInOwnHome() -> Int32 {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "tapeup-film-home-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = Array(CommandLine.arguments.dropFirst())
        var environment = ProcessInfo.processInfo.environment
        environment["CFFIXED_USER_HOME"] = home.path
        process.environment = environment
        do { try process.run() } catch { return 1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// One take: a fresh made-up library, the stage on screen, the movie.
    private static func film(_ journey: Journey, dark: Bool, to file: URL) async throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("TapeUp")
        // The take clears its library: only ever the one in its own home.
        guard NSHomeDirectory().contains("tapeup-film-home-") else { throw CocoaError(.fileWriteNoPermission) }
        try? FileManager.default.removeItem(at: root)
        let take = Take(root: root, dark: dark, size: journey.size)
        defer { take.window.orderOut(nil) }
        journey.setUp(take)
        take.show()
        try await Task.sleep(for: .milliseconds(600))
        // Without screen-recording access, the stage draws its own frames.
        if ProcessInfo.processInfo.environment["TAPEUP_FILM_FRAMES"] != nil {
            let frames = file.deletingPathExtension()
            try? FileManager.default.removeItem(at: frames)
            try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
            // Each frame is filed under the time it was drawn, and a frame that
            // came late repeats the one before, as a screen recorder would.
            let start = Date()
            let writer = DispatchQueue(label: "film.frames")
            var next = 0
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in
                MainActor.assumeIsolated {
                    // Twice the points, as a Retina screen would record it.
                    let size = take.host.bounds.size
                    guard
                        let bitmap = NSBitmapImageRep(
                            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
                    else { return }
                    bitmap.size = size
                    take.host.cacheDisplay(in: take.host.bounds, to: bitmap)
                    let index = max(next, Int(Date().timeIntervalSince(start) * 30))
                    let first = next
                    next = index + 1
                    let image = bitmap
                    writer.async {
                        guard let png = image.representation(using: .png, properties: [:]) else { return }
                        for each in first...index {
                            try? png.write(to: frames.appendingPathComponent(String(format: "%05d.png", each)))
                        }
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            try await Task.sleep(for: .milliseconds(400))
            await journey.script(take)
            try await Task.sleep(for: .milliseconds(200))
            timer.invalidate()
            writer.sync {}
            return
        }
        let recording = try await Recording.start(window: take.window, to: file)
        try await Task.sleep(for: .milliseconds(400))
        await journey.script(take)
        try await Task.sleep(for: .milliseconds(200))
        try await recording.stop()
    }
}

// MARK: Recording the window

/// The stage window alone, sixty frames a second, no system pointer: other
/// windows over it and the user's own mouse never get into the movie.
@MainActor
private final class Recording: NSObject, SCRecordingOutputDelegate {
    private let stream: SCStream
    private var finished: CheckedContinuation<Void, Error>?
    private var didFinish = false
    private var failure: Error?

    private init(stream: SCStream) { self.stream = stream }

    static func start(window: NSWindow, to file: URL) async throws -> Recording {
        try? FileManager.default.removeItem(at: file)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCStreamConfiguration()
        let scale = window.backingScaleFactor
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = false
        config.shouldBeOpaque = true
        config.ignoreShadowsSingleWindow = true
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let recording = Recording(stream: stream)
        let output = SCRecordingOutputConfiguration()
        output.outputURL = file
        output.outputFileType = .mov
        output.videoCodecType = .hevc
        try stream.addRecordingOutput(SCRecordingOutput(configuration: output, delegate: recording))
        try await stream.startCapture()
        return recording
    }

    func stop() async throws {
        try await stream.stopCapture()
        if didFinish {
            if let failure { throw failure }
            return
        }
        try await withCheckedThrowingContinuation { finished = $0 }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.end(nil) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.end(error) }
    }

    private func end(_ error: Error?) {
        didFinish = true
        failure = error
        if let finished {
            self.finished = nil
            if let error { finished.resume(throwing: error) } else { finished.resume() }
        }
    }
}

// MARK: The stage

/// A video call, drawn plainly: four people in tiles.
struct CallWindow: View {
    let dark: Bool
    static let size = CGSize(width: 560, height: 360)
    private let people = [("Priya", 0.58), ("José", 0.08), ("Ana", 0.83), ("Sam", 0.33)]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(0..<3) { _ in Circle().fill(Color.secondary.opacity(0.35)).frame(width: 10, height: 10) }
                Spacer()
                Text("Beta launch").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Color.clear.frame(width: 42, height: 10)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(people, id: \.0) { name, hue in
                    ZStack(alignment: .bottomLeading) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hue: hue, saturation: dark ? 0.35 : 0.22, brightness: dark ? 0.32 : 0.9))
                        Circle()
                            .fill(Color(hue: hue, saturation: 0.45, brightness: dark ? 0.55 : 0.7))
                            .frame(width: 54, height: 54)
                            .overlay(Text(String(name.prefix(1))).font(.system(size: 22, weight: .semibold)))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Text(name).font(.system(size: 11, weight: .medium)).padding(8)
                    }
                    .frame(height: 150)
                }
            }
            .padding(8)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(dark ? 0.4 : 0.1), radius: 14, y: 6)
    }
}

/// What the stage shows besides the panel: the pointer, the menu-bar item,
/// a drawn menu, hover help and a terminal.
@MainActor @Observable
final class Director {
    var cursor = CGPoint(x: 330, y: 220)
    var pressing = false
    var itemPressed = false
    var panelOpen = false
    var panelHeight: CGFloat = 0
    var menu: DrawnMenu?
    var terminal: [String]?
    /// The terminal's input line while it is being typed.
    var typing: String?
    /// Hover help under the pointer, as the app's own shows it.
    var help: String?
    /// The Import window, open on the stage, and its height as laid out.
    var importing: Imports?
    var importHeight: CGFloat = 0
    /// A Finder window of files to drag, which of them are selected, and
    /// the names being dragged under the pointer.
    var finder: [String]?
    var selected = false
    /// The floating controls over a drawn call, for the live-transcript journey.
    var floating = false
    var dragging: [String]?

    struct DrawnMenu {
        var items: [String]
        var origin: CGPoint
        var highlighted: Int?
    }
}

/// A take: the made-up library, the model, the window and what moves in it.
@MainActor
final class Take {
    let model = AppModel()
    let director = Director()
    let window: NSPanel
    let host: NSHostingView<Stage>
    let dark: Bool
    let size: CGSize
    let root: URL
    var lanes = Shots.Lanes()
    private var ticker: Timer?
    /// Files on the made-up desktop, for the import journey.
    var files: [URL] = []
    /// The newest recording, moved aside while it is being "recorded".
    private var hidden: (folder: URL, aside: URL)?

    /// Where the panel's top-left corner sits on the stage.
    var panelOrigin: CGPoint { CGPoint(x: size.width - Stage.inset - PanelView.width - 18, y: Stage.inset + 26 + 6) }
    /// Where the Finder window and the Import window sit on the stage.
    static let finderOrigin = CGPoint(x: 30, y: 120)
    static func importOrigin(_ size: CGSize) -> CGPoint {
        CGPoint(x: size.width - Stage.inset - ImportView.width - 22, y: Stage.inset + 26 + 34)
    }
    /// A point in the Import window, from its top-left corner.
    func inImport(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let origin = Self.importOrigin(size)
        return CGPoint(x: origin.x + x, y: origin.y + y)
    }
    /// The Import window's bottom button: Import, then Done.
    var importButton: CGPoint { inImport(ImportView.width / 2, director.importHeight - 32) }
    /// A row in the Finder window.
    func finderRow(_ index: Int) -> CGPoint {
        CGPoint(x: Self.finderOrigin.x + 80, y: Self.finderOrigin.y + 52 + CGFloat(index) * 24)
    }

    /// Where the drawn call and the floating controls sit on the stage.
    static let callOrigin = CGPoint(x: 40, y: 70)
    static let floatingOrigin = CGPoint(x: 300, y: 50)
    /// A button in the floating controls' top row, counted from the right:
    /// 0 is Stop, 1 Pause, 2 the transcript.
    func floatingButton(_ fromRight: Int) -> CGPoint {
        if model.showsFloatingTranscript {
            // The open window's row: 26-point buttons, 2 apart, 12 from the edge.
            return CGPoint(
                x: Self.floatingOrigin.x + FloatingTranscriptView.width - 12 - 13 - CGFloat(fromRight) * 28,
                y: Self.floatingOrigin.y + FloatingTranscriptView.header / 2)
        }
        return CGPoint(
            x: Self.floatingOrigin.x + FloatingControlsView.width - 4 - 11 - CGFloat(fromRight) * 23,
            y: Self.floatingOrigin.y + FloatingControlsView.height / 2)
    }

    /// The menu-bar item's centre.
    var item: CGPoint { CGPoint(x: size.width - Stage.inset - 174, y: Stage.inset + 13) }

    init(root: URL, dark: Bool, size: CGSize) {
        self.root = root
        // Films find controls by name, as the UI test does.
        ClickTargets.recording = true
        self.dark = dark
        self.size = size
        Shots.seed(root)
        // Three days of recordings keep the panel short enough for a picture.
        let library = RecordingLibrary(root: root)
        if let oldest = library.entries().last { try? FileManager.default.removeItem(at: oldest.folder) }
        model.root = root
        model.transcription.stage(download: .ready)
        model.agents.stage(states: [.claude: .signedIn, .codex: .signedIn], chosen: nil)
        model.stage(phase: .idle, microphone: "AirPods Pro", output: "MacBook Pro Speakers")
        let screen = NSScreen.screens.first { $0.backingScaleFactor >= 2 } ?? NSScreen.screens[0]
        let frame = NSRect(
            x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 40 - size.height, width: size.width,
            height: size.height)
        window = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.hasShadow = false
        window.isOpaque = true
        window.ignoresMouseEvents = true
        window.becomesKeyOnlyIfNeeded = true
        host = NSHostingView(rootView: Stage(model: model, director: director, dark: dark, size: size))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
    }

    func show() {
        window.orderFrontRegardless()
        // Behind the user's windows: the recording sees it anyway.
        window.orderBack(nil)
    }

    // MARK: Moving

    func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    /// Glides the pointer to a point on the stage, easing in and out.
    func move(to point: CGPoint, _ seconds: Double = 0.7) async {
        withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: seconds)) { director.cursor = point }
        await pause(seconds)
    }

    /// A point in the panel's own coordinates, on the stage.
    func at(_ point: CGPoint) -> CGPoint { CGPoint(x: panelOrigin.x + point.x, y: panelOrigin.y + point.y) }

    /// Glides to the middle of a named control (see `clickTarget`).
    /// `at` places the pointer along it, 0 at the left edge and 1 at the
    /// right, so it can rest clear of the label.
    func move(toTarget name: String, at x: CGFloat = 0.5, _ seconds: Double = 0.7) async {
        guard let frame = ClickTargets.frame(name) else { return print("  no control named \(name)") }
        await move(to: CGPoint(x: frame.minX + frame.width * x, y: frame.midY), seconds)
    }

    /// Glides to a point in the panel's own coordinates.
    func move(toPanel point: CGPoint, _ seconds: Double = 0.7) async { await move(to: at(point), seconds) }

    /// A press and release, then the action as the button would run it.
    func click(_ action: () -> Void = {}) async {
        withAnimation(.easeOut(duration: 0.08)) { director.pressing = true }
        await pause(0.12)
        action()
        withAnimation(.easeOut(duration: 0.12)) { director.pressing = false }
        await pause(0.1)
    }

    /// Clicks a named control with the mouse events a person's click sends,
    /// as the UI test does, for a control whose effect lives in its view.
    func click(target name: String) async {
        guard let frame = ClickTargets.frame(name) else { return print("  no control named \(name)") }
        // SwiftUI's frames run down from the top; the window's run up.
        let point = NSPoint(x: frame.midX, y: host.bounds.height - frame.midY)
        func send(_ type: NSEvent.EventType) {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0)
            else { return }
            window.sendEvent(event)
        }
        withAnimation(.easeOut(duration: 0.08)) { director.pressing = true }
        send(.leftMouseDown)
        await pause(0.12)
        send(.leftMouseUp)
        withAnimation(.easeOut(duration: 0.12)) { director.pressing = false }
        await pause(0.1)
    }

    /// Clicks the menu-bar item: it darkens, and the panel opens.
    func openPanel() async {
        await move(to: item, 0.65)
        withAnimation(.easeOut(duration: 0.06)) {
            director.pressing = true
            director.itemPressed = true
        }
        await pause(0.1)
        model.reload()
        withAnimation(.easeOut(duration: 0.12)) {
            director.panelOpen = true
            director.pressing = false
        }
        await pause(0.25)
    }

    /// Clicks a menu's button, then picks an item from the menu as drawn
    /// under it, kept on the stage as macOS keeps menus on the screen.
    func pick(_ item: String, from button: CGPoint, items: [String], then action: () -> Void) async {
        await move(to: button, 0.7)
        // Below the button, or above it when the screen ends first.
        let height = items.reduce(CGFloat(10)) { $0 + ($1 == "-" ? 9 : 22) }
        let below = button.y + 14
        let origin = CGPoint(
            x: min(button.x - 12, size.width - Stage.inset - DrawnMenuView.width - 6),
            y: below + height > size.height - Stage.inset - 6 ? button.y - 14 - height : below)
        await click { director.menu = .init(items: items, origin: origin) }
        await pause(0.4)
        guard let index = items.firstIndex(of: item) else { return }
        let rows = items.prefix(index).reduce(CGFloat(5)) { $0 + ($1 == "-" ? 9 : 22) }
        await move(to: CGPoint(x: origin.x + 56, y: origin.y + rows + 11), 0.5)
        director.menu?.highlighted = index
        await pause(0.3)
        await click {
            director.menu = nil
            action()
        }
    }

    /// The ··· menu at the top of Recent.
    func pickFromMore(_ item: String, then action: () -> Void) async {
        await pick(
            item, from: at(Spot.more),
            items: ["Import…", "People…", "Free Up Space…", "Settings…", "-", "Check for Updates…", "Quit TapeUp ⌘Q"],
            then: action)
    }

    /// Types one character at a time into the field with this placeholder,
    /// or, with none, into the field already being typed in.
    func type(_ text: String, into placeholder: String? = nil, perCharacter: Double = 0.07) async {
        if let placeholder {
            guard let field = Self.textField(placeholder: placeholder, in: host) else {
                FileHandle.standardError.write(Data("film: no field \(placeholder)\n".utf8))
                return
            }
            window.makeKey()
            window.makeFirstResponder(field)
            await pause(0.15)
        }
        guard let editor = window.firstResponder as? NSTextView else {
            FileHandle.standardError.write(Data("film: nothing to type in\n".utf8))
            return
        }
        for character in text {
            editor.insertText(String(character), replacementRange: editor.selectedRange())
            await pause(perCharacter * Double.random(in: 0.7...1.3))
        }
    }

    /// Ends typing: the panel gives up the keyboard.
    func resignKeyboard() {
        window.makeFirstResponder(nil)
        window.resignKey()
    }

    // MARK: Recording, as staged

    /// The launch call is not in the list until it stops.
    func hideNewest() {
        guard let entry = model.recent.first(where: { $0.title == nil }) else { return }
        let aside = root.deletingLastPathComponent().appendingPathComponent("aside")
        guard (try? FileManager.default.moveItem(at: entry.folder, to: aside)) != nil else { return }
        hidden = (entry.folder, aside)
        model.reload()
    }

    /// Paused: the clock and the levels hold still.
    var paused = false

    /// Runs the clock, the levels and the live words as a recording would.
    func startRecording(from elapsed: TimeInterval, words: @escaping (TimeInterval) -> [String]) {
        var elapsed = elapsed
        var last = Date()
        let began = Date().addingTimeInterval(-elapsed)
        let step: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let now = Date()
            if !paused {
                elapsed += now.timeIntervalSince(last)
                lanes.advance()
            }
            last = now
            model.transcription.stage(download: .ready, live: true, latest: words(elapsed))
            model.stage(
                phase: .recording(started: began), elapsed: elapsed, microphone: "AirPods Pro",
                output: "MacBook Pro Speakers", levels: paused ? nil : lanes.levels, paused: paused)
        }
        step()
        ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { _ in
            MainActor.assumeIsolated { step() }
        }
        RunLoop.main.add(ticker!, forMode: .common)
    }

    /// As `startRecording`, with the transcript's lines and their times.
    func startRecording(from elapsed: TimeInterval, heard: @escaping (TimeInterval) -> [TranscriptLine]) {
        var elapsed = elapsed
        var last = Date()
        let began = Date().addingTimeInterval(-elapsed)
        let step: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let now = Date()
            if !paused {
                elapsed += now.timeIntervalSince(last)
                lanes.advance()
            }
            last = now
            let lines = heard(elapsed)
            if lines != model.transcription.heard {
                model.transcription.stage(download: .ready, live: true, heard: lines)
            }
            model.stage(
                phase: .recording(started: began), elapsed: elapsed, microphone: "AirPods Pro",
                output: "MacBook Pro Speakers", levels: paused ? nil : lanes.levels, paused: paused)
        }
        step()
        ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { _ in
            MainActor.assumeIsolated { step() }
        }
        RunLoop.main.add(ticker!, forMode: .common)
    }

    /// The live transcript's text view, to select in it as a drag would.
    var transcriptText: NSTextView? {
        func find(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        return find(host)
    }

    /// Stops the staged recording and shows its card, saving, then saved.
    func stopRecording(title: String?) async {
        ticker?.invalidate()
        ticker = nil
        let duration = model.elapsed
        model.transcription.stage(download: .ready)
        model.stage(phase: .idle, microphone: "AirPods Pro", output: "MacBook Pro Speakers")
        if let hidden {
            try? FileManager.default.moveItem(at: hidden.aside, to: hidden.folder)
            self.hidden = nil
        }
        model.reload()
        guard let found = model.recent.first(where: { $0.title == nil }) else { return }
        // As long as it ran, with nobody named yet.
        let meta = found.folder.appendingPathComponent("meta.json")
        if var fields = (try? Data(contentsOf: meta)).flatMap({ try? JSONSerialization.jsonObject(with: $0) })
            as? [String: Any]
        {
            fields["duration_seconds"] = duration.rounded()
            try? JSONSerialization.data(withJSONObject: fields).write(to: meta)
        }
        try? RecordingLibrary.save(people: .init(), in: found.folder)
        model.reload()
        guard let entry = RecordingLibrary.entry(at: found.folder) else { return }
        var finishing = entry
        finishing.transcript = .pending
        model.card = .init(entry: finishing, finishing: true, justRecorded: true)
        await pause(0.9)
        model.card = .init(entry: entry, finishing: false, justRecorded: true)
        guard let title else { return }
        await pause(1.2)
        if let folder = try? RecordingLibrary.save(title: title, in: entry.folder),
            let saved = RecordingLibrary.entry(at: folder)
        {
            withAnimation(.easeOut(duration: 0.2)) { model.card?.entry = saved }
            model.reload()
        }
    }

    static func textField(placeholder: String, in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
        for subview in view.subviews {
            if let found = textField(placeholder: placeholder, in: subview) { return found }
        }
        return nil
    }
}

/// The made-up desktop: a screen with a menu bar, the panel under its item,
/// a drawn menu, hover help, a terminal and the pointer, on the page GitHub shows.
struct Stage: View {
    static let inset: CGFloat = 12
    let model: AppModel
    @Bindable var director: Director
    let dark: Bool
    let size: CGSize

    private var status: Shots.StatusLook {
        if case .recording = model.phase { return .recording(Format.duration(model.elapsed)) }
        return .idle
    }

    private var panelX: CGFloat { size.width - Self.inset - PanelView.width - 18 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Shots.Palette.page(dark)
            ZStack(alignment: .topLeading) {
                Shots.Palette.desktop(dark)
                if let lines = director.terminal {
                    Shots.Terminal(
                        text: lines.joined(separator: "\n"), typing: director.typing, compact: true, width: 740,
                        height: size.height - Self.inset * 2 - 26 - 12
                    )
                    .padding(.leading, 6)
                    .padding(.top, 26 + 6)
                    .transition(.opacity)
                }
                if let files = director.finder {
                    FinderWindow(files: files, selected: director.selected, dark: dark)
                        .offset(x: Take.finderOrigin.x - Self.inset, y: Take.finderOrigin.y - Self.inset)
                }
                if director.floating {
                    CallWindow(dark: dark)
                        .offset(x: Take.callOrigin.x - Self.inset, y: Take.callOrigin.y - Self.inset)
                    floatingControls
                        .offset(x: Take.floatingOrigin.x - Self.inset, y: Take.floatingOrigin.y - Self.inset)
                }
                if let imports = director.importing {
                    ImportWindowDrawn(imports: imports, dark: dark) { director.importHeight = $0 }
                        .offset(
                            x: Take.importOrigin(size).x - Self.inset, y: Take.importOrigin(size).y - Self.inset
                        )
                        .transition(.opacity)
                }
                Shots.MenuBar(dark: dark, status: status, wide: false, pressed: director.itemPressed)
                    .frame(width: size.width - Self.inset * 2, height: 26)
                if director.panelOpen {
                    panel
                        .offset(x: panelX - Self.inset, y: 26 + 6)
                        .transition(.opacity)
                }
                if let menu = director.menu {
                    DrawnMenuView(menu: menu, dark: dark)
                        .offset(x: menu.origin.x - Self.inset, y: menu.origin.y - Self.inset)
                        .transition(.opacity.animation(.easeOut(duration: 0.1)))
                }
                if let help = director.help {
                    // Where HoverHelp puts it: just left of the pointer, under
                    // it, kept on the stage as it is kept on the screen.
                    let x = min(director.cursor.x - 4, size.width - Self.inset - DrawnHelp.size(help).width - 4)
                    DrawnHelp(text: help, dark: dark)
                        .offset(x: x - Self.inset, y: director.cursor.y - Self.inset + 24)
                        .transition(.opacity.animation(.easeOut(duration: 0.1)))
                }
                if let names = director.dragging {
                    DragGhost(names: names, dark: dark)
                        .offset(x: director.cursor.x - Self.inset - 14, y: director.cursor.y - Self.inset - 10)
                }
                pointer.offset(x: director.cursor.x - Self.inset, y: director.cursor.y - Self.inset)
            }
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Shots.Palette.hairline(dark), lineWidth: 0.5)
            )
            .padding(Self.inset)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    private var panel: some View {
        PanelView(
            model: model, close: {},
            resized: { height in
                if director.panelHeight == 0 {
                    director.panelHeight = height
                } else {
                    // The window's own motion: a fifth of a second, easing out.
                    withAnimation(.timingCurve(0.33, 1, 0.68, 1, duration: 0.2)) { director.panelHeight = height }
                }
            }
        )
        .frame(width: PanelView.width, height: max(director.panelHeight, 1), alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(dark ? 0.45 : 0.12), radius: 16, y: 8)
        .shadow(color: .black.opacity(dark ? 0.3 : 0.06), radius: 2, y: 1)
    }

    /// As the real floating window draws it: the pill, or the card when open.
    private var floatingControls: some View {
        let open = model.showsFloatingTranscript && model.transcription.enabled
        let size = FloatingControls.size(open: open)
        let shape = RoundedRectangle(
            cornerRadius: open ? 12 : FloatingControlsView.height / 2, style: open ? .continuous : .circular)
        return FloatingControlsView(model: model, stop: {}, drag: { _, _ in })
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(.regularMaterial, in: shape)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(dark ? 0.45 : 0.14), radius: 14, y: 6)
            .animation(.timingCurve(0.2, 0.9, 0.3, 1, duration: FloatingControls.motion), value: open)
    }

    private var pointer: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(dark ? Color.white.opacity(0.22) : Color.black.opacity(0.14))
                .frame(width: 26, height: 26)
                .offset(x: -13, y: -13)
                .scaleEffect(director.pressing ? 1 : 0.3, anchor: .topLeading)
                .opacity(director.pressing ? 1 : 0)
            Shots.Arrow().fill(Color.black).overlay(Shots.Arrow().stroke(Color.white, lineWidth: 1.2))
                .frame(width: 13, height: 20)
                .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                .scaleEffect(director.pressing ? 0.9 : 1, anchor: .topLeading)
        }
        .frame(width: 1, height: 1, alignment: .topLeading)
        // Clicks sent to a control land on it, not on the pointer drawn over it.
        .allowsHitTesting(false)
    }
}

/// The real Import window's content in a drawn window frame: a title bar
/// with only Close, as the app's own.
private struct ImportWindowDrawn: View {
    let imports: Imports
    let dark: Bool
    let measured: (CGFloat) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Import").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                HStack {
                    Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 12, height: 12)
                    Spacer()
                }
                .padding(.leading, 9)
            }
            .frame(height: 28)
            ImportView(imports: imports, choose: {})
        }
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(dark ? 0.45 : 0.14), radius: 18, y: 10)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            measured($0)
        }
    }
}

/// A Finder window of old recordings, drawn.
private struct FinderWindow: View {
    let files: [String]
    let selected: Bool
    let dark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(Color.primary.opacity(0.16)).frame(width: 11, height: 11)
                }
                Text("Old recordings").font(.system(size: 12, weight: .semibold)).padding(.leading, 10)
            }
            .padding(.horizontal, 11)
            .frame(height: 36)
            ForEach(Array(files.enumerated()), id: \.offset) { _, name in
                HStack(spacing: 7) {
                    Image(systemName: "waveform").font(.system(size: 11)).frame(width: 16)
                    Text(name).font(.system(size: 12)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(selected ? Color.accentColor : .clear, in: .rect(cornerRadius: 5))
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 0)
        }
        .frame(width: 230, height: 190, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(dark ? 0.35 : 0.1), radius: 12, y: 6)
    }
}

/// Files being dragged: their icons stacked, with the count.
private struct DragGhost: View {
    let names: [String]
    let dark: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ForEach(Array(names.prefix(3).enumerated()), id: \.offset) { index, _ in
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(Image(systemName: "waveform").font(.system(size: 14)).foregroundStyle(.secondary))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
                    )
                    .frame(width: 30, height: 36)
                    .offset(x: CGFloat(index) * 4, y: CGFloat(index) * 3)
            }
            Text("\(names.count)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 18, minHeight: 18)
                .background(Color.red, in: .capsule)
                .offset(x: 14, y: -8)
        }
        .opacity(0.9)
        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
    }
}

/// A macOS menu, drawn: the ··· menu cannot open for real in a recording.
struct DrawnMenuView: View {
    static let width: CGFloat = 184
    let menu: Director.DrawnMenu
    let dark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(menu.items.enumerated()), id: \.offset) { index, item in
                if item == "-" {
                    Divider().padding(.horizontal, 10).frame(height: 9)
                } else {
                    HStack {
                        Text(item.replacingOccurrences(of: " ⌘Q", with: ""))
                        Spacer(minLength: 24)
                        if item.hasSuffix("⌘Q") { Text("⌘Q").foregroundStyle(highlighted(index) ? .white : .secondary) }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(highlighted(index) ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(
                        highlighted(index) ? Color.accentColor : .clear, in: .rect(cornerRadius: 4, style: .continuous)
                    )
                    .padding(.horizontal, 5)
                }
            }
        }
        .padding(.vertical, 5)
        .frame(width: Self.width)
        .background(
            dark ? Color(white: 0.2) : Color(white: 0.97), in: .rect(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(dark ? Color.white.opacity(0.16) : Color.black.opacity(0.1), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(dark ? 0.5 : 0.18), radius: 12, y: 6)
    }

    private func highlighted(_ index: Int) -> Bool { menu.highlighted == index }
}

/// The app's hover help, drawn: its own window never gets into the movie.
/// Sized as HoverHelp sizes it, wrapping past 320 points.
private struct DrawnHelp: View {
    let text: String
    let dark: Bool

    static func size(_ text: String) -> CGSize {
        let bounds = (text as NSString).boundingRect(
            with: NSSize(width: 320, height: 1000), options: [.usesLineFragmentOrigin],
            attributes: [.font: NSFont.systemFont(ofSize: 11)])
        return CGSize(width: ceil(bounds.width) + 16, height: ceil(bounds.height) + 8)
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(width: Self.size(text).width, height: Self.size(text).height)
            .background(dark ? Color(white: 0.2) : Color(white: 0.97), in: .rect(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
            .shadow(color: .black.opacity(dark ? 0.4 : 0.15), radius: 4, y: 2)
    }
}
