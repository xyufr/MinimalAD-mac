import SwiftUI
import AppKit
import MinimalADCore

@MainActor
final class ScrollResultWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    var onClosed: (() -> Void)?

    init(result: ScrollCaptureResult, store: AppStore) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = store.t("ShotScroll")
        win.isReleasedWhenClosed = false
        self.window = win
        super.init()

        win.delegate = self
        let view = ScrollResultView(
            stitcher: result.stitcher,
            noteKey: result.noteKey,
            store: store,
            onClose: { [weak self] in self?.close() }
        )
        win.contentView = NSHostingView(rootView: view)
        win.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        onClosed?()
    }
}

private struct ScrollSliceItem: Identifiable {
    let id: Int
    let firstRow: Int
    let rows: Int
}

private struct ScrollResultView: View {
    let stitcher: ScrollStitcher
    let noteKey: String?
    @ObservedObject var store: AppStore
    let onClose: () -> Void

    @State private var isSaving: Bool = false
    @State private var statusText: String = ""

    private var isPdfOnly: Bool {
        ScrollPictureHelper.isPdfOnly(stitcher)
    }

    private var slices: [ScrollSliceItem] {
        let step = ScrollPictureHelper.previewSliceRows
        var result: [ScrollSliceItem] = []
        var y = 0
        var idx = 0
        while y < stitcher.height {
            let count = min(step, stitcher.height - y)
            result.append(ScrollSliceItem(id: idx, firstRow: y, rows: count))
            y += count
            idx += 1
        }
        return result
    }

    var body: some View {
        let pal = store.palette
        let effectiveNoteKey = noteKey ?? (isPdfOnly ? "ShotScrollPdfOnly" : nil)

        VStack(spacing: 0) {
            if let key = effectiveNoteKey {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(pal.badgeWarnFg)
                    Text(store.t(key))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.badgeWarnFg)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(pal.badgeWarnBg)
            }

            // Scrollable lazy slice preview
            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                LazyVStack(spacing: 0) {
                    ForEach(slices) { slice in
                        ScrollSliceImageView(stitcher: stitcher, firstRow: slice.firstRow, rows: slice.rows)
                    }
                }
                .padding(12)
            }
            .background(pal.bgPrimary)

            Divider().overlay(pal.borderSubtle)

            // Bottom Action Bar
            HStack(spacing: 10) {
                Text(statusText.isEmpty ? "\(stitcher.width) × \(stitcher.height)" : statusText)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(pal.textSecondary)

                if isSaving {
                    ProgressView().controlSize(.small)
                }

                Spacer()

                Button {
                    onClose()
                } label: {
                    Text(store.t("ShotClose"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.secondaryButtonFg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
                .keyboardShortcut(.cancelAction)

                if !isPdfOnly {
                    Button {
                        copyImage()
                    } label: {
                        Text(store.t("ShotCopy"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(pal.secondaryButtonFg)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaving)
                    .keyboardShortcut("c", modifiers: .command)

                    Button {
                        saveImage()
                    } label: {
                        Text(store.t("ShotSaveImage"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.onAccent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(pal.accentPrimary))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaving)
                    .keyboardShortcut("s", modifiers: .command)
                }

                Button {
                    savePdf()
                } label: {
                    Text(store.t("ShotSavePdf"))
                        .font(.system(size: 12, weight: isPdfOnly ? .semibold : .medium))
                        .foregroundStyle(isPdfOnly ? pal.onAccent : pal.secondaryButtonFg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(isPdfOnly ? pal.accentPrimary : pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(pal.bgCard)
        }
        .frame(minWidth: 520, minHeight: 420)
        .preferredColorScheme(pal.isDark ? .dark : .light)
    }

    private func copyImage() {
        if let img = ScrollPictureHelper.makeCGImage(from: stitcher), ScreenshotOutput.copyImage(img) {
            statusText = store.t("ShotColorCopied")
        }
    }

    private func saveImage() {
        let dir = SaveFolderResolver.currentURL(configuredPath: store.config.screenshotSaveFolder)
        if let img = ScrollPictureHelper.makeCGImage(from: stitcher),
           ScreenshotOutput.saveImage(img, lang: store.config.language, directoryURL: dir) {
            onClose()
        }
    }

    private func savePdf() {
        let dir = SaveFolderResolver.currentURL(configuredPath: store.config.screenshotSaveFolder)
        guard let url = ScreenshotOutput.askPdfURL(lang: store.config.language, directoryURL: dir) else { return }
        isSaving = true
        statusText = store.t("ShotSaving")
        let s = stitcher
        Task { @MainActor in
            let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                do {
                    try ScrollPictureHelper.writePdf(s, to: url)
                    return true
                } catch {
                    return false
                }
            }.value
            isSaving = false
            if ok {
                onClose()
            } else {
                statusText = "\(s.width) × \(s.height)"
            }
        }
    }
}

private struct ScrollSliceImageView: View {
    let stitcher: ScrollStitcher
    let firstRow: Int
    let rows: Int

    var body: some View {
        if let cg = ScrollPictureHelper.makeCGImage(from: stitcher, firstRow: firstRow, rows: rows) {
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            Image(decorative: cg, scale: scale)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: CGFloat(stitcher.width) / scale)
        } else {
            Color.clear.frame(height: 100)
        }
    }
}
