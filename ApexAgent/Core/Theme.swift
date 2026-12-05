//
//  Theme.swift
//  ApexAgent
//
//  Luxury OLED dark design system. Every surface is a glass card on true
//  black, with a restrained brass/teal accent pair. All values are tokens so
//  the iPad and iPhone layouts stay visually identical.
//

import SwiftUI

enum Theme {

    // MARK: - Palette

    enum Palette {
        static let void        = Color(hex: 0x000000)           // OLED true black
        static let surface     = Color(hex: 0x0B0D10)
        static let surfaceRaised = Color(hex: 0x12151A)
        static let hairline    = Color.white.opacity(0.08)
        static let hairlineStrong = Color.white.opacity(0.14)

        static let brass       = Color(hex: 0xC9A227)           // primary accent
        static let brassSoft   = Color(hex: 0xE8C764)
        static let teal        = Color(hex: 0x35D2C0)           // live / running
        static let violet      = Color(hex: 0x8E7BFF)           // planning
        static let coral       = Color(hex: 0xFF6B6B)           // destructive
        static let amber       = Color(hex: 0xFFB454)           // approval
        static let success     = Color(hex: 0x4ADE80)

        static let textPrimary = Color(hex: 0xF5F6F7)
        static let textSecondary = Color(hex: 0x9BA3AE)
        static let textTertiary = Color(hex: 0x646C77)
    }

    // MARK: - Gradients

    enum Gradients {
        static let brass = LinearGradient(
            colors: [Palette.brassSoft, Palette.brass],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        static let aurora = LinearGradient(
            colors: [Palette.violet.opacity(0.55), Palette.teal.opacity(0.35), Palette.brass.opacity(0.25)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        static let cardSheen = LinearGradient(
            colors: [Color.white.opacity(0.07), Color.white.opacity(0.015)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: - Metrics

    enum Metrics {
        static let cardRadius: CGFloat = 22
        static let chipRadius: CGFloat = 12
        static let screenPadding: CGFloat = 20
        static let compactPadding: CGFloat = 12
        static let hairline: CGFloat = 1
        /// On iPad the chat column is constrained so prose stays readable.
        static let readableMaxWidth: CGFloat = 820
    }

    // MARK: - Typography

    enum Typography {
        static let display   = Font.system(size: 34, weight: .bold, design: .rounded)
        static let title     = Font.system(size: 24, weight: .semibold, design: .rounded)
        static let headline  = Font.system(size: 17, weight: .semibold)
        static let body      = Font.system(size: 16, weight: .regular)
        static let callout   = Font.system(size: 14, weight: .regular)
        static let caption   = Font.system(size: 12, weight: .medium)
        static let mono      = Font.system(size: 12.5, weight: .regular, design: .monospaced)
        static let monoSmall = Font.system(size: 11, weight: .regular, design: .monospaced)
    }

    // MARK: - Motion

    enum Motion {
        static let spring  = Animation.spring(response: 0.42, dampingFraction: 0.82)
        static let snappy  = Animation.spring(response: 0.28, dampingFraction: 0.9)
        static let gentle  = Animation.easeInOut(duration: 0.28)
    }
}

// MARK: - Reusable surfaces

/// The base glassmorphic card used across every screen.
struct GlassCard<Content: View>: View {
    var padding: CGFloat = 16
    var radius: CGFloat = Theme.Metrics.cardRadius
    var strokeOpacity: Double = 1.0
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.Palette.surface.opacity(0.86))
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Theme.Gradients.cardSheen)
                    }
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Theme.Palette.hairline.opacity(strokeOpacity), lineWidth: Theme.Metrics.hairline)
            }
    }
}

/// Pill-shaped label used for statuses, counts and model names.
struct StatusChip: View {
    enum Tone { case neutral, brass, teal, amber, coral, violet }

    let text: String
    var systemImage: String?
    var tone: Tone = .neutral

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 10, weight: .bold))
            }
            Text(text)
                .font(Theme.Typography.caption)
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(background, in: Capsule())
        .overlay(Capsule().strokeBorder(border, lineWidth: 1))
    }

    private var foreground: Color {
        switch tone {
        case .neutral: return Theme.Palette.textSecondary
        case .brass:   return Theme.Palette.brassSoft
        case .teal:    return Theme.Palette.teal
        case .amber:   return Theme.Palette.amber
        case .coral:   return Theme.Palette.coral
        case .violet:  return Theme.Palette.violet
        }
    }
    private var background: Color {
        switch tone {
        case .neutral: return Color.white.opacity(0.06)
        case .brass:   return Theme.Palette.brass.opacity(0.12)
        case .teal:    return Theme.Palette.teal.opacity(0.12)
        case .amber:   return Theme.Palette.amber.opacity(0.12)
        case .coral:   return Theme.Palette.coral.opacity(0.12)
        case .violet:  return Theme.Palette.violet.opacity(0.12)
        }
    }
    private var border: Color { background.opacity(1.6) }
}

/// Primary call-to-action button with brass gradient and press haptics.
struct ApexPrimaryButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Color.black.opacity(enabled ? 0.9 : 0.45))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.Gradients.brass)
                    .opacity(enabled ? 1 : 0.35)
            }
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Theme.Motion.snappy, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { Haptics.impact(.light) }
            }
    }
}

/// Quiet secondary button.
struct ApexSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(Theme.Palette.textPrimary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.12 : 0.06))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(Theme.Motion.snappy, value: configuration.isPressed)
    }
}

/// Destructive outline button (deny / delete).
struct ApexDestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Theme.Palette.coral)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.Palette.coral.opacity(configuration.isPressed ? 0.22 : 0.12))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.Palette.coral.opacity(0.35), lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(Theme.Motion.snappy, value: configuration.isPressed)
    }
}

/// Section header used inside settings-like screens.
struct ApexSectionHeader: View {
    let title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .bold))
                .tracking(1.3)
                .foregroundStyle(Theme.Palette.brass.opacity(0.9))
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Haptics and Color(hex:) live in Shared/SharedUI.swift so the share
// extension and widget can use the same tokens.
