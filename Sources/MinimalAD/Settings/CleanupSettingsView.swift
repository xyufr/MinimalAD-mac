import SwiftUI
import AppKit
import MinimalADCore

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

@MainActor
public final class CleanupViewModel: ObservableObject {
    @Published public var found: [CleanupCategory: CleanupResult] = [:]
    @Published public var selected: Set<CleanupCategory> = Set(CleanupCatalog.all.filter(CleanupCatalog.selectedByDefault))
    @Published public var doneResults: [CleanupResult]? = nil
    @Published public var isBusy: Bool = false
    @Published public var isDeleting: Bool = false
    @Published public var progressText: String = ""

    private var cancelFlag: AtomicCancelFlag? = nil

    public static let cachedRootPaths: [CleanupCategory: String] = {
        var map: [CleanupCategory: String] = [:]
        for cat in CleanupCatalog.all {
            map[cat] = CleanupCatalog.roots(for: cat).map(\.path).joined(separator: " • ")
        }
        return map
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return fmt
    }()

    private static let decimalFormatter: NumberFormatter = {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        return fmt
    }()

    public init() {}

    public func formatBytes(_ bytes: Int64) -> String {
        Self.byteFormatter.string(fromByteCount: bytes)
    }

    public func formatCount(_ count: Int64) -> String {
        Self.decimalFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    public var cleanableCategories: [CleanupCategory] {
        CleanupCatalog.all.filter { isCleanable($0) }
    }

    public var categoriesToClean: [CleanupCategory] {
        CleanupCatalog.all.filter { selected.contains($0) && isCleanable($0) }
    }

    public func isCleanable(_ category: CleanupCategory) -> Bool {
        guard let res = found[category] else { return false }
        return res.status == .done && res.files > 0
    }

    public func cancel() {
        cancelFlag?.cancel()
    }

    public func ensureScanned(store: AppStore) async {
        guard found.isEmpty && !isBusy else { return }
        await scanAll(store: store)
    }

    public func scanAll(store: AppStore) async {
        guard !isBusy else { return }
        doneResults = nil
        let results = await scanConcurrently(categories: CleanupCatalog.all, store: store)
        let cancelled = results.contains(where: { $0.status == .cancelled })
        store.setStatus(key: cancelled ? "CleanupScanCancelled" : "CleanupScanDone")
    }

    public func cleanSelected(store: AppStore) async {
        let cats = categoriesToClean
        guard !isBusy, !cats.isEmpty else { return }
        guard confirmCleanup(cats, store: store) else { return }

        doneResults = nil
        let cleaned = await deleteSequentially(categories: cats, store: store)
        doneResults = cleaned
        for r in cleaned {
            found.removeValue(forKey: r.category)
        }
        // Re-scan cleaned categories concurrently to report exact remaining state quickly
        _ = await scanConcurrently(categories: cats, store: store)

        let key = cleaned.contains(where: { $0.status == .cancelled }) ? "CleanupStoppedFmt" : "CleanupDoneFmt"
        let bytes = cleaned.reduce(Int64(0)) { $0 + $1.bytes }
        let files = cleaned.reduce(Int64(0)) { $0 + $1.files }
        let kept = cleaned.reduce(Int64(0)) { $0 + $1.recent + $1.inUse + $1.denied + $1.links }
        store.setStatus(key: key, formatBytes(bytes), formatCount(files), formatCount(kept))
    }

    private func scanConcurrently(categories: [CleanupCategory], store: AppStore) async -> [CleanupResult] {
        let flag = AtomicCancelFlag()
        cancelFlag = flag
        isBusy = true
        isDeleting = false
        let lang = store.config.language
        progressText = L10n.text("CleanupScanning", lang: lang)
        defer {
            isBusy = false
            isDeleting = false
            cancelFlag = nil
        }

        let scanNow = Date()
        let workItems: [(CleanupCategory, [CleanupRoot])] = categories.map { ($0, CleanupCatalog.roots(for: $0)) }
        var collected: [CleanupCategory: CleanupResult] = [:]

        await withTaskGroup(of: CleanupResult.self) { group in
            for (cat, roots) in workItems {
                group.addTask(priority: .userInitiated) {
                    if flag.isCancelled {
                        return CleanupResult(category: cat, status: .cancelled)
                    }
                    return CleanupRun(
                        category: cat,
                        delete: false,
                        now: scanNow,
                        isCancelled: { flag.isCancelled }
                    ).execute(roots: roots)
                }
            }

            for await result in group {
                collected[result.category] = result
                if result.status != .cancelled || found[result.category] == nil {
                    found[result.category] = result
                }
                let catName = L10n.text("CleanupName_\(result.category.rawValue)", lang: lang)
                progressText = L10n.format(
                    "CleanupScanningFmt",
                    lang: lang,
                    catName,
                    formatBytes(result.bytes),
                    formatCount(result.files)
                )
            }
        }

        return categories.compactMap { collected[$0] }
    }

    private func deleteSequentially(categories: [CleanupCategory], store: AppStore) async -> [CleanupResult] {
        let flag = AtomicCancelFlag()
        cancelFlag = flag
        isBusy = true
        isDeleting = true
        let lang = store.config.language
        progressText = L10n.text("CleanupCleaning", lang: lang)
        defer {
            isBusy = false
            isDeleting = false
            cancelFlag = nil
        }

        var output: [CleanupResult] = []
        for cat in categories {
            if flag.isCancelled {
                output.append(CleanupResult(category: cat, status: .cancelled))
                continue
            }
            let catName = L10n.text("CleanupName_\(cat.rawValue)", lang: lang)
            progressText = L10n.format("CleanupCleaningFmt", lang: lang, catName, formatBytes(0), "0")
            let roots = CleanupCatalog.roots(for: cat)
            let result = await Task.detached(priority: .userInitiated) { [weak self] in
                CleanupRun(
                    category: cat,
                    delete: true,
                    now: Date(),
                    progress: { partial in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.progressText = L10n.format(
                                "CleanupCleaningFmt",
                                lang: lang,
                                catName,
                                self.formatBytes(partial.bytes),
                                self.formatCount(partial.files)
                            )
                        }
                    },
                    isCancelled: { flag.isCancelled }
                ).execute(roots: roots)
            }.value
            output.append(result)
        }

        return output
    }

