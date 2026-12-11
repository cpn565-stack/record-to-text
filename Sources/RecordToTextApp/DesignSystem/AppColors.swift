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
    static let insetSurface = Color(nsColor: .textBackgroundColor)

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

/// Materials belong to controls and chrome. Content surfaces stay opaque.
enum AppSurfacePolicy {
    static func usesOpaqueBackground(reduceTransparency: Bool, contrast: ColorSchemeContrast) -> Bool {
        reduceTransparency || contrast == .increased
    }
}

private struct AdaptiveMaterialSurface<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.background {
            if AppSurfacePolicy.usesOpaqueBackground(reduceTransparency: reduceTransparency, contrast: contrast) {
                shape.fill(AppColors.cardBackground)
            } else {
                shape.fill(.regularMaterial)
            }
        }
    }
}

extension View {
    /// macOS 14 material with an opaque accessibility fallback. No Liquid Glass API is required.
    func adaptiveGlassSurface<S: Shape>(in shape: S) -> some View {
        modifier(AdaptiveMaterialSurface(shape: shape))
    }
}
