import AppKit
import SwiftUI
import TapeUpCore

/// A small pill that floats over every window while recording: the time,
/// the transcript, Pause and Stop. Easier to find than the menu bar; drag it
/// anywhere, and it remembers where. The transcript button opens it into a
/// card with the meeting's name and every line heard so far, to read and copy
/// from during the meeting. It asks screen sharing to leave it out.
@MainActor
final class FloatingControls {
    private let model: AppModel
    private let panel: FloatingPanel
    private let background = NSVisualEffectView()
    private static let originKey = "floatingControlsOrigin"
    /// Films and tests capture the window; otherwise it asks screen sharing
    /// and screenshots to leave it out.
    static var capturable = false
    /// Whether the window is open into the card now.
    private var open = false

    init(model: AppModel, stop: @escaping @MainActor () -> Void) {
        self.model = model
        let size = Self.size(open: false)
        panel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: true)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isMovableByWindowBackground = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .utilityWindow
        panel.sharingType = Self.capturable ? .readOnly : .none

        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.maskImage = Self.mask(open: false)
        var drag: @MainActor (CGSize, Bool) -> Void = { _, _ in }
        let host = NSHostingView(rootView: FloatingControlsView(model: model, stop: stop, drag: { drag($0, $1) }))
        host.frame = background.bounds
        host.autoresizingMask = [.width, .height]
        background.addSubview(host)
        panel.contentView = background
        drag = { [weak self] moved, ended in self?.drag(moved: moved, ended: ended) }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.resizing else { return }
                Settings.store.set(NSStringFromPoint(self.pillOrigin), forKey: Self.originKey)
            }
        }
    }

    var window: NSPanel { panel }

    /// How long opening and closing take, for the window and its content alike.
    static let motion: TimeInterval = 0.26

    static func size(open: Bool) -> NSSize {
        open
            ? NSSize(width: FloatingTranscriptView.width, height: FloatingTranscriptView.height)
            : NSSize(width: FloatingControlsView.width, height: FloatingControlsView.height)
    }

    private static func mask(open: Bool) -> NSImage {
        .roundedMask(radius: open ? 12 : FloatingControlsView.height / 2, continuous: open)
    }

    /// Where the pill's own corner would be: the window's top-left, a pill's
    /// height down. Remembered, so opening and closing never move the pill.
    private var pillOrigin: NSPoint {
        NSPoint(x: panel.frame.minX, y: panel.frame.maxY - FloatingControlsView.height)
    }

    private var resizing = false
    private var motions = 0

    /// A key window keeps the keyboard after it stops taking keys; leaving the
    /// screen for a moment hands it back to the app in front.
    private func giveBackKeys() {
        guard panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        let behavior = panel.animationBehavior
        panel.animationBehavior = .none
        panel.orderOut(nil)
        panel.orderFrontRegardless()
        panel.animationBehavior = behavior
    }

    /// Where the pointer and the window were when a drag began.
    private var dragStart: (pointer: NSPoint, origin: NSPoint)?

    /// - Parameter moved: how far the pointer had gone when the drag was first
    ///   noticed, so the pill keeps the spot it was grabbed by.
    private func drag(moved: CGSize, ended: Bool) {
        let pointer = NSEvent.mouseLocation
        let start =
            dragStart ?? (NSPoint(x: pointer.x - moved.width, y: pointer.y + moved.height), panel.frame.origin)
        dragStart = ended ? nil : start
        let origin = NSPoint(
            x: start.origin.x + pointer.x - start.pointer.x, y: start.origin.y + pointer.y - start.pointer.y)
        let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) })
        panel.setFrameOrigin(clamped(NSRect(origin: origin, size: panel.frame.size), on: screen).origin)
    }

    /// Kept whole on the display it is on.
    private func clamped(_ frame: NSRect, on screen: NSScreen? = nil) -> NSRect {
        guard let screen = screen ?? panel.screen ?? NSScreen.main else { return frame }
        let visible = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        var frame = frame
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        return frame
    }

    /// Shows or hides the window, open or not, to match the model.
    func update() {
        let wanted = model.isRecording && model.showsFloatingControls
        let wantsOpen = model.showsFloatingTranscript && model.transcription.enabled
        if wanted, !panel.isVisible {
            open = wantsOpen
            panel.takesKeys = open
            background.maskImage = Self.mask(open: open)
            resizing = true
            panel.setFrame(frame(open: open, pill: origin()), display: false)
            resizing = false
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                panel.animator().alphaValue = 1
            }
        } else if wanted, open != wantsOpen {
            let pill = Settings.store.string(forKey: Self.originKey).map(NSPointFromString) ?? pillOrigin
            open = wantsOpen
            panel.takesKeys = open
            motions += 1
            let motion = motions
            // The card's corners while it grows or shrinks; the pill's once closed.
            if open { background.maskImage = Self.mask(open: true) }
            resizing = true
            let opening = open
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.motion
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(frame(open: opening, pill: pill), display: true)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    // A later toggle owns the frame until its own motion ends.
                    guard let self, self.motions == motion else { return }
                    self.resizing = false
                    if !self.open {
                        self.background.maskImage = Self.mask(open: false)
                        self.giveBackKeys()
                    }
                    self.panel.invalidateShadow()
                }
            }
        } else if !wanted, panel.isVisible {
            panel.orderOut(nil)
            HoverHelp.shared.hide()
        }
    }

    /// Opens downward from the pill; near the bottom of the screen the card
    /// moves up to stay whole, and closing puts the pill back where it was.
    private func frame(open: Bool, pill: NSPoint) -> NSRect {
        let size = Self.size(open: open)
        let top = pill.y + FloatingControlsView.height
        let frame = NSRect(x: pill.x, y: top - size.height, width: size.width, height: size.height)
        return open ? clamped(frame) : frame
    }

    /// The remembered place if it is still on a screen, otherwise centered
    /// just under the menu bar, where the eye already goes.
    private func origin() -> NSPoint {
        let size = Self.size(open: false)
        if let text = Settings.store.string(forKey: Self.originKey) {
            let saved = NSPointFromString(text)
            let frame = NSRect(origin: saved, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(frame) }) { return saved }
        }
        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 10)
    }
}

