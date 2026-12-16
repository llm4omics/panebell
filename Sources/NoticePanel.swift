import AppKit

/// The window, including its title bar and controls, always fits the usable screen.
/// Only the selectable document grows when a notice has a long title or body.
final class NoticePanel: NSObject, NSWindowDelegate {
    enum Choice { case read, batch, open, later }
    private let panel: NSPanel
    private let scroll = NSScrollView()
    private let line = NSBox()
    private let text = NSTextView()
    private let read = NSButton()
    private let batch = NSButton()
    private let later = NSButton()
    private let open = NSButton()
    private var choice = Choice.later
    private var adjusting = false

    private static var currentScreen: NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
    }

    init(title: String, detail: String, destination: String?,
         readTitle: String = "知道了", laterTitle: String? = "稍后再看",
         batchTitle: String? = nil, area: NSRect? = nil) {
        let visible = area ?? Self.currentScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let width = min(628, max(1, visible.width - 32))
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 220),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.title = "PaneBell"
        let content = panel.contentView!
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.lineBreakMode = .byWordWrapping
        let document = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: 16), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ])
        if !detail.isEmpty {
            document.append(NSAttributedString(string: "\n\n" + detail, attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style
            ]))
        }
        scroll.frame = NSRect(x: 8, y: 62, width: width - 16, height: 150)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        content.addSubview(scroll)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.textContainerInset = NSSize(width: 10, height: 12)
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.frame = NSRect(origin: .zero, size: scroll.contentSize)
        text.autoresizingMask = [.width]
        text.textContainer?.containerSize = NSSize(width: text.frame.width - 20, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.textStorage?.setAttributedString(document)
        scroll.documentView = text
        line.boxType = .separator
        content.addSubview(line)
        func add(_ button: NSButton, _ label: String, _ key: String) {
            button.bezelStyle = .rounded
            button.title = label
            button.target = self
            button.action = #selector(selectButton(_:))
            button.keyEquivalent = key
            content.addSubview(button)
        }
        add(read, readTitle, "\r")
        if let laterTitle { add(later, laterTitle, "\u{1b}") }
        if let destination { add(open, destination, "") }
        if let batchTitle { add(batch, batchTitle, "") }
        let titleBar = panel.frame.height - content.frame.height
        let body = documentHeight()
        let maxHeight = min(700, max(170, visible.height * 0.76))
        let height = min(maxHeight, max(224, body + 84 + titleBar))
        panel.setFrame(NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                              width: width, height: height).integral, display: false)
        fit(visible)
        layout()
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        panel.initialFirstResponder = text
        panel.delegate = self
    }

    private func documentHeight() -> CGFloat {
        guard let manager = text.layoutManager, let container = text.textContainer else { return 0 }
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).height) + 2 * text.textContainerInset.height + 4
    }

    private func layout() {
        guard let content = panel.contentView else { return }
        let width = content.bounds.width
        let gap: CGFloat = 8
        let n: CGFloat = open.superview == nil ? 2 : 3
        let available = width - 24 - gap * (n - 1)
        let batchWidth = batch.superview == nil ? 0 : ceil(batch.fittingSize.width) + 8
        let stacked = batchWidth > 0 && available < 108 * n + gap + batchWidth
        let extra: CGFloat = stacked ? 36 : 0
        let reserved = stacked || batchWidth == 0 ? 0 : gap + batchWidth
        let w = min(115, (available - reserved) / n)
        read.frame = NSRect(x: width - 12 - w, y: 11, width: w, height: 34)
        later.frame = NSRect(x: 12, y: 11, width: w, height: 34)
        open.frame = NSRect(x: read.frame.minX - gap - w, y: 11, width: w, height: 34)
        batch.frame = NSRect(x: stacked ? 12 : later.frame.maxX + gap, y: 11 + extra,
                             width: min(batchWidth, width - 24), height: 34)
        line.frame = NSRect(x: 0, y: 57 + extra, width: width, height: 1)
        scroll.frame = NSRect(x: 8, y: 62 + extra, width: width - 16, height: content.bounds.height - 70 - extra)
        scroll.tile()
        text.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, documentHeight())))
    }

    private func fit(_ visible: NSRect) {
        guard !adjusting else { return }
        adjusting = true
        defer { adjusting = false }
        let safe = visible.insetBy(dx: 12, dy: 12)
        var frame = panel.frame
        frame.size.width = min(frame.width, safe.width)
        frame.size.height = min(frame.height, safe.height)
        frame.origin.x = max(safe.minX, min(frame.minX, safe.maxX - frame.width))
        frame.origin.y = max(safe.minY, min(frame.minY, safe.maxY - frame.height))
        panel.minSize = NSSize(width: min(364, safe.width), height: min(195, safe.height))
        panel.maxSize = safe.size
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    @objc private func refit() {
        if let visible = (panel.screen ?? Self.currentScreen)?.visibleFrame { fit(visible) }
    }

    func windowDidChangeScreen(_ notification: Notification) { refit() }
    func windowDidEndLiveResize(_ notification: Notification) { refit() }
    func windowDidResize(_ notification: Notification) { layout() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.stopModal()
        return false
    }

    @objc private func selectButton(_ sender: NSButton) {
        choice = sender === read ? .read : sender === batch ? .batch : sender === open ? .open : .later
        NSApp.stopModal()
    }

    func run() -> Choice {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refit), name: NSApplication.didChangeScreenParametersNotification,
                           object: nil)
        defer {
            center.removeObserver(self)
            panel.orderOut(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.runModal(for: panel)
        return choice
    }

    static func selfTest(interactive: Bool = false) -> Bool {
        _ = NSApplication.shared
        let body = String(repeating: "Paper Planes · 已完成第十步 🛩\n", count: 480)
            + String(repeating: "path", count: 750) + "\nEnd."
        func check(_ view: NoticePanel, _ area: NSRect) -> Bool {
            let bounds = view.panel.contentView!.bounds
            let buttons = [view.later, view.batch, view.open, view.read].filter { $0.superview != nil }
            guard area.contains(view.panel.frame), bounds.contains(view.scroll.frame),
                  view.text.string.hasSuffix(body), view.text.frame.height > view.scroll.frame.height,
                  buttons.allSatisfy({ bounds.contains($0.frame) && $0.frame.maxY < view.scroll.frame.minY }),
                  buttons.allSatisfy({ a in !buttons.contains { b in a !== b && a.frame.intersects(b.frame) } }),
                  view.read.keyEquivalent == "\r", view.batch.keyEquivalent.isEmpty else { return false }
            let y = view.scroll.documentVisibleRect.minY
            view.text.scrollToEndOfDocument(nil)
            return view.scroll.documentVisibleRect.minY > y
        }
        for area in [NSRect(x: -1280, y: 96, width: 1280, height: 640),
                     NSRect(x: 0, y: 0, width: 400, height: 360),
                     NSRect(x: 96, y: -800, width: 720, height: 408),
                     NSRect(x: 0, y: 90, width: 2048, height: 1032)] {
            for title in [nil, "确认本窗口 256 条"] {
                let view = NoticePanel(title: String(repeating: "Paper\n", count: 80), detail: body,
                                       destination: "打开原窗口", batchTitle: title, area: area)
                guard check(view, area) else { return false }
            }
        }
        if interactive, let screen = currentScreen {
            for expected in [Choice.later, .open, .read, .batch] {
                let view = NoticePanel(title: "PaneBell · 长内容布局测试", detail: body,
                                       destination: expected == .read ? nil : "打开原窗口",
                                       batchTitle: expected == .batch ? "确认本窗口 256 条" : nil)
                var valid = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    valid = check(view, screen.visibleFrame) && view.panel.isVisible
                    let button = expected == .batch ? view.batch :
                        expected == .open ? view.open : expected == .read ? view.read : view.later
                    let frame = view.panel.convertToScreen(button.convert(button.bounds, to: nil))
                    valid = valid && screen.visibleFrame.contains(frame)
                    print("visible", screen.visibleFrame, "window", view.panel.frame, "button", frame, "valid", valid)
                    button.performClick(nil)
                }
                guard view.run() == expected, valid else { return false }
            }
        }
        print("PASS scrollable full notice, fixed controls and visible screen bounds")
        return true
    }
}
