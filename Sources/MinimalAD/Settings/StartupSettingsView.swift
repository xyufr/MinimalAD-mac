import SwiftUI
import AppKit
import MinimalADCore

@MainActor
public final class StartupViewModel: ObservableObject {
    @Published public var report: StartupReport? = nil {
        didSet { recomputeDerived() }
    }
    @Published public var isLoading: Bool = false
    @Published public var isSwitching: Bool = false
    @Published public var hideApple: Bool = true {
        didSet { recomputeDerived() }
    }
    @Published public var enabledOnly: Bool = true {
        didSet { recomputeDerived() }
    }
    @Published public var selectedItemId: String? = nil

    public private(set) var visibleItems: [StartupItem] = []
    public private(set) var enabledCount: Int = 0
    public private(set) var notesCount: Int = 0
    public private(set) var hiddenDisabledCount: Int = 0
    public private(set) var hiddenAppleCount: Int = 0

    public init() {}

    public var selectedItem: StartupItem? {
        guard let id = selectedItemId else { return nil }
        return visibleItems.first { $0.id == id }
    }

    private func recomputeDerived() {
        guard let report else {
            visibleItems = []
            enabledCount = 0
            notesCount = 0
            hiddenDisabledCount = 0
            hiddenAppleCount = 0
            return
        }

        let candidates = report.items.filter { !hideApple || !$0.isAppleSystem }
        let rows = candidates
            .filter { !enabledOnly || $0.state != .disabled }
            .sorted { lhs, rhs in
                let lDisabled = lhs.state == .disabled
                let rDisabled = rhs.state == .disabled
                if lDisabled != rDisabled { return !lDisabled }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

        visibleItems = rows
        enabledCount = rows.filter { $0.state == .enabled }.count
        notesCount = rows.filter { !$0.notes.isEmpty }.count
        hiddenDisabledCount = candidates.count - rows.count
        hiddenAppleCount = report.items.count - candidates.count
    }

    public func ensureLoaded() async {
        guard report == nil && !isLoading else { return }
        await loadStartup()
    }

    public func loadStartup() async {
        guard !isLoading && !isSwitching else { return }
        isLoading = true
        defer { isLoading = false }

        let loaded = await Task.detached(priority: .userInitiated) {
            StartupInventory.read()
        }.value
        report = loaded
        if let sel = selectedItemId, !loaded.items.contains(where: { $0.id == sel }) {
            selectedItemId = nil
        }
    }

    public func toggleItem(_ item: StartupItem, store: AppStore) async {
        guard let target = item.switchTarget, !isLoading && !isSwitching else { return }
        let enable = (item.state == .disabled)
        isSwitching = true
        defer { isSwitching = false }

        let res = await Task.detached(priority: .userInitiated) {
            StartupInventory.setEnabled(target, enabled: enable)
        }.value

        if res == .done, var cur = report {
            let newState: StartupState = enable ? .enabled : .disabled
            cur.items = cur.items.map { existing in
                guard existing.switchTarget == target else { return existing }
                var copy = existing
                copy.state = newState
                return copy
            }
            report = cur
        }

        switch res {
        case .done where enable:
            store.setStatus(key: "StartupEnabledFmt", item.name)
        case .done:
            let key = enabledOnly ? "StartupDisabledHiddenFmt" : "StartupDisabledFmt"
            store.setStatus(key: key, item.name)
        case .notFound:
            store.setStatus(key: "StartupSwitchNotFoundFmt", item.name)
        case .needsAdmin:
            store.setStatus(key: "StartupSwitchNeedsAdminFmt", item.name)
        case .cancelled, .failed:
            store.setStatus(key: "StartupSwitchFailedFmt", item.name)
        }
    }

    public func deleteOrphanedItem(_ item: StartupItem, store: AppStore) async {
        guard !isLoading && !isSwitching else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = store.t("StartupDeleteConfirmTitle")
        var body = store.tf("StartupDeleteConfirmFmt", item.name, item.location)
        if item.source != .userLaunchAgent {
            body += "\n\n" + store.t("StartupDeleteConfirmAdmin")
        }
        alert.informativeText = body
        alert.addButton(withTitle: store.t("StartupDelete"))
        alert.addButton(withTitle: store.t("ShotCancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isSwitching = true
        defer { isSwitching = false }

        let res = await Task.detached(priority: .userInitiated) {
            StartupInventory.removeOrphanedPlist(item)
        }.value

        if res == .done, var cur = report {
            cur.items.removeAll { $0.id == item.id }
            report = cur
            if selectedItemId == item.id {
                selectedItemId = nil
            }
        }

        switch res {
        case .done:
            store.setStatus(key: "StartupDeletedFmt", item.name)
        case .cancelled:
            store.setStatus(key: "StartupDeleteCancelledFmt", item.name)
        case .notFound:
            store.setStatus(key: "StartupSwitchNotFoundFmt", item.name)
        case .needsAdmin:
            store.setStatus(key: "StartupSwitchNeedsAdminFmt", item.name)
        case .failed:
            store.setStatus(key: "StartupDeleteFailedFmt", item.name)
        }
    }
}

struct StartupSettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: StartupViewModel

    var body: some View {
        let pal = store.palette
        let rows = model.visibleItems

        VStack(alignment: .leading, spacing: 12) {
            // Header & Controls Card
            card(pal: pal) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(store.t("StartupTitle"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(pal.textPrimary)
                        Spacer()
                        Button {
                            Task { await model.loadStartup() }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.clockwise")
                                Text(store.t("StartupRefresh"))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(pal.secondaryButtonFg)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isLoading || model.isSwitching)
                    }

                    Text(store.t("StartupDesc"))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 18) {
                        Toggle(store.t("StartupHideApple"), isOn: $model.hideApple)
                            .toggleStyle(.checkbox)
                        Toggle(store.t("StartupEnabledOnly"), isOn: $model.enabledOnly)
                            .toggleStyle(.checkbox)
                        Spacer()
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textPrimary)

                    if let report = model.report {
                        Text(store.tf(
                            "StartupSummaryFmt",
                            rows.count,
                            model.enabledCount,
                            model.notesCount,
                            model.hiddenDisabledCount,
                            model.hiddenAppleCount
                        ))
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.textSecondary)

                        if !report.errors.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(report.errors.enumerated()), id: \.offset) { _, err in
                                    let msg = err.accessDenied
                                        ? store.tf("StartupDeniedFmt", err.location)
                                        : store.tf("StartupErrorFmt", err.location, err.message)
                                    Text(msg)
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.badgeWarnFg)
                                }
                            }
                        }
                    }
                }
            }

            // Startup Items List Card
            card(pal: pal) {
                ZStack {
                    VStack(spacing: 0) {
                        // Column Header
                        HStack(spacing: 8) {
                            Text(store.t("StartupColName"))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(store.t("StartupColState"))
                                .frame(width: 68, alignment: .leading)
                            Text(store.t("StartupColPublisher"))
                                .frame(width: 140, alignment: .leading)
                            Text(store.t("StartupColSource"))
                                .frame(width: 120, alignment: .leading)
                            Text(store.t("StartupColNotes"))
                                .frame(width: 128, alignment: .leading)
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(pal.textMuted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)

                        Divider().overlay(pal.borderSubtle)

                        if rows.isEmpty && !model.isLoading {
                            Text(store.t("StartupEmpty"))
                                .font(.system(size: 12))
                                .foregroundStyle(pal.textSecondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .padding(.vertical, 28)
                        } else {
                            ScrollView(.vertical, showsIndicators: true) {
                                LazyVStack(spacing: 2) {
                                    ForEach(rows) { item in
                                        startupRow(item: item, pal: pal)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .opacity(model.isLoading ? 0.25 : 1.0)
                    .allowsHitTesting(!model.isLoading)

                    if model.isLoading {
                        VStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.regular)
                            Text(store.t("StartupLoading"))
                                .font(.system(size: 12))
                                .foregroundStyle(pal.textSecondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Selected Item Detail & Actions
            if let item = model.selectedItem {
                card(pal: pal) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                Task { await model.toggleItem(item, store: store) }
                            } label: {
                                Text(store.t(item.state == .disabled ? "StartupEnable" : "StartupDisable"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(item.canSwitch ? pal.onAccent : pal.textMuted)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(item.canSwitch ? pal.accentPrimary : pal.secondaryButtonBg))
                            }
                            .buttonStyle(.plain)
                            .disabled(!item.canSwitch || model.isLoading || model.isSwitching)
                            .help(store.t(item.canSwitch ? "StartupToggleHint" : "StartupNoSwitchHint"))

                            Button {
                                revealFile(item)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "folder")
                                    Text(store.t("StartupOpenLocation"))
                                }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.secondaryButtonFg)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                            }
                            .buttonStyle(.plain)

                            if item.notes.contains(.fileMissing) && !item.name.hasPrefix("com.apple.") {
                                Button {
                                    Task { await model.deleteOrphanedItem(item, store: store) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "trash")
                                        Text(store.t("StartupDelete"))
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: store.config.performance.colorCritical)))
                                }
                                .buttonStyle(.plain)
                                .disabled(model.isLoading || model.isSwitching)
                                .help(store.t("StartupDeleteHint"))
                            }

                            Spacer()

                            if !item.canSwitch {
                                Text(store.t("StartupNoSwitchHint"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(pal.textMuted)
                                    .lineLimit(1)
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            detailLine(label: store.t("StartupDetailCommand"), value: item.command, pal: pal)
                            if let path = item.filePath, !item.command.localizedCaseInsensitiveContains(path) {
                                detailLine(label: store.t("StartupDetailFile"), value: path, pal: pal)
                            }
                            detailLine(label: store.t("StartupDetailLocation"), value: item.location, pal: pal)
                            let notesStr = notesText(for: item)
                            if !notesStr.isEmpty {
                                detailLine(label: store.t("StartupDetailNotes"), value: notesStr, pal: pal)
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
            }
        }
        .onAppear {
            Task { await model.ensureLoaded() }
        }
    }

    @ViewBuilder
    private func startupRow(item: StartupItem, pal: ThemePalette) -> some View {
        let isSelected = model.selectedItemId == item.id
        let isEnabled = item.state == .enabled
        let pub = publisherText(for: item)
        let notes = notesText(for: item)

        HStack(spacing: 8) {
            Text(item.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(pal.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(store.t("StartupState_\(item.state.rawValue)"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isEnabled ? pal.badgeOkFg : pal.textMuted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(isEnabled ? pal.badgeOkBg : pal.bgPrimary))
                .frame(width: 68, alignment: .leading)

            Text(pub)
                .font(.system(size: 11.5))
                .foregroundStyle(pal.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 140, alignment: .leading)

            Text(store.t("StartupSource_\(item.source.rawValue)"))
                .font(.system(size: 11))
                .foregroundStyle(pal.textSecondary)
                .lineLimit(1)
                .frame(width: 120, alignment: .leading)

            Text(notes.isEmpty ? "—" : notes)
                .font(.system(size: 11))
                .foregroundStyle(notes.isEmpty ? pal.textMuted : pal.badgeWarnFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 128, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? pal.selectedBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedItemId = item.id
        }
    }

    @ViewBuilder
    private func detailLine(label: String, value: String, pal: ThemePalette) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(pal.textMuted)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 11.5))
                .foregroundStyle(pal.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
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

    private func publisherText(for item: StartupItem) -> String {
        guard let pub = item.publisher, !pub.isEmpty else { return "—" }
        return item.signature == .valid ? pub : store.tf("StartupUnverifiedFmt", pub)
    }

    private func notesText(for item: StartupItem) -> String {
        StartupNotes.orderedFlags
            .filter { item.notes.contains($0) }
            .map { flag -> String in
                switch flag {
                case .fileMissing: return store.t("StartupNote_fileMissing")
                case .fileUnknown: return store.t("StartupNote_fileUnknown")
                case .notSigned: return store.t("StartupNote_notSigned")
                case .invalidSignature: return store.t("StartupNote_invalidSignature")
                case .signatureUnchecked: return store.t("StartupNote_signatureUnchecked")
                case .tempFolder: return store.t("StartupNote_tempFolder")
                case .networkFile: return store.t("StartupNote_networkFile")
                case .runsCommand: return store.t("StartupNote_runsCommand")
                default: return ""
                }
            }
            .filter { !$0.isEmpty }
            .joined(separator: "; ")
    }

    private func revealFile(_ item: StartupItem) {
        let targetPath: String
        if let fp = item.filePath, FileManager.default.fileExists(atPath: fp) {
            targetPath = fp
        } else if FileManager.default.fileExists(atPath: item.location) {
            targetPath = item.location
        } else {
            store.setStatus(key: "StartupFileGone")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: targetPath)])
    }
}
