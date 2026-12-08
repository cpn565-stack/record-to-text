import AppKit
import SwiftUI

/// Centralized color tokens for the macOS app UI layer.
enum AppColors {
    /// Brand accent aligned with the indigo AppIcon; macOS supplies Light/Dark/High-Contrast variants.
    static let accent = Color(nsColor: .systemIndigo)

    static let success = Color.green
    static let warning = Color.orange
    static let danger = Color.red
    static let neutral = Color.secondary

    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let canvas = Color(nsColor: NSColor(name: "RecordToTextCanvas") { appearance in
        let match = appearance.bestMatch(from: [
            .aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua
        ])
        switch match {
        case .aqua:
            return NSColor(white: 0.955, alpha: 1)
        default:
            return .windowBackgroundColor
        }
    })
    static let cardBackground = Color(nsColor: .controlBackgroundColor)
    static let insetSurface = Color(nsColor: .textBackgroundColor).opacity(0.65)

    static func cardBorder(colorSchemeContrast: ColorSchemeContrast = .standard) -> Color {
        let opacity = colorSchemeContrast == .increased ? 0.9 : 0.35
        return Color(nsColor: .separatorColor).opacity(opacity)
    }

    static func hairlineBorder(colorSchemeContrast: ColorSchemeContrast = .standard) -> Color {
        let opacity = colorSchemeContrast == .increased ? 0.9 : 0.5
        return Color(nsColor: .separatorColor).opacity(opacity)
    }

    static let statusTintOpacity: Double = 0.09
    static let activeRowTintOpacity: Double = 0.05
}

extension View {
    /// Applies a subtle material surface on macOS 14+; converged to a single branch
    /// until native glass is adopted under a future macOS 26 SDK target.
    func adaptiveGlassSurface<S: Shape>(in shape: S) -> some View {
        self.background(.regularMaterial, in: shape)
    }
}
