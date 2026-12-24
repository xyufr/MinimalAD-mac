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

struct CleanupSettingsView: View {
    @ObservedObject var store: AppStore

    @State private var found: [CleanupCategory: CleanupResult] = [:]
    @State private var selected: Set<CleanupCategory> = Set(CleanupCatalog.all.filter(CleanupCatalog.selectedByDefault))
    @State private var doneResults: [CleanupResult]? = nil
    @State private var isBusy: Bool = false
    @State private var isDeleting: Bool = false
    @State private var progressText: String = ""
    @State private var cancelFlag: AtomicCancelFlag? = nil

    private var cleanableCategories: [CleanupCategory] {
        CleanupCatalog.all.filter { isCleanable($0) }
    }

    private var categoriesToClean: [CleanupCategory] {
        CleanupCatalog.all.filter { selected.contains($0) && isCleanable($0) }
    }

    private func isCleanable(_ category: CleanupCategory) -> Bool {
        guard let res = found[category] else { return false }
        return res.status == .done && res.files > 0
    }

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

                        if isBusy {
                            Button {
                                cancelFlag?.cancel()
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
                            Task { await scanAll() }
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
                        .disabled(isBusy)

                        Button {
                            Task { await cleanSelected() }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "trash")
                                Text(store.t("CleanupClean"))
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(!isBusy && !categoriesToClean.isEmpty ? pal.onAccent : pal.textMuted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(!isBusy && !categoriesToClean.isEmpty ? pal.accentPrimary : pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy || categoriesToClean.isEmpty)
                    }

                    Text(store.t("CleanupDesc"))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !found.isEmpty {
                        Text(summaryText())
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(pal.textPrimary)
                    }
                }
            }

