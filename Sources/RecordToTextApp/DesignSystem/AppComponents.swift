import AppKit
import SwiftUI

/// Shared card surface container.
struct AppCard<Content: View>: View {
    @ViewBuilder let content: Content

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        content
            .padding(AppSpacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppColors.cardBackground, in: RoundedRectangle(cornerRadius: AppRadius.card))
            .overlay {
                RoundedRectangle(cornerRadius: AppRadius.card)
                    .stroke(AppColors.cardBorder(colorSchemeContrast: contrast), lineWidth: 1)
            }
    }
}

/// Elevated main-window card surface with hairline border and subtle light-mode drop shadow.
struct AppCardSurface: ViewModifier {
    var radius: CGFloat = AppRadius.row
    var fill: Color = AppColors.cardBackground
    var borderColor: Color? = nil
    var borderWidth: CGFloat = 1

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: radius))
            .background(AppColors.cardBackground, in: RoundedRectangle(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .stroke(
                        borderColor ?? AppColors.cardBorder(colorSchemeContrast: contrast),
                        lineWidth: borderWidth
                    )
            }
            .shadow(
                color: .black.opacity(scheme == .dark || contrast == .increased ? 0 : 0.05),
                radius: 2,
                y: 1
            )
    }
}

extension View {
    func appCardSurface(
        radius: CGFloat = AppRadius.row,
        fill: Color = AppColors.cardBackground,
        borderColor: Color? = nil,
        borderWidth: CGFloat = 1
    ) -> some View {
        modifier(
            AppCardSurface(
                radius: radius,
                fill: fill,
                borderColor: borderColor,
                borderWidth: borderWidth
            )
        )
    }
}

/// Shared modal sheet header used by Settings, Onboarding, and tool sheets.
struct SheetHeader<TrailingActions: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailingActions: TrailingActions

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailingActions: () -> TrailingActions
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailingActions = trailingActions()
    }

    var body: some View {
        HStack(alignment: .top, spacing: AppSpacing.md) {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(title)
                    .font(.title2.weight(.semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            trailingActions
        }
    }
}

/// Compact pill badge for component readiness, counts, and status tags.
struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(AppTypography.statusLabel)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.primary)
            .padding(.horizontal, AppSpacing.sm)
            .padding(.vertical, 3)
            .background(color.opacity(AppColors.statusTintOpacity), in: RoundedRectangle(cornerRadius: AppRadius.badge))
    }
}

/// Neutral trailing overflow menu for job rows; must never inherit the window accent tint.
struct RowOverflowMenu<Content: View>: View {
    var help: String = "更多操作"
    @ViewBuilder let content: Content

    init(
        help: String = "更多操作",
        @ViewBuilder content: () -> Content
    ) {
        self.help = help
        self.content = content()
    }

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
                .frame(minWidth: AppControlMetrics.minimumHitTarget, minHeight: AppControlMetrics.minimumHitTarget)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .tint(.secondary)
        .frame(width: AppControlMetrics.minimumHitTarget)
        .frame(minHeight: AppControlMetrics.minimumHitTarget)
        .contentShape(Rectangle())
        .help(help)
        .accessibilityLabel("更多操作")
    }
}

/// Resolved button & badge presentation descriptor for a completed job row.
struct CompletedRowActionDescriptor: Equatable {
    let showsUnavailableBadge: Bool
    let revealsSecondaryActions: Bool
    let usesProminentOpenButton: Bool
    let isOpenButtonEnabled: Bool
}

struct CompletedRowActionPreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CompletedRowActionDescriptor] = [:]

    static func reduce(
        value: inout [UUID: CompletedRowActionDescriptor],
        nextValue: () -> [UUID: CompletedRowActionDescriptor]
    ) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

/// Pure visibility helper for hover-revealed secondary actions on completed job rows.
enum RowActionVisibility {
    static func revealsSecondaryActions(
        isPrimary: Bool,
        isHovered: Bool,
        isFocused: Bool,
        assistiveAccessActive: Bool
    ) -> Bool {
        isPrimary || isHovered || isFocused || assistiveAccessActive
    }

    static func resolveCompletedRowActions(
        isOutputUnavailable: Bool,
        isPrimaryCompleted: Bool,
        outputIsAvailable: Bool,
        isHovered: Bool,
        isFocused: Bool,
        assistiveAccessActive: Bool
    ) -> CompletedRowActionDescriptor {
        guard !isOutputUnavailable else {
            return CompletedRowActionDescriptor(
                showsUnavailableBadge: true,
                revealsSecondaryActions: false,
                usesProminentOpenButton: false,
                isOpenButtonEnabled: false
            )
        }
        let isPromotedPrimary = isPrimaryCompleted && outputIsAvailable
        let revealed = revealsSecondaryActions(
            isPrimary: isPromotedPrimary,
            isHovered: isHovered,
            isFocused: isFocused,
            assistiveAccessActive: assistiveAccessActive
        )
        return CompletedRowActionDescriptor(
            showsUnavailableBadge: false,
            revealsSecondaryActions: revealed,
            usesProminentOpenButton: isPromotedPrimary,
            isOpenButtonEnabled: outputIsAvailable
        )
    }
}

/// Rounded status callout container for warnings, notices, and recoverable errors.
struct InlineCallout<Content: View>: View {
    let color: Color
    @ViewBuilder let content: Content

    @Environment(\.colorSchemeContrast) private var contrast

    init(color: Color, @ViewBuilder content: () -> Content) {
        self.color = color
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, AppSpacing.md)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(AppColors.statusTintOpacity), in: RoundedRectangle(cornerRadius: AppRadius.row))
            .background(AppColors.cardBackground, in: RoundedRectangle(cornerRadius: AppRadius.row))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: AppRadius.row)
                        .stroke(AppColors.hairlineBorder(colorSchemeContrast: contrast), lineWidth: 1)
                }
            }
    }
}

