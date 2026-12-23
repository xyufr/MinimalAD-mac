import SwiftUI
import AppKit
import MinimalADCore

@MainActor
final class TextResultWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    var onClosed: (() -> Void)?

    init(image: CGImage, store: AppStore) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 390),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = store.t("ShotOcrTitle")
        win.isReleasedWhenClosed = false
        win.level = .floating
        self.window = win
        super.init()

        win.delegate = self
        let view = TextResultView(
            image: image,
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

private struct TextResultView: View {
    let image: CGImage
    @ObservedObject var store: AppStore
    let onClose: () -> Void

    @State private var languages: [OcrLanguageOption] = []
    @State private var selectedTag: String = VisionOcrService.autoTag
    @State private var text: String = ""
    @State private var statusMessage: String = ""
    @State private var isRunning: Bool = true
    @State private var copiedFeedback: Bool = false
    @State private var currentTask: Task<Void, Never>?

    var body: some View {
        let pal = store.palette

        VStack(spacing: 10) {
            // Top bar: Language picker
            HStack(spacing: 8) {
                Text(store.t("ShotOcrLanguage"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(pal.textSecondary)

                Picker("", selection: $selectedTag) {
                    ForEach(languages) { opt in
                        Text(opt.displayName).tag(opt.tag)
                    }
                }
                .labelsHidden()
                .frame(width: 210)
                .onChange(of: selectedTag) { _, newValue in
                    store.updateConfig { $0.ocrLanguage = newValue }
                    runRecognition(tag: newValue)
                }

                Spacer()

                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if !statusMessage.isEmpty {
                HStack {
                    Text(statusMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(pal.textSecondary)
                    Spacer()
                }
            }

            // Editable OCR result box
            TextEditor(text: $text)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(pal.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.inputBorder, lineWidth: 1))
                )
                .onChange(of: text) { _, newVal in
                    copiedFeedback = false
                    if !newVal.isEmpty && !isRunning {
                        statusMessage = ""
                    }
                }

            // Footer
            HStack(spacing: 10) {
                if copiedFeedback {
                    Text(store.t("ShotColorCopied"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.badgeOkFg)
                }

                Spacer()

                Button {
                    onClose()
                } label: {
                    Text(store.t("ShotClose"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.secondaryButtonFg)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)

                Button {
                    if ScreenshotOutput.copyText(text) {
                        copiedFeedback = true
                    }
                } label: {
                    Text(store.t("ShotOcrCopyAll"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(pal.onAccent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(pal.accentPrimary))
                }
                .buttonStyle(.plain)
                .disabled(text.isEmpty)
                .opacity(text.isEmpty ? 0.45 : 1.0)
            }
        }
        .padding(14)
        .frame(minWidth: 440, minHeight: 300)
        .background(pal.bgPrimary)
        .preferredColorScheme(pal.isDark ? .dark : .light)
        .onAppear {
            let opts = VisionOcrService.availableLanguages(lang: store.config.language)
            languages = opts
            if let saved = store.config.ocrLanguage, opts.contains(where: { $0.tag == saved }) {
                selectedTag = saved
            } else {
                selectedTag = VisionOcrService.autoTag
            }
            runRecognition(tag: selectedTag)
        }
        .onDisappear {
            currentTask?.cancel()
        }
    }

    private func runRecognition(tag: String) {
        currentTask?.cancel()
        isRunning = true
        copiedFeedback = false
        statusMessage = store.t("ShotOcrRunning")

        currentTask = Task {
            do {
                let recognized = try await VisionOcrService.recognizeText(in: image, languageTag: tag)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isRunning = false
                    text = recognized
                    statusMessage = recognized.isEmpty ? store.t("ShotOcrEmpty") : ""
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isRunning = false
                    statusMessage = store.tf("ShotOcrFailedFmt", error.localizedDescription)
                }
            }
        }
    }
}
