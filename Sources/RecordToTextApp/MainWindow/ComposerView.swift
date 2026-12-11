import RecordToTextCore
import SwiftUI

/// Top intake composer combining the three-mode drop zone (hero / standard / compact)
/// and Progressive-Disclosure setting chips inside a single card surface.
struct ComposerView: View {
    @ObservedObject var viewModel: AppViewModel
    let isDropTargeted: Bool
    var hasAvailableCompletedOutput = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasQueuedOrActiveWork: Bool {
        viewModel.hasQueuedJobs || viewModel.hasActiveJob || viewModel.jobs.contains(where: \.isCloudRecoveryPaused)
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
            DropZoneView(
                isTargeted: isDropTargeted,
                mode: dropZoneMode,
                isPrimaryAction: viewModel.workspacePresentation.primaryAction(
                    hasAvailableCompletedOutput: hasAvailableCompletedOutput
                ) == .importAudio,
                showOnboardingSteps: dropZoneMode == .hero,
                chooseFiles: { viewModel.chooseAudioFiles() }
            )

            if dropZoneMode != .hero {
                Divider()
                    .transition(.opacity)
            }

            SettingChipsBar(viewModel: viewModel)
        }
        .padding(AppSpacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(AppColors.cardBackground, in: RoundedRectangle(cornerRadius: AppRadius.composer))
        .animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: dropZoneMode)
    }
}