/// Capsule chip button styling primitive for Composer settings.
struct SettingChip<LabelContent: View>: View {
    let isActive: Bool
    let isPlaceholder: Bool
    let isError: Bool
    let isLocked: Bool
    let action: () -> Void
    @ViewBuilder let label: LabelContent

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    init(
        isActive: Bool = false,
        isPlaceholder: Bool = false,
        isError: Bool = false,
        isLocked: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> LabelContent
    ) {
        self.isActive = isActive
        self.isPlaceholder = isPlaceholder
        self.isError = isError
        self.isLocked = isLocked
        self.action = action
        self.label = label()
    }

    private var effectiveHover: Bool {
        isHovered && !isLocked
    }

    var body: some View {
        Button {
            guard !isLocked else { return }
            action()
        } label: {
            label
                .font(AppTypography.chipLabel)
                .foregroundStyle(chipForeground)
                .padding(.horizontal, AppSpacing.md)
                .padding(.vertical, 6)
                .frame(minHeight: AppControlMetrics.minimumHitTarget)
                .background {
                    Capsule()
                        .fill(chipBackground)
                        .overlay {
                            Capsule()
                                .fill(Color.primary.opacity(effectiveHover && !isActive && !isError ? 0.035 : 0))
                        }
                }
                .overlay {
                    Capsule()
                        .stroke(chipBorder, lineWidth: 1)
                }
        }
        .buttonStyle(TactileSurfaceButtonStyle(pressedScale: 0.97, isLocked: isLocked))
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isHovered)
        .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isActive)
        .animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isError)
    }

    private var chipForeground: Color {
        if isError {
            return AppColors.danger
        }
        if isLocked || isPlaceholder {
            return .secondary
        }
        return .primary
    }

    private var chipBackground: Color {
        if isError {
            return AppColors.danger.opacity(effectiveHover ? 0.14 : AppColors.statusTintOpacity)
        }
        if isActive {
            return AppColors.accent.opacity(effectiveHover ? 0.10 : 0.06)
        }
        return AppColors.cardBackground
    }

    private var chipBorder: Color {
        if isError {
            return AppColors.danger
        }
        if isActive {
            return AppColors.accent.opacity(effectiveHover ? 0.42 : 0.28)
        }
        if effectiveHover {
            return Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.95 : 0.75)
        }
        return AppColors.hairlineBorder(colorSchemeContrast: contrast)
    }
}

/// Left-aligned wrapping flow layout for capsule chips and compact action buttons.
struct FlowLayout: Layout {
    var horizontalSpacing: CGFloat = AppSpacing.sm
    var verticalSpacing: CGFloat = AppSpacing.sm

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        guard !rows.isEmpty else { return .zero }

        var totalHeight: CGFloat = 0
        var widestRow: CGFloat = 0
        for (index, row) in rows.enumerated() {
            widestRow = max(widestRow, row.width)
            totalHeight += row.height
            if index > 0 {
                totalHeight += verticalSpacing
            }
        }
        let resolvedWidth = proposal.width ?? widestRow
        return CGSize(width: resolvedWidth, height: totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                let itemY = y + (row.height - item.size.height) / 2
                item.subview.place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()

        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let clampedWidth = maxWidth.isFinite ? min(natural.width, maxWidth) : natural.width
            let size = natural.width > clampedWidth
                ? subview.sizeThatFits(ProposedViewSize(width: clampedWidth, height: nil))
                : natural

            let nextWidth = current.items.isEmpty
                ? size.width
                : current.width + horizontalSpacing + size.width

            if !current.items.isEmpty && nextWidth > maxWidth {
                rows.append(current)
                current = Row(
                    items: [RowItem(subview: subview, size: size)],
                    width: size.width,
                    height: size.height
                )
            } else {
                current.items.append(RowItem(subview: subview, size: size))
                current.width = nextWidth
                current.height = max(current.height, size.height)
            }
        }

        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

/// Reusable copy action button that morphs `icon + label` into a green confirmation
/// state with blur-scale width adaptation and automatically resets after `resetDelay`.
struct AnimatedCopyButton: View {
    let title: String
    var copiedTitle: String = "已複製"
    var systemImage: String = "doc.on.doc"
    var controlSize: ControlSize = .regular
    var borderless: Bool = false
    var labelFont: Font? = nil
    var resetDelay: Duration = .milliseconds(1600)
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCopied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Group {
            if borderless {
                baseButton
                    .buttonStyle(.borderless)
            } else {
                baseButton
                    .buttonStyle(.bordered)
            }
        }
        .controlSize(controlSize)
        .fixedSize()
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private var baseButton: some View {
        Button {
            triggerCopy()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : systemImage)
                    .foregroundStyle(isCopied ? AnyShapeStyle(AppColors.success) : AnyShapeStyle(.primary))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))

                ZStack(alignment: .leading) {
                    Text(isCopied ? copiedTitle : title)
                        .font(labelFont)
                        .foregroundStyle(isCopied ? AnyShapeStyle(AppColors.success) : AnyShapeStyle(.primary))
                        .lineLimit(1)
                        .id(isCopied)
                        .transition(
                            AppMotion.transition(
                                .appBlurScale(radius: 3, scale: 0.97),
                                reduceMotion: reduceMotion
                            )
                        )
                }
            }
        }
        .accessibilityLabel(isCopied ? copiedTitle : title)
    }

    private func triggerCopy() {
        action()
        resetTask?.cancel()
        AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
            isCopied = true
        }
        let delay = resetDelay
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                isCopied = false
            }
        }
    }
}