/// While the card is open, takes the keyboard when clicked, for the name and
/// for copying, without bringing TapeUp to the front. The pill never does, so
/// pausing leaves the keyboard with the meeting.
final class FloatingPanel: NSPanel {
    var takesKeys = false
    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }
}

struct FloatingControlsView: View {
    static let height: CGFloat = 30
    /// Sized for the longest time it shows, so it never grows mid-recording.
    static let width: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        // Ten hours and up: a recording left running overnight still fits.
        let time = ceil(("00:00:00" as NSString).size(withAttributes: [.font: font]).width)
        // The dot keeps its 8-point layout width under its scale effect, and
        // SwiftUI's text can measure a little wider than AppKit's: 2 spare.
        return 10 + 8 + 5 + time + 2 + 4 + 22 + 1 + 22 + 1 + 22 + 4
    }()

    @Bindable var model: AppModel
    let stop: () -> Void
    /// Called as the pill is dragged, with how far it has gone; true when it ends.
    let drag: (CGSize, Bool) -> Void

    private var open: Bool { model.showsFloatingTranscript && model.transcription.enabled }

    var body: some View {
        // Each pinned to the top-left as the window grows or shrinks around
        // it, one fading into the other.
        ZStack(alignment: .topLeading) {
            if open {
                VStack(spacing: 0) {
                    cardHeader
                    FloatingTranscriptView(transcription: model.transcription)
                }
                .frame(width: FloatingTranscriptView.width, height: FloatingTranscriptView.height, alignment: .top)
                .transition(Self.arriving)
            } else {
                pill
                    .frame(width: Self.width, height: Self.height)
                    .transition(Self.arriving)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .focusEffectDisabled()
    }

    /// The one leaving fades fast; the one arriving waits for it, so the
    /// two rows are never seen on top of each other.
    private static let arriving = AnyTransition.asymmetric(
        insertion: .opacity.animation(
            .easeOut(duration: FloatingControls.motion * 0.6).delay(FloatingControls.motion * 0.25)),
        removal: .opacity.animation(.easeOut(duration: FloatingControls.motion * 0.3)))

    private var pill: some View {
        HStack(spacing: 0) {
            RecordingDot(active: !model.paused)
                .scaleEffect(0.875)
                .padding(.leading, 10)
                .padding(.trailing, 5)
            time
            Spacer(minLength: 4)
            transcriptButton(size: 22)
                .padding(.trailing, 1)
            IconButton(
                symbol: model.paused ? "play.fill" : "pause.fill", help: model.paused ? "Resume" : "Pause", size: 22,
                action: model.togglePause)
            IconButton(symbol: "stop.fill", help: "Stop and save", size: 22, tinted: true, action: stop)
                .padding(.leading, 1)
                .padding(.trailing, 4)
        }
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .modifier(DragsWindow(drag: drag))
    }

    /// Open: the time, the meeting's name to type, and the same three buttons.
    private var cardHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                RecordingDot(active: !model.paused)
                time
            }
            MeetingNameField(model: model, size: 13, height: 28)
            HStack(spacing: 2) {
                transcriptButton(size: 26)
                IconButton(
                    symbol: model.paused ? "play.fill" : "pause.fill", help: model.paused ? "Resume" : "Pause",
                    size: 26, action: model.togglePause)
                IconButton(symbol: "stop.fill", help: "Stop and save", size: 26, tinted: true, action: stop)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: FloatingTranscriptView.header)
        .modifier(DragsWindow(drag: drag))
    }

    private var time: some View {
        Text(Format.duration(model.elapsed))
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(model.paused ? .secondary : .primary)
            .lineLimit(1)
            .fixedSize()
    }

    private func transcriptButton(size: CGFloat) -> some View {
        IconButton(
            symbol: "text.quote", help: open ? "Hide the transcript" : "Show the transcript", size: size, quiet: open
        ) {
            model.showsFloatingTranscript.toggle()
        }
        .disabled(!model.transcription.enabled)
    }
}

