import AppKit
import MinimalADCore

/// Always-on-top pinned screenshot window.
/// Drag to move, scroll wheel to zoom around cursor (0.2x–5x), double-click or Esc to close,
/// ⌘C / ⌘S or right-click menu to copy/save.
final class PinnedImagePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PinnedImageWindowController: NSObject, NSWindowDelegate {
    private let panel: PinnedImagePanel
    private let image: CGImage
    private let langProvider: () -> AppLanguage
    private let saveDirectoryProvider: () -> URL
    var onClosed: (() -> Void)?

    init(
        image: CGImage,
        screenRect: NSRect,
        langProvider: @escaping () -> AppLanguage,
        saveDirectoryProvider: @escaping () -> URL = { SaveFolderResolver.desktopURL }
    ) {
        self.image = image
        self.langProvider = langProvider
        self.saveDirectoryProvider = saveDirectoryProvider

        let p = PinnedImagePanel(
            contentRect: screenRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = false
        self.panel = p

        super.init()
        p.delegate = self

        let view = PinnedImageView(
            image: image,
            initialSize: screenRect.size,
            langProvider: langProvider
        )
        view.onClose = { [weak self] in self?.close() }
        view.onCopy = { [weak self] in
            guard let self else { return }
            ScreenshotOutput.copyImage(self.image)
        }
        view.onSave = { [weak self] in
            guard let self else { return }
            ScreenshotOutput.saveImage(self.image, lang: self.langProvider(), directoryURL: self.saveDirectoryProvider())
        }
        p.contentView = view
    }

    func show() {
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        onClosed?()
    }
}

private final class PinnedImageView: NSView {
    private let image: CGImage
    private let baseSize: NSSize
    private let langProvider: () -> AppLanguage
    private var zoom: CGFloat = 1.0
    private var dragStartScreen: NSPoint?
    private var dragStartOrigin: NSPoint?

    var onClose: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?

    init(image: CGImage, initialSize: NSSize, langProvider: @escaping () -> AppLanguage) {
        self.image = image
        self.baseSize = initialSize
        self.langProvider = langProvider
        super.init(frame: NSRect(origin: .zero, size: initialSize))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)

        ctx.setStrokeColor(NSColor(srgbRed: 0x1A/255, green: 0x82/255, blue: 1.0, alpha: 1.0).cgColor)
        ctx.setLineWidth(2)
        ctx.stroke(bounds.insetBy(dx: 0.5, dy: 0.5))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            onClose?()
            return
        }
        dragStartScreen = NSEvent.mouseLocation
        dragStartOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartScreen, let origin = dragStartOrigin, let win = window else { return }
        let cur = NSEvent.mouseLocation
        win.setFrameOrigin(NSPoint(x: origin.x + (cur.x - start.x), y: origin.y + (cur.y - start.y)))
    }

    override func mouseUp(with event: NSEvent) {
        dragStartScreen = nil
        dragStartOrigin = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard let win = window else { return }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }

        let oldZoom = zoom
        let factor: CGFloat = delta > 0 ? 1.08 : (1.0 / 1.08)
        zoom = min(max(zoom * factor, 0.2), 5.0)
        guard zoom != oldZoom else { return }

        let ratio = zoom / oldZoom
        let mouseScreen = NSEvent.mouseLocation
        let oldFrame = win.frame
        let anchorX = mouseScreen.x - oldFrame.minX
        let anchorY = mouseScreen.y - oldFrame.minY

        let newW = baseSize.width * zoom
        let newH = baseSize.height * zoom
        let newX = mouseScreen.x - anchorX * ratio
        let newY = mouseScreen.y - anchorY * ratio
        win.setFrame(NSRect(x: newX, y: newY, width: newW, height: newH), display: true)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onClose?()
            return
        }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                onCopy?()
                return
            case "s":
                onSave?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let lang = langProvider()
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: L10n.text("ShotCopy", lang: lang), action: #selector(menuCopy), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: L10n.text("ShotSave", lang: lang), action: #selector(menuSave), keyEquivalent: "")
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: L10n.text("ShotClose", lang: lang), action: #selector(menuClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func menuCopy() { onCopy?() }
    @objc private func menuSave() { onSave?() }
    @objc private func menuClose() { onClose?() }
}
