//
//  ApprovalModalView.swift
//  ApexAgent
//
//  The human-in-the-loop gate. Shows exactly what will happen, the named
//  target, the blast radius, and the raw payload. Deny is always one tap and
//  never requires a reason; approve requires a deliberate press.
//

import SwiftUI

struct ApprovalModalView: View {

    let request: ApprovalRequest
    var onDecision: (Bool, String?) -> Void

    @State private var showPayload = false
    @State private var denyReason = ""
    @State private var showDenyField = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            summaryCard

            if let target = request.target {
                detailRow(icon: "target", label: "Target", value: target)
            }
            if let cost = request.estimatedUSD {
                detailRow(icon: "creditcard", label: "Estimated cost",
                          value: String(format: "$%.3f", cost))
            }

            payloadDisclosure

            if showDenyField {
                TextField("Reason (optional)", text: $denyReason, axis: .vertical)
                    .overlay(alignment: .topLeading) {
                        if denyReason.isEmpty {
                            Text("Why? Helps the agent pick a different approach.")
                                .font(Theme.Typography.callout)
                                .foregroundStyle(Theme.Palette.textTertiary)
                                .padding(.top, 12)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .font(Theme.Typography.callout)
                    .lineLimit(1...3)
                    .padding(11)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button {
                    if showDenyField {
                        onDecision(false, denyReason.isEmpty ? nil : denyReason)
                    } else {
                        withAnimation(Theme.Motion.snappy) { showDenyField = true }
                        Haptics.selection()
                    }
                } label: {
                    Label(showDenyField ? L10n.deny : "Deny…", systemImage: "hand.raised.slash")
                }
                .buttonStyle(ApexDestructiveButtonStyle())

                Button {
                    onDecision(true, nil)
                } label: {
                    Label(L10n.approve, systemImage: "checkmark.shield.fill")
                }
                .buttonStyle(ApexPrimaryButtonStyle())
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.Palette.surfaceRaised)
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(riskColor.opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: riskIcon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(riskColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.approvalTitle.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(riskColor)
                Text(request.title)
                    .font(Theme.Typography.title)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(2)
            }
            Spacer()
        }
    }

    private var summaryCard: some View {
        GlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(request.summary)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    StatusChip(text: request.risk.title,
                               systemImage: "shield.lefthalf.filled",
                               tone: request.risk == .destructive ? .coral
                                     : (request.risk == .external ? .amber : .teal))
                    StatusChip(text: request.toolName, systemImage: "wrench.and.screwdriver", tone: .neutral)
                }
            }
        }
    }

    private var payloadDisclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(Theme.Motion.snappy) { showPayload.toggle() }
                Haptics.selection()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 10))
                    Text(L10n.approvalDetails)
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(showPayload ? 0 : -90))
                }
                .foregroundStyle(Theme.Palette.textSecondary)
            }
            .buttonStyle(.plain)

            if showPayload {
                ScrollView {
                    Text(request.details)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color(hex: 0xC8D2DC))
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                .environment(\.layoutDirection, .leftToRight)
            }
        }
    }

    private func detailRow(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 18)
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.textTertiary)
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }

    private var riskColor: Color {
        switch request.risk {
        case .read: return Theme.Palette.teal
        case .write: return Theme.Palette.brassSoft
        case .external: return Theme.Palette.amber
        case .destructive: return Theme.Palette.coral
        }
    }

    private var riskIcon: String {
        switch request.risk {
        case .read: return "eye"
        case .write: return "square.and.pencil"
        case .external: return "arrow.up.forward.app"
        case .destructive: return "exclamationmark.triangle.fill"
        }
    }
}
