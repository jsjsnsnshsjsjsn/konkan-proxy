//
//  SharedUI.swift
//  Shared
//
//  The only UI primitives shared by all three targets (app, share extension,
//  widget). Keep this file dependency-free and UIKit/SwiftUI-only so every
//  target can compile it without pulling in app services.
//

#if canImport(SwiftUI)
import SwiftUI

extension Color {
    /// 0xRRGGBB initialiser used by the design tokens in every target.
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}
#endif

#if canImport(UIKit)
import UIKit

/// Haptics, shared so the share extension feels native too.
enum Haptics {
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
#endif