/// Everywhere but the buttons and the name drags the floating window.
private struct DragsWindow: ViewModifier {
    let drag: (CGSize, Bool) -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag($0.translation, false) }
                    .onEnded { drag($0.translation, true) }
            )
    }
}

/// The meeting's name, typed while recording and saved with it. A filled
/// field, so it reads as a place to type before anything is in it.
struct MeetingNameField: View {
    @Bindable var model: AppModel
    var size: CGFloat = 13
    var height: CGFloat = 32
    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        TextField("Name this meeting", text: $model.liveTitle)
            .textFieldStyle(.plain)
            .font(.system(size: size, weight: model.liveTitle.isEmpty ? .regular : .semibold))
            .lineLimit(1)
            .focused($focused)
            .onSubmit { focused = false }
            .onExitCommand { focused = false }
            .padding(.horizontal, 9)
            .frame(height: height)
            .background(
                focused || hovering ? Style.fillHover : Style.fill,
                in: .rect(cornerRadius: Style.corner - 1, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Style.corner - 1, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(focused ? 0.7 : 0), lineWidth: 1)
            )
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .onTapGesture { focused = true }
            .clickTarget("Name this meeting")
    }
}

/// Every line heard so far, newest at the bottom and kept in view until
/// the reader scrolls up.
struct FloatingTranscriptView: View {
    static let width: CGFloat = 380
    static let height: CGFloat = 320
    /// The open window's top row.
    static let header: CGFloat = 46

