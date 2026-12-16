// The notch teleprompter: a click-through black panel hanging from the notch (or top-centre with no
// notch). Large text, two lines at a time, auto-scrolls longer replies. Never takes focus.
import AppKit

enum TPState: Equatable { case hidden, starting, listening, hearing, thinking, doing, reply, question, error }

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class PromptView: NSView {
    var ear: CGFloat = 6
    var notchShape = true
    var topRow: CGFloat = 32
    var notchWidth: CGFloat = 200
    var levels: [CGFloat] = Array(repeating: 0, count: 5)
    var showLevels = false
    var questionBar = false
    let glyph = NSTextField(labelWithString: "")
    let status = NSTextField(labelWithString: "")
    let body = NSTextField(wrappingLabelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.font = .systemFont(ofSize: 15, weight: .semibold)
        glyph.textColor = coral
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = NSColor(white: 1, alpha: 0.55)
        status.lineBreakMode = .byTruncatingTail
        body.isSelectable = false
        body.maximumNumberOfLines = 2
        body.lineBreakMode = .byWordWrapping
        body.wantsLayer = true
        for v in [glyph, status, body] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func place() {
        let w = bounds.width
        let side = (w - notchWidth) / 2          // width of each ear beside the notch
        glyph.sizeToFit()
        glyph.frame.origin = NSPoint(x: ear + 16, y: (topRow - glyph.frame.height) / 2)
        let sx = notchShape ? w - side + 10 : glyph.frame.maxX + 10
        let sw = notchShape ? side - ear - 26 - (showLevels ? 34 : 0) : w - sx - 20 - (showLevels ? 34 : 0)
        status.frame = NSRect(x: sx, y: (topRow - 16) / 2, width: max(sw, 10), height: 16)
        body.frame = NSRect(x: ear + 20, y: topRow + 6, width: w - 2 * ear - 40, height: bounds.height - topRow - 14)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width, h = bounds.height, e = notchShape ? ear : 0, r = min(18, (h - 1) / 2)
        let p = NSBezierPath()
        if notchShape {
            p.move(to: NSPoint(x: 0, y: 0))
            p.curve(to: NSPoint(x: e, y: e), controlPoint1: NSPoint(x: e * 0.6, y: 0), controlPoint2: NSPoint(x: e, y: e * 0.4))
            p.line(to: NSPoint(x: e, y: h - r))
            p.appendArc(withCenter: NSPoint(x: e + r, y: h - r), radius: r, startAngle: 180, endAngle: 90, clockwise: true)
            p.line(to: NSPoint(x: w - e - r, y: h))
            p.appendArc(withCenter: NSPoint(x: w - e - r, y: h - r), radius: r, startAngle: 90, endAngle: 0, clockwise: true)
            p.line(to: NSPoint(x: w - e, y: e))
            p.curve(to: NSPoint(x: w, y: 0), controlPoint1: NSPoint(x: w - e, y: e * 0.4), controlPoint2: NSPoint(x: w - e * 0.6, y: 0))
            p.close()
        } else {
            p.appendRoundedRect(bounds, xRadius: 16, yRadius: 16)
        }
        NSColor.black.setFill()
        p.fill()
        if questionBar && h > topRow + 10 {
            coral.setFill()
            NSBezierPath(roundedRect: NSRect(x: e + 8, y: topRow + 10, width: 3, height: h - topRow - 22), xRadius: 1.5, yRadius: 1.5).fill()
        }
        if showLevels {
            let barW: CGFloat = 3, gap: CGFloat = 3
            var x = w - e - 16 - CGFloat(levels.count) * (barW + gap) + gap
            coral.setFill()
            for l in levels {
                let bh = max(3, min(16, 3 + l * 13))
                NSBezierPath(roundedRect: NSRect(x: x, y: topRow / 2 - bh / 2, width: barW, height: bh), xRadius: 1.5, yRadius: 1.5).fill()
                x += barW + gap
            }
        }
    }
}

final class Teleprompter {
    private(set) var state: TPState = .hidden
    private let panel: NotchPanel
    private let view = PromptView(frame: .zero)
    private var notch = NSRect.zero
    private var screenTop: CGFloat = 0
    private var hasNotch = true
    private var lines: [String] = []
    private var lineIndex = 0
    private var font = NSFont.systemFont(ofSize: 28, weight: .semibold)
    private var color = NSColor.white
    private var scrollTimer: Timer?
    private var dwellTimer: Timer?
    private var spinTimer: Timer?
    private var spin = 0
    private var flashTimer: Timer?
    var onCleared: (() -> Void)?     // reply finished showing
    static let spinner = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    init() {
        panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .none
        panel.isMovable = false
        panel.contentView = view
        measure()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.measure(); self?.layout(animated: false)
        }
    }

    // Notch geometry: the gap between the two menu-bar areas on the built-in screen.
    func measure() {
        if let s = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
           let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            hasNotch = true
            screenTop = s.frame.maxY
            notch = NSRect(x: l.maxX, y: s.frame.maxY - s.safeAreaInsets.top, width: r.minX - l.maxX, height: s.safeAreaInsets.top)
        } else {
            hasNotch = false
            let s = NSScreen.screens[0]
            let menu = s.frame.maxY - s.visibleFrame.maxY
            screenTop = s.frame.maxY - max(menu, 24) - 6
            notch = NSRect(x: s.frame.midX - 100, y: screenTop - 28, width: 200, height: 28)
        }
        view.notchShape = hasNotch
        view.topRow = hasNotch ? notch.height : 28
        view.notchWidth = hasNotch ? notch.width : 0
    }

    var width: CGFloat { hasNotch ? max(notch.width + 2 * view.ear + 300, 640) : 640 }

    // MARK: public

    func setLevel(_ rms: Float) {
        guard view.showLevels else { return }
        view.levels.removeFirst(); view.levels.append(CGFloat(min(1, rms * 18)))
        view.needsDisplay = true
    }

    func hide() {
        stopTimers()
        state = .hidden
        panel.orderOut(nil)
    }

    /// Shows a state. `text` is the big prompter text (nil = collapsed), `status` the small top-row text.
    func show(_ s: TPState, text: String? = nil, status: String? = nil) {
        stopTimers(keepSpin: s == .thinking || s == .doing)
        state = s
        view.questionBar = s == .question
        view.showLevels = s == .listening || s == .hearing
        switch s {
        case .hidden: hide(); return
        case .starting: view.glyph.stringValue = "✻"; view.status.stringValue = status ?? "Starting"
        case .listening: view.glyph.stringValue = "●"; view.status.stringValue = status ?? "Listening"
        case .hearing: view.glyph.stringValue = "●"; view.status.stringValue = status ?? "Hearing you"
        case .thinking: view.status.stringValue = status ?? "Thinking"; startSpin()
        case .doing: view.status.stringValue = status ?? "Working"; startSpin()
        case .reply: view.glyph.stringValue = "✻"; view.status.stringValue = status ?? ""
        case .question: view.glyph.stringValue = "✻"; view.status.stringValue = status ?? "Say your answer"
        case .error: view.glyph.stringValue = "●"; view.status.stringValue = status ?? ""
        }
        view.glyph.textColor = s == .error ? NSColor(srgbRed: 1, green: 0.45, blue: 0.4, alpha: 1) : coral
        view.status.textColor = s == .doing ? coral : NSColor(white: 1, alpha: 0.55)
        switch s {
        case .hearing: font = .systemFont(ofSize: 24, weight: .medium); color = NSColor(white: 1, alpha: 0.55)
        case .thinking, .doing: font = .systemFont(ofSize: 22, weight: .medium); color = NSColor(white: 1, alpha: 0.4)
        case .error: font = .systemFont(ofSize: 22, weight: .medium); color = NSColor(srgbRed: 1, green: 0.62, blue: 0.58, alpha: 1)
        default: font = .systemFont(ofSize: 28, weight: .semibold); color = .white
        }
        if var t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "\n", with: " ")
            if t.count > 400 { t = String(t.prefix(380)) + "… full reply in the log" }
            if s == .thinking || s == .doing { lines = [t]; } else { lines = splitLines(t) }
        } else {
            lines = []
        }
        lineIndex = 0
        render()
        layout(animated: true)
        if !panel.isVisible { panel.orderFrontRegardless() }
        if s == .reply || s == .error { scheduleScroll(clearAfter: true) }
        if s == .question { scheduleScroll(clearAfter: false) }
    }

    /// Small top-row status only (e.g. the current tool step), keeping the prompter text.
    func setStatus(_ s: String, doing: Bool = false) {
        view.status.stringValue = s
        view.status.textColor = doing ? coral : NSColor(white: 1, alpha: 0.55)
    }

    /// A short confirmation for fast-lane commands, then back to listening.
    func flash(_ s: String) {
        show(.listening, status: s)
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            if self?.state == .listening { self?.view.status.stringValue = "Listening" }
        }
    }

    // MARK: internals

    private func stopTimers(keepSpin: Bool = false) {
        scrollTimer?.invalidate(); dwellTimer?.invalidate(); flashTimer?.invalidate()
        if !keepSpin { spinTimer?.invalidate(); spinTimer = nil }
    }

    private func startSpin() {
        guard spinTimer == nil else { return }
        spinTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.spin += 1
            self.view.glyph.stringValue = Teleprompter.spinner[self.spin % 10]
        }
    }

    func splitLines(_ text: String) -> [String] {
        Teleprompter.split(text, font: font, width: width - 2 * view.ear - 40)
    }

    static func split(_ text: String, font: NSFont, width: CGFloat) -> [String] {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc); storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        var out: [String] = []
        let ns = text as NSString
        lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) { _, _, _, g, _ in
            let r = lm.characterRange(forGlyphRange: g, actualGlyphRange: nil)
            out.append(ns.substring(with: r).trimmingCharacters(in: .whitespaces))
        }
        return out.filter { !$0.isEmpty }
    }

    /// Seconds a reply stays after its last line appears.
    static func dwell(_ text: String) -> TimeInterval {
        let words = Double(text.split(separator: " ").count)
        return max(4, words / 2.5 + 2)
    }
    static func lineTime(_ line: String) -> TimeInterval {
        max(1.8, Double(line.split(separator: " ").count) / 2.8)
    }

    private func render() {
        let shown = lines.isEmpty ? "" : lines[lineIndex..<min(lineIndex + 2, lines.count)].joined(separator: "\n")
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = font.pointSize * 1.28; para.maximumLineHeight = font.pointSize * 1.28
        para.lineBreakMode = .byTruncatingTail
        view.body.attributedStringValue = NSAttributedString(string: shown, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para])
        view.body.isHidden = shown.isEmpty
    }

    private func scheduleScroll(clearAfter: Bool) {
        let all = lines.joined(separator: " ")
        if lines.count <= 2 || lineIndex >= lines.count - 2 {
            if clearAfter {
                dwellTimer = Timer.scheduledTimer(withTimeInterval: Teleprompter.dwell(all), repeats: false) { [weak self] _ in
                    guard let self, self.state == .reply || self.state == .error else { return }
                    self.show(.listening)
                    self.onCleared?()
                }
            }
            return
        }
        scrollTimer = Timer.scheduledTimer(withTimeInterval: Teleprompter.lineTime(lines[lineIndex]), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.lineIndex += 1
            let t = CATransition(); t.type = .push; t.subtype = .fromTop; t.duration = 0.25
            self.view.body.layer?.add(t, forKey: "scroll")
            self.render()
            self.scheduleScroll(clearAfter: clearAfter)
        }
    }

    private func layout(animated: Bool) {
        guard state != .hidden else { return }
        let e = view.ear
        let expanded = !lines.isEmpty
        var w: CGFloat, h: CGFloat
        if expanded {
            w = width
            let n = CGFloat(min(2, lines.count))
            h = view.topRow + 6 + n * font.pointSize * 1.28 + 14
        } else {
            w = hasNotch ? notch.width + 2 * e + 150 : 300
            h = view.topRow
        }
        let x = (hasNotch ? notch.midX : (NSScreen.screens.first?.frame.midX ?? 0)) - w / 2
        let frame = NSRect(x: x, y: screenTop - h, width: w, height: h)
        view.notchWidth = hasNotch ? notch.width : 0
        if animated && panel.isVisible && frame != panel.frame {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.22
                c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
        view.frame = NSRect(origin: .zero, size: frame.size)
        view.place()
    }
}
