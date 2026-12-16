import RecordToTextCore
import SwiftUI

/// Top intake composer combining the three-mode drop zone (hero / standard / compact)
/// and Progressive-Disclosure setting chips inside a single card surface.
struct ComposerView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var scheduler: QueueSchedulerController
    let isDropTargeted: Bool
    var hasAvailableCompletedOutput = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(viewModel: AppViewModel, isDropTargeted: Bool, hasAvailableCompletedOutput: Bool = false) {
        self.viewModel = viewModel
        self.scheduler = viewModel.queueScheduler
        self.isDropTargeted = isDropTargeted
        self.hasAvailableCompletedOutput = hasAvailableCompletedOutput
    }

    private var hasQueuedOrActiveWork: Bool {
        viewModel.hasQueuedJobs || scheduler.hasActiveJob || viewModel.jobs.contains(where: \.isCloudRecoveryPaused)
    }

    private var hasAnyHistory: Bool {
        !(viewModel.jobs.isEmpty && viewModel.recentJobs.isEmpty)
    }

    /// D-04 (keeping a clear intake entry when only history rows exist) is now addressed
    /// by `.standard`, which provides a prominent action button in a single horizontal row
    /// while the entire window remains a drop target.
    private var dropZoneMode: DropZoneView.Mode {
        DropZoneView.resolveMode(
            hasQueuedOrActiveWork: hasQueuedOrActiveWork,
            hasAnyHistory: hasAnyHistory
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.md) {
            if dropZoneMode == .hero {
                DropZoneView(isTargeted: isDropTargeted, mode: .hero,
                    isPrimaryAction: true, showOnboardingSteps: true, chooseFiles: { viewModel.chooseAudioFiles() })
                SettingChipsBar(viewModel: viewModel)
            } else {
                HStack(spacing: 12) {
                    Button { viewModel.chooseAudioFiles() } label: {
                        Label("加入錄音  ⌘O", systemImage: "plus").frame(minHeight: 28)
                    }
                    .modifier(AttentionActionStyle(isProminent: viewModel.workspacePresentation.primaryAction(
                        hasAvailableCompletedOutput: hasAvailableCompletedOutput) == .importAudio))
                    .fixedSize()
                    SettingChipsBar(viewModel: viewModel)
                }
            }
            Text("套用到接下來加入的錄音").font(.caption).foregroundStyle(.secondary)
        }
        .padding(AppSpacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(AppColors.cardBackground, in: RoundedRectangle(cornerRadius: AppRadius.composer))
        .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: dropZoneMode)
    }
}
