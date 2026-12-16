import AppKit
import RecordToTextCore
import SwiftUI

struct RecoveryScanView: View {
    let viewModel: AppViewModel
    @ObservedObject var recovery: RecoveryCleanupController
    @State private var isClearAllUnsuccessfulPresented = false

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.recovery = viewModel.recoveryCleanup
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: "復原掃描",
                subtitle: "盤點系統暫存與 Temp-Recovery；可取回部分稿、在 Finder 檢視，或清除孤立殘留。"
            ) {
                Button("關閉") {
                    recovery.dismissRecoveryScan()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(AppSpacing.xl)

            Divider()

            VStack(alignment: .leading, spacing: AppSpacing.lg) {
                summaryRow

                if recovery.isRecoveryScanRunning,
                   recovery.recoveryScanReport == nil
                {
                    ProgressView("正在掃描 App 管理的復原資料…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let report = recovery.recoveryScanReport,
                          !report.items.isEmpty
                {
                    List {
                        ForEach(report.items) { item in
                            RecoveryScanRow(
                                item: item,
                                systemTempRoot: viewModel.systemTempRoot?.path,
                                onOpenPartial: { recovery.openRecoveryPartialTranscript(item) },
                                onReveal: { recovery.revealRecoveryScanItem(item) },
                                onRequeue: { recovery.requeueRecoverableSource(item) },
                                onDelete: { recovery.requestDeleteRecoveryScanItem(item) }
                            )
                        }
                    }
                    .listStyle(.inset)
                    .clipShape(RoundedRectangle(cornerRadius: AppRadius.row))
                } else {
                    ContentUnavailableView(
                        "沒有找到殘留資料",
                        systemImage: "checkmark.circle",
                        description: Text("系統暫存與 Temp-Recovery 皆無可顯示的 App 管理目錄。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                Text("刪除僅限 App 管理的 UUID 工作目錄，且需確認。不會動到原始錄音或正式輸出的文字檔。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, AppSpacing.xl)
            .padding(.vertical, AppSpacing.lg)

            Divider()

            HStack(spacing: AppSpacing.sm) {
                Button {
                    recovery.refreshRecoveryScan()
                } label: {
                    if recovery.isRecoveryScanRunning {
                        Label("掃描中…", systemImage: "arrow.triangle.2.circlepath")
                    } else {
                        Label("重新掃描", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(recovery.isRecoveryScanRunning)

                if hasNonRecoverableItems {
                    Button("清除孤立與損壞…", role: .destructive) {
                        recovery.requestBulkCleanupNonRecoverable()
                    }
                    .disabled(recovery.isRecoveryScanRunning || recovery.isUnsuccessfulCleanupRunning)
                }

                if recovery.hasUnsuccessfulItemsToClean {
                    Button("清理未成功紀錄與暫存…", role: .destructive) {
                        recovery.requestUnsuccessfulCleanup { isClearAllUnsuccessfulPresented = true }
                    }
                    .disabled(recovery.isRecoveryScanRunning || recovery.isUnsuccessfulCleanupRunning)
                }

                Spacer()

                if let scannedAt = recovery.recoveryScanReport?.scannedAt {
                    Text("上次掃描：\(scannedAt.formatted(date: .omitted, time: .standard))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, AppSpacing.xl)
            .padding(.vertical, AppSpacing.md)
        }
        .frame(width: 680, height: 560)
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(
                get: { recovery.recoveryItemPendingDeletion != nil },
                set: { if !$0 { recovery.cancelDeleteRecoveryScanItem() } }
            ),
            titleVisibility: .visible
        ) {
            Button("刪除這個目錄", role: .destructive) {
                recovery.confirmDeleteRecoveryScanItem()
            }
            Button("取消", role: .cancel) {
                recovery.cancelDeleteRecoveryScanItem()
            }
        } message: {
            Text(deleteDialogMessage)
        }
        .confirmationDialog(
            "清除已核對的孤立與損壞目錄？",
            isPresented: $recovery.isBulkCleanupConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("清除 \(recovery.bulkCleanupCount) 項", role: .destructive) {
                recovery.confirmBulkCleanupNonRecoverable()
            }
            Button("取消", role: .cancel) { recovery.discardDirectoryPreview() }
        } message: {
            Text("部分稿、可取回或可重新加入的項目會保留。刪除後無法復原。")
        }
        .sheet(item: $recovery.partialPreview) { preview in
            VStack(alignment: .leading, spacing: 16) {
                Text("本機部分稿").font(.headline)
                ScrollView {
                    Text(verbatim: preview.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("關閉") { recovery.partialPreview = nil }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(width: 560, height: 420)
        }
        .sheet(isPresented: $isClearAllUnsuccessfulPresented) {
            CleanupSheet(viewModel: viewModel)
        }
    }

    private var hasNonRecoverableItems: Bool {
        recovery.recoveryScanReport?.items.contains { $0.kind != .recoverable && !$0.hasPartialTranscript && $0.retention == nil } == true
    }

    private var deleteDialogTitle: String {
        if let item = recovery.recoveryItemPendingDeletion {
            return "刪除\(kindTitle(item.kind))？"
        }
        return "刪除復原資料？"
    }

    private var deleteDialogMessage: String {
        guard let item = recovery.recoveryItemPendingDeletion else {
            return ""
        }
        return """
        將永久刪除下列目錄，包含其中的部分稿與續跑資料。
        \(item.directoryPath)

        不會刪除原始錄音或已輸出的文字檔。
        """
    }

    private func kindTitle(_ kind: RecoveryItemKind) -> String {
        switch kind {
        case .recoverable: return "可取回／可重加資料"
        case .orphaned: return "孤立暫存"
        case .damaged: return "損壞項目"
        }
    }

    private var summaryRow: some View {
        let report = recovery.recoveryScanReport
        return HStack(spacing: AppSpacing.md) {
            summaryChip(
                title: "可取回／可重加",
                count: report?.recoverableCount ?? 0,
                color: AppColors.warning
            )
            summaryChip(
                title: "孤立暫存",
                count: report?.orphanedCount ?? 0,
                color: AppColors.neutral
            )
            summaryChip(
                title: "損壞／異常",
                count: report?.damagedCount ?? 0,
                color: AppColors.danger
            )
            if recovery.isRecoveryScanRunning {
                ProgressView()
                    .controlSize(.small)
                    .help("正在背景掃描")
            } else if let ignored = report?.ignoredNonUUIDDirectoryCount, ignored > 0 {
                Text("已忽略非 UUID 目錄 \(ignored) 個")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func summaryChip(title: String, count: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, AppSpacing.md)
        .padding(.vertical, AppSpacing.sm)
        .background(color.opacity(AppColors.statusTintOpacity), in: RoundedRectangle(cornerRadius: AppRadius.row))
        .overlay {
            RoundedRectangle(cornerRadius: AppRadius.row)
                .stroke(color.opacity(0.22), lineWidth: 1)
        }
    }
}

private struct RecoveryScanRow: View {
    let item: RecoveryScanItem
    let systemTempRoot: String?
    let onOpenPartial: () -> Void
    let onReveal: () -> Void
    let onRequeue: () -> Void
    let onDelete: () -> Void

    @State private var canRequeueSource = false

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Label(kindTitle, systemImage: kindSymbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(kindColor)
                Spacer()
                StatusBadge(text: locationTitle, color: AppColors.neutral)
            }

            Text(item.summary)
                .font(.body)

            if !item.detail.isEmpty {
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let source = item.sourcePath {
                Text("來源：\(source)")
                    .font(AppTypography.monoDetail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let sourceSlice = item.sourceSlice {
                Text("來源切片：\(sourceSlice.displayName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(item.directoryPath)
                .font(AppTypography.monoDetail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                if item.hasPartialTranscript {
                    StatusBadge(text: "可取回部分稿", color: AppColors.success)
                }
                if item.hasNormalizedWAV {
                    StatusBadge(text: "WAV", color: AppColors.neutral)
                }
                if item.hasRecoveryJSON {
                    StatusBadge(text: "recovery.json", color: AppColors.neutral)
                }
                if item.hasSegmentManifest {
                    StatusBadge(text: "manifest", color: AppColors.neutral)
                }

                Spacer(minLength: AppSpacing.sm)

                if item.hasPartialTranscript {
                    Button("打開部分稿", action: onOpenPartial)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button("Finder", action: onReveal)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                if canRequeueSource {
                    Button("重新加入", action: onRequeue)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                if item.retention == nil {
                    Button("刪除…", role: .destructive, action: onDelete)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .padding(.vertical, AppSpacing.xs)
        .onAppear(perform: refreshSourceAvailability)
        .onChange(of: item.sourcePath) { _, _ in refreshSourceAvailability() }
        .contextMenu {
            Button("複製復原資訊") {
                let text = JobDebugClipboard.dump(item, systemTempRoot: systemTempRoot)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    private func refreshSourceAvailability() {
        guard item.kind == .recoverable,
              let sourcePath = item.sourcePath,
              !sourcePath.isEmpty
        else {
            canRequeueSource = false
            return
        }
        canRequeueSource = FileManager.default.fileExists(atPath: sourcePath)
    }

    private var kindTitle: String {
        switch item.kind {
        case .recoverable: return "可取回／可重加"
        case .orphaned: return "孤立暫存"
        case .damaged: return "損壞／異常"
        }
    }

    private var kindSymbol: String {
        switch item.kind {
        case .recoverable: return "arrow.counterclockwise.circle.fill"
        case .orphaned: return "folder.badge.questionmark"
        case .damaged: return "exclamationmark.triangle.fill"
        }
    }

    private var kindColor: Color {
        switch item.kind {
        case .recoverable: return AppColors.warning
        case .orphaned: return AppColors.neutral
        case .damaged: return AppColors.danger
        }
    }

    private var locationTitle: String {
        switch item.location {
        case .systemTemp: return "系統暫存"
        case .tempRecovery: return "Temp-Recovery"
        }
    }
}
