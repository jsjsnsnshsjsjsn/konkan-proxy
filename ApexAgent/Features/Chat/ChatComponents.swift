//
//  ChatComponents.swift
//  ApexAgent
//
//  Small view types used by ChatView: plan rail, tool activity rows, thinking
//  disclosure, empty state and the pre-flight cost sheet.
//

import SwiftUI

// MARK: - Plan rail

struct PlanRail: View {

    let plan: AgentPlan
    let progress: Double

    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(Theme.Motion.snappy) { expanded.toggle() }
                Haptics.selection()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Theme.Palette.violet)
                    Text(plan.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Text("\(plan.completedCount)/\(plan.steps.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.Palette.textTertiary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.07))
                    Capsule()
                        .fill(Theme.Gradients.aurora)
                        .frame(width: max(4, geometry.size.width * progress))
                        .animation(Theme.Motion.spring, value: progress)
                }
            }
            .frame(height: 4)

            if expanded {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(plan.steps) { step in
                        HStack(alignment: .top, spacing: 9) {
                            stepIcon(step.status)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(step.summary)
                                    .font(.system(size: 12))
                                    .foregroundStyle(step.status == .pending
                                                     ? Theme.Palette.textTertiary
                                                     : Theme.Palette.textSecondary)
                                    .strikethrough(step.status == .done, color: Theme.Palette.textTertiary)
                                if let tool = step.expectedTool {
                                    Text(tool)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(Theme.Palette.brass.opacity(0.65))
                                }
                            }
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if plan.riskLevel != .safe {
                StatusChip(text: plan.riskLevel.displayName,
                           systemImage: "exclamationmark.shield",
                           tone: plan.riskLevel == .destructive ? .coral : .amber)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.Palette.violet.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.Palette.violet.opacity(0.18), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func stepIcon(_ status: PlanStep.Status) -> some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.Palette.success)
        case .active:
            ProgressView().controlSize(.mini).tint(Theme.Palette.teal)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.Palette.coral)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 11))
                .foregroundStyle(Theme.Palette.textTertiary)
        case .pending:
            Circle()
                .strokeBorder(Theme.Palette.textTertiary.opacity(0.5), lineWidth: 1)
                .frame(width: 9, height: 9)
                .padding(.top, 2)
        }
    }
}

// MARK: - Tool activity

struct ToolActivityRow: View {

    let activity: AgentEngine.ToolActivity
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(Theme.Motion.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 9) {
                    icon
                    VStack(alignment: .leading, spacing: 1) {
                        Text(activity.toolName)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textSecondary)
                        Text(activity.summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .lineLimit(expanded ? nil : 1)
                    }
                    Spacer()
                    if let duration = activity.duration {
                        Text(String(format: "%.1fs", duration))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                    if !activity.detail.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded, !activity.detail.isEmpty {
                Text(activity.detail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(12)
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    .environment(\.layoutDirection, .leftToRight)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 9)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var icon: some View {
        switch activity.phase {
        case .running:
            ProgressView().controlSize(.mini).tint(Theme.Palette.teal)
        case .awaiting:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 10))
                .foregroundStyle(Theme.Palette.amber)
        case .success:
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 10))
                .foregroundStyle(Theme.Palette.success)
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(Theme.Palette.coral)
        case .denied:
            Image(systemName: "hand.raised.slash.fill")
                .font(.system(size: 10))
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }
}

// MARK: - Thinking

struct ThinkingDisclosure: View {

    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(Theme.Motion.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.system(size: 10))
                    Text(L10n.thinking)
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                }
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .buttonStyle(.plain)

            if expanded {
                Text(text)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(20)
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Theme.Palette.hairlineStrong).frame(width: 1)
                    }
            }
        }
    }
}

// MARK: - Empty state

struct EmptyStateView: View {

    var onSuggestion: (String) -> Void

    struct Suggestion: Identifiable {
        var id: String { title }
        var icon: String
        var title: String
        var prompt: String
    }

    private let suggestions: [Suggestion] = [
        Suggestion(icon: "doc.text.magnifyingglass", title: "ڕاپۆرتی بازاڕ",
                   prompt: "گەڕان بکە لەسەر بازاڕی ئۆتۆمبێل لە عێراق و ڕاپۆرتێکی PDF دروست بکە"),
        Suggestion(icon: "photo.stack", title: "شیکاری بەکۆمەڵ",
                   prompt: "٣٠ وێنە و ١٥ ڤیدیۆ پشکنین بکە و پوختەیەک بدۆزەرەوە"),
        Suggestion(icon: "chevron.left.forwardslash.chevron.right", title: "کۆد و ئایپا",
                   prompt: "پرۆژەیەکی SwiftUI دروست بکە و .ipa بنیاد بنێ"),
        Suggestion(icon: "tablecells", title: "خشتەی ئێکسڵ",
                   prompt: "داتاکان بکە بە فایلی xlsx لەگەڵ فۆرمولەکان")
    ]

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 9) {
                Image(systemName: "sparkles")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Theme.Gradients.brass)
                Text("ApexAgent")
                    .font(Theme.Typography.display)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text("ئاژەنتێکی سەربەخۆ بۆ کارەکانت")
                    .font(Theme.Typography.callout)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }

            VStack(spacing: 9) {
                ForEach(suggestions) { suggestion in
                    Button {
                        onSuggestion(suggestion.prompt)
                        Haptics.selection()
                    } label: {
                        HStack(spacing: 11) {
                            Image(systemName: suggestion.icon)
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.Palette.brassSoft)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.Palette.textPrimary)
                                Text(suggestion.prompt)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Theme.Palette.textTertiary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(0.035))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Theme.Palette.hairline, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: 520)
    }
}

// MARK: - Cost estimate sheet

struct CostEstimateSheet: View {

    let estimate: BatchEstimate
    let imageCount: Int
    let videoCount: Int
    let fileCount: Int
    let model: String

    var onConfirm: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.estimatedCost)
                        .font(Theme.Typography.title)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text("\(imageCount) images · \(videoCount) videos · \(fileCount) files")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(estimate.formattedRange)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.Palette.brassSoft)
                    Text(model)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
            }

            GlassCard(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    row("Input tokens", "\(estimate.inputTokens.formatted())")
                    row("Output tokens", "\(estimate.outputTokens.formatted())")
                    ForEach(Array(estimate.breakdown.keys.sorted()), id: \.self) { key in
                        row(key.capitalized, "\(estimate.breakdown[key]?.formatted() ?? "0")")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(estimate.notes, id: \.self) { note in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.Palette.textTertiary)
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button(L10n.cancel, action: onCancel)
                    .buttonStyle(ApexSecondaryButtonStyle())
                Button(L10n.runAnyway, action: onConfirm)
                    .buttonStyle(ApexPrimaryButtonStyle())
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.Palette.surfaceRaised)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.Palette.textPrimary)
        }
    }
}