            // Cleanup Results Banner (after cleaning)
            if let doneResults {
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
            card(pal: pal) {
                ZStack {
                    VStack(spacing: 8) {
                        let visibleCats = CleanupCatalog.all.filter { cat in
                            if let res = found[cat], res.status == .done && res.files == 0 {
                                return false
                            }
                            return true
                        }

                        if visibleCats.isEmpty && !isBusy {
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
                    .opacity(isBusy ? 0.25 : 1.0)
                    .allowsHitTesting(!isBusy)

                    if isBusy {
                        VStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.regular)
                            Text(progressText.isEmpty ? store.t(isDeleting ? "CleanupCleaning" : "CleanupScanning") : progressText)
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
            if found.isEmpty && !isBusy {
                Task { await scanAll() }
            }
        }
    }

    @ViewBuilder
    private func categoryRow(category: CleanupCategory, pal: ThemePalette) -> some View {
        let res = found[category]
        let known = res?.status == .done
        let cleanable = isCleanable(category)
        let notes = res.map { describeKept($0) } ?? ""
        let places = CleanupCatalog.roots(for: category).map { $0.path }

        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { cleanable && selected.contains(category) },
                set: { checked in
                    if checked {
                        selected.insert(category)
                    } else {
                        selected.remove(category)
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
                Text(places.joined(separator: " • "))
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
                Text(known ? formatBytes(res!.bytes) : "—")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(pal.textPrimary)
                if known {
                    Text(store.tf("CleanupFilesFmt", formatCount(res!.files)))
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
        let totalFoundBytes = found.values.filter { $0.status == .done }.reduce(Int64(0)) { $0 + $1.bytes }
        let foundStr = formatBytes(totalFoundBytes)
        if cleanableCategories.isEmpty {
            return store.t("CleanupNothing")
        }
        let cats = categoriesToClean
        if cats.isEmpty {
            return store.tf("CleanupFoundFmt", foundStr)
        }
        let selBytes = cats.reduce(Int64(0)) { $0 + (found[$1]?.bytes ?? 0) }
        return store.tf("CleanupSummaryFmt", cats.count, formatBytes(selBytes), foundStr)
    }

    private func describeKept(_ result: CleanupResult) -> String {
        var parts: [String] = []
        if result.status != .done {
            parts.append(store.t("CleanupStatus_\(result.status.rawValue)"))
        }
        if result.recent > 0 { parts.append(store.tf("CleanupKeptRecentFmt", formatCount(result.recent))) }
        if result.inUse > 0 { parts.append(store.tf("CleanupKeptInUseFmt", formatCount(result.inUse))) }
        if result.denied > 0 { parts.append(store.tf("CleanupKeptDeniedFmt", formatCount(result.denied))) }
        if result.links > 0 { parts.append(store.tf("CleanupKeptLinksFmt", formatCount(result.links))) }
        return parts.joined(separator: "; ")
    }

    private func describeCleaned(_ result: CleanupResult) -> String {
        let line = store.tf("CleanupDoneLineFmt", categoryName(result.category), formatBytes(result.bytes), formatCount(result.files))
        let kept = describeKept(result)
        return kept.isEmpty ? line : "\(line) (\(kept))"
    }

    private func cleanupTotalText(_ results: [CleanupResult]) -> String {
        let key = results.contains(where: { $0.status == .cancelled }) ? "CleanupStoppedFmt" : "CleanupDoneFmt"
        let bytes = results.reduce(Int64(0)) { $0 + $1.bytes }
        let files = results.reduce(Int64(0)) { $0 + $1.files }
        let kept = results.reduce(Int64(0)) { $0 + $1.recent + $1.inUse + $1.denied + $1.links }
        return store.tf(key, formatBytes(bytes), formatCount(files), formatCount(kept))
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func formatCount(_ count: Int64) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
    }

    private func scanAll() async {
        guard !isBusy else { return }
        doneResults = nil
        let results = await run(categories: CleanupCatalog.all, delete: false)
        for r in results {
            if r.status != .cancelled || found[r.category] == nil {
                found[r.category] = r
            }
        }
        let cancelled = results.contains(where: { $0.status == .cancelled })
        store.setStatus(key: cancelled ? "CleanupScanCancelled" : "CleanupScanDone")
    }

    private func cleanSelected() async {
        let cats = categoriesToClean
        guard !isBusy, !cats.isEmpty else { return }
        guard confirmCleanup(cats) else { return }

        doneResults = nil
        let cleaned = await run(categories: cats, delete: true)
        doneResults = cleaned
        for r in cleaned {
            found.removeValue(forKey: r.category)
        }
        // Re-scan cleaned categories to report exact remaining state
        let rescanned = await run(categories: cats, delete: false)
        for r in rescanned {
            found[r.category] = r
        }
        let key = cleaned.contains(where: { $0.status == .cancelled }) ? "CleanupStoppedFmt" : "CleanupDoneFmt"
        let bytes = cleaned.reduce(Int64(0)) { $0 + $1.bytes }
        let files = cleaned.reduce(Int64(0)) { $0 + $1.files }
        let kept = cleaned.reduce(Int64(0)) { $0 + $1.recent + $1.inUse + $1.denied + $1.links }
        store.setStatus(key: key, formatBytes(bytes), formatCount(files), formatCount(kept))
    }

    private func confirmCleanup(_ categories: [CleanupCategory]) -> Bool {
        let lines = categories.map { cat -> String in
            let r = found[cat] ?? CleanupResult(category: cat)
            return store.tf("CleanupConfirmLineFmt", categoryName(cat), formatBytes(r.bytes), formatCount(r.files))
        }
        let total = categories.reduce(Int64(0)) { $0 + (found[$1]?.bytes ?? 0) }
        var body = store.tf("CleanupConfirmFmt", lines.joined(separator: "\n"), formatBytes(total))
        for cat in categories where !CleanupCatalog.selectedByDefault(cat) {
            body += "\n\n\(categoryName(cat)): \(store.t("CleanupWarning_\(cat.rawValue)"))"
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = store.t("CleanupConfirmTitle")
        alert.informativeText = body
        alert.addButton(withTitle: store.t("CleanupClean"))
        alert.addButton(withTitle: store.t("ShotCancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func run(categories: [CleanupCategory], delete: Bool) async -> [CleanupResult] {
        let flag = AtomicCancelFlag()
        cancelFlag = flag
        isBusy = true
        isDeleting = delete
        progressText = store.t(delete ? "CleanupCleaning" : "CleanupScanning")
        defer {
            isBusy = false
            isDeleting = false
            cancelFlag = nil
        }

        let lang = store.config.language
        let results = await Task.detached(priority: .userInitiated) { () -> [CleanupResult] in
            var output: [CleanupResult] = []
            for cat in categories {
                if flag.isCancelled {
                    output.append(CleanupResult(category: cat, status: .cancelled))
                    continue
                }
                let roots = CleanupCatalog.roots(for: cat)
                let runner = CleanupRun(
                    category: cat,
                    delete: delete,
                    now: Date(),
                    progress: { partial in
                        let catName = L10n.text("CleanupName_\(cat.rawValue)", lang: lang)
                        let fmtKey = delete ? "CleanupCleaningFmt" : "CleanupScanningFmt"
                        let sizeStr = ByteCountFormatter.string(fromByteCount: partial.bytes, countStyle: .file)
                        let filesStr = NumberFormatter.localizedString(from: NSNumber(value: partial.files), number: .decimal)
                        let text = L10n.format(fmtKey, lang: lang, catName, sizeStr, filesStr)
                        Task { @MainActor in
                            self.progressText = text
                        }
                    },
                    isCancelled: { flag.isCancelled }
                )
                output.append(runner.execute(roots: roots))
            }
            return output
        }.value

        return results
    }
}
