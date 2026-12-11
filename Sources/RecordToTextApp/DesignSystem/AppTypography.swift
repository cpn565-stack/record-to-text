import SwiftUI

/// Typography hierarchy for main window, job rows, and sheets.
enum AppTypography {
    static let workspaceTitle: Font = .title.weight(.semibold)
    static let activeJobTitle: Font = .title2.weight(.semibold)
    static let sectionTitle: Font = .headline
    static let rowTitle: Font = .body.weight(.semibold)
    static let rowMeta: Font = .callout
    static let rowSecondary: Font = .callout
    static let warning: Font = .callout
    static let statusLabel: Font = .callout.weight(.medium)
    static let chipLabel: Font = .callout.weight(.medium)
    static let numericMeta: Font = .callout.monospacedDigit()
    static let numericCaption: Font = .callout.monospacedDigit()
    static let monoDetail: Font = .caption.monospaced()
}