    private func confirmCleanup(_ categories: [CleanupCategory], store: AppStore) -> Bool {
        let lines = categories.map { cat -> String in
            let r = found[cat] ?? CleanupResult(category: cat)
            let name = store.t("CleanupName_\(cat.rawValue)")
            return store.tf("CleanupConfirmLineFmt", name, formatBytes(r.bytes), formatCount(r.files))
        }
        let total = categories.reduce(Int64(0)) { $0 + (found[$1]?.bytes ?? 0) }
        var body = store.tf("CleanupConfirmFmt", lines.joined(separator: "\n"), formatBytes(total))
        for cat in categories where !CleanupCatalog.selectedByDefault(cat) {
            let name = store.t("CleanupName_\(cat.rawValue)")
            body += "\n\n\(name): \(store.t("CleanupWarning_\(cat.rawValue)"))"
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = store.t("CleanupConfirmTitle")
        alert.informativeText = body
        alert.addButton(withTitle: store.t("CleanupClean"))
        alert.addButton(withTitle: store.t("ShotCancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

struct CleanupSettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: CleanupViewModel

    var body: some View {
        let pal = store.palette

        VStack(alignment: .leading, spacing: 12) {
            // Header & Actions Card
            card(pal: pal) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(store.t("CleanupTitle"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(pal.textPrimary)
                        Spacer()

                        if model.isBusy {
                            Button {
                                model.cancel()
                            } label: {
                                Text(store.t("CleanupCancel"))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(pal.secondaryButtonFg)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            Task { await model.scanAll(store: store) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "magnifyingglass")
                                Text(store.t("CleanupScan"))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(pal.secondaryButtonFg)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isBusy)

                        Button {
                            Task { await model.cleanSelected(store: store) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "trash")
                                Text(store.t("CleanupClean"))
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(!model.isBusy && !model.categoriesToClean.isEmpty ? pal.onAccent : pal.textMuted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(!model.isBusy && !model.categoriesToClean.isEmpty ? pal.accentPrimary : pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isBusy || model.categoriesToClean.isEmpty)
                    }

                    Text(store.t("CleanupDesc"))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if model.isBusy && !model.isDeleting && !model.found.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(model.progressText.isEmpty ? store.t("CleanupScanning") : model.progressText)
                                .font(.system(size: 11.5))
                                .foregroundStyle(pal.textSecondary)
                                .lineLimit(1)
                        }
                    } else if !model.found.isEmpty {
                        Text(summaryText())
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(pal.textPrimary)
                    }
                }
            }

            // Cleanup Results Banner (after cleaning)
            if let doneResults = model.doneResults {
                card(pal: pal) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(store.t("CleanupResults"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(pal.textPrimary)
                        Text(cleanupTotalText(doneResults))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(pal.badgeOkFg)
                        ForEach(doneResults, id: \.category) { r in
                            Text(describeCleaned(r))
                                .font(.system(size: 11.5))
                                .foregroundStyle(pal.textSecondary)
                        }
                    }
                }
            }

            // Categories List Card
            let showBlockingOverlay = model.isBusy && (model.isDeleting || model.found.isEmpty)
            card(pal: pal) {
                ZStack {
                    VStack(spacing: 8) {
                        let visibleCats = CleanupCatalog.all.filter { cat in
                            if let res = model.found[cat], res.status == .done && res.files == 0 {
                                return false
                            }
                            return true
                        }

                        if visibleCats.isEmpty && !model.isBusy {
                            Text(store.t("CleanupNothing"))
                                .font(.system(size: 12.5))
                                .foregroundStyle(pal.textSecondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 28)
                        } else {
                            ForEach(visibleCats) { category in
                                categoryRow(category: category, pal: pal)
                            }
                        }
                    }
                    .opacity(showBlockingOverlay ? 0.25 : 1.0)
                    .allowsHitTesting(!model.isBusy)

                    if showBlockingOverlay {
                        VStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.regular)
                            Text(model.progressText.isEmpty ? store.t(model.isDeleting ? "CleanupCleaning" : "CleanupScanning") : model.progressText)
                                .font(.system(size: 12))
                                .foregroundStyle(pal.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(16)
                    }
                }
            }
        }
        .onAppear {
            Task { await model.ensureScanned(store: store) }
        }
    }

    @ViewBuilder
    private func categoryRow(category: CleanupCategory, pal: ThemePalette) -> some View {
        let res = model.found[category]
        let known = res?.status == .done
        let cleanable = model.isCleanable(category)
        let notes = res.map { describeKept($0) } ?? ""
        let placesText = CleanupViewModel.cachedRootPaths[category] ?? ""

        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { cleanable && model.selected.contains(category) },
                set: { checked in
                    if checked {
                        model.selected.insert(category)
                    } else {
                        model.selected.remove(category)
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!cleanable)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(categoryName(category))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    if !CleanupCatalog.selectedByDefault(category) {
                        Text("!")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(pal.badgeWarnFg)
                            .frame(width: 15, height: 15)
                            .background(Circle().fill(pal.badgeWarnBg))
                    }
                }
                Text(store.t("CleanupDesc_\(category.rawValue)"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(pal.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(placesText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(pal.textMuted)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if !notes.isEmpty {
                    Text(notes)
                        .font(.system(size: 11))
                        .foregroundStyle(pal.badgeWarnFg)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text(known ? model.formatBytes(res!.bytes) : "—")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(pal.textPrimary)
                if known {
                    Text(store.tf("CleanupFilesFmt", model.formatCount(res!.files)))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(pal.textSecondary)
                }
            }
            .frame(minWidth: 88, alignment: .trailing)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(pal.bgPrimary)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
        )
    }

    @ViewBuilder
    private func card<Content: View>(pal: ThemePalette, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(pal.bgCard)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(pal.borderSubtle, lineWidth: 1))
            )
    }

    private func categoryName(_ category: CleanupCategory) -> String {
        store.t("CleanupName_\(category.rawValue)")
    }

    private func summaryText() -> String {
        let totalFoundBytes = model.found.values.filter { $0.status == .done }.reduce(Int64(0)) { $0 + $1.bytes }
        let foundStr = model.formatBytes(totalFoundBytes)
        if model.cleanableCategories.isEmpty {
            return store.t("CleanupNothing")
        }
        let cats = model.categoriesToClean
        if cats.isEmpty {
            return store.tf("CleanupFoundFmt", foundStr)
        }
        let selBytes = cats.reduce(Int64(0)) { $0 + (model.found[$1]?.bytes ?? 0) }
        return store.tf("CleanupSummaryFmt", cats.count, model.formatBytes(selBytes), foundStr)
    }

    private func describeKept(_ result: CleanupResult) -> String {
        var parts: [String] = []
        if result.status != .done {
            parts.append(store.t("CleanupStatus_\(result.status.rawValue)"))
        }
        if result.recent > 0 { parts.append(store.tf("CleanupKeptRecentFmt", model.formatCount(result.recent))) }
        if result.inUse > 0 { parts.append(store.tf("CleanupKeptInUseFmt", model.formatCount(result.inUse))) }
        if result.denied > 0 { parts.append(store.tf("CleanupKeptDeniedFmt", model.formatCount(result.denied))) }
        if result.links > 0 { parts.append(store.tf("CleanupKeptLinksFmt", model.formatCount(result.links))) }
        return parts.joined(separator: "; ")
    }

    private func describeCleaned(_ result: CleanupResult) -> String {
        let line = store.tf("CleanupDoneLineFmt", categoryName(result.category), model.formatBytes(result.bytes), model.formatCount(result.files))
        let kept = describeKept(result)
        return kept.isEmpty ? line : "\(line) (\(kept))"
    }

    private func cleanupTotalText(_ results: [CleanupResult]) -> String {
        let key = results.contains(where: { $0.status == .cancelled }) ? "CleanupStoppedFmt" : "CleanupDoneFmt"
        let bytes = results.reduce(Int64(0)) { $0 + $1.bytes }
        let files = results.reduce(Int64(0)) { $0 + $1.files }
        let kept = results.reduce(Int64(0)) { $0 + $1.recent + $1.inUse + $1.denied + $1.links }
        return store.tf(key, model.formatBytes(bytes), model.formatCount(files), model.formatCount(kept))
    }
}
