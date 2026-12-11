import CoreGraphics

/// 4pt-grid spacing scale used across the UI layer.
enum AppSpacing {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
    static let xxxl: CGFloat = 32
}

/// Standardized corner radii for UI containers and badges.
enum AppRadius {
    static let badge: CGFloat = 6
    static let row: CGFloat = 10
    static let card: CGFloat = 12
    static let composer: CGFloat = 14
}

/// Shared minimum target for compact icon actions; the glyph can remain small.
enum AppControlMetrics {
    static let minimumHitTarget: CGFloat = 28
}