    let transcription: Transcription
    @State private var following = true
    @State private var jump = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            if transcription.heard.isEmpty {
                Text(empty)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LiveTranscriptText(lines: transcription.heard, following: $following, jump: jump)
            }
            if !following {
                Button {
                    jump += 1
                } label: {
                    Label("Jump to latest", systemImage: "arrow.down")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Color(nsColor: .controlBackgroundColor), in: .capsule)
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
                        .contentShape(.capsule)
                }
                .buttonStyle(Pressable())
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: following)
        // Lines fade as they scroll up under the top row.
        .mask(
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10)
                Color.black
            }
        )
        .frame(width: Self.width, height: Self.height - Self.header)
    }

    private var empty: String {
        guard transcription.liveRunning else {
            return transcription.download == .ready ? "Transcribed once saved" : "Transcribed once downloaded"
        }
        return "Listening…"
    }
}

/// The lines as one selectable text, so a drag selects across lines and
/// ⌘C copies them with their times.
struct LiveTranscriptText: NSViewRepresentable {
    let lines: [TranscriptLine]
    @Binding var following: Bool
    /// Changes when Jump to latest is clicked.
    let jump: Int

    func makeCoordinator() -> Coordinator { Coordinator(following: $following) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.textContainer?.lineFragmentPadding = 4
        // The words, not the times, are what a drag usually means to take.
        text.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.attach(scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.following = $following
        context.coordinator.show(lines)
        if context.coordinator.jump != jump {
            context.coordinator.jump = jump
            context.coordinator.scrollToEnd()
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var following: Binding<Bool>
        var jump = 0
        private weak var scroll: NSScrollView?
        private var shown: [TranscriptLine] = []

        init(following: Binding<Bool>) { self.following = following }

        func attach(_ scroll: NSScrollView) {
            self.scroll = scroll
            // Removed with the coordinator.
            NotificationCenter.default.addObserver(
                self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                object: scroll.contentView)
        }

        private var atEnd: Bool {
            guard let scroll, let document = scroll.documentView else { return true }
            let visible = scroll.contentView.bounds
            return visible.maxY >= document.frame.height - 12
        }

        @objc private func scrolled() {
            let now = atEnd
            if following.wrappedValue != now { following.wrappedValue = now }
        }

        func scrollToEnd() {
            guard let text = scroll?.documentView as? NSTextView else { return }
            text.scrollToEndOfDocument(nil)
        }

        func show(_ lines: [TranscriptLine]) {
            guard lines != shown, let text = scroll?.documentView as? NSTextView,
                let storage = text.textStorage
            else { return }
            let follow = following.wrappedValue
            if lines.count > shown.count, Array(lines.prefix(shown.count)) == shown {
                // New lines only: the selection stays where it is.
                for line in lines.dropFirst(shown.count) {
                    storage.append(Self.render(line, first: storage.length == 0))
                }
            } else {
                let selection = text.selectedRanges
                storage.setAttributedString(
                    lines.enumerated().reduce(into: NSMutableAttributedString()) {
                        $0.append(Self.render($1.element, first: $1.offset == 0))
                    })
                text.selectedRanges = selection.filter { NSMaxRange($0.rangeValue) <= storage.length }
                if text.selectedRanges.isEmpty { text.setSelectedRange(NSRange(location: 0, length: 0)) }
            }
            shown = lines
            if follow { scrollToEnd() }
        }

        /// `12:34  You  What was said.`, one paragraph a line.
        static func render(_ line: TranscriptLine, first: Bool) -> NSAttributedString {
            let time = Format.duration(line.start)
            let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            // The words start in one column; an hour-long time takes a wider one.
            let gutter = max(44, ceil((time as NSString).size(withAttributes: [.font: timeFont]).width) + 12)
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacingBefore = first ? 0 : 9
            paragraph.lineSpacing = 2
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: gutter)]
            paragraph.headIndent = gutter
            let result = NSMutableAttributedString(
                string: (first ? "" : "\n") + time + "\t",
                attributes: [
                    .font: timeFont, .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: paragraph,
                    .baselineOffset: 0.5,
                ])
            if line.side == .microphone {
                result.append(
                    NSAttributedString(
                        string: "You  ",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
                        ]))
            }
            result.append(
                NSAttributedString(
                    string: line.text,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: paragraph,
                    ]))
            return result
        }
    }
}
