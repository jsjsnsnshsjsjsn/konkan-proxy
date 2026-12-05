//
//  ApexAgentWidgetBundle.swift
//  ApexAgentWidget
//
//  Live Activity for long agent runs. The main app writes a small JSON snapshot
//  into the app group (`LiveState/run.json`); the widget renders it, and the app
//  pushes updates with ActivityKit where available.
//

import WidgetKit
import SwiftUI
import ActivityKit

// MARK: - Attributes

struct AgentRunAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var phase: String
        var iteration: Int
        var maxIterations: Int
        var currentTool: String
        var progress: Double
        var startedAt: Date
        var headline: String
    }

    var runID: String
    var conversationTitle: String
}

// MARK: - Widget

@main
struct ApexAgentWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentRunLiveActivity()
        AgentStatusWidget()
    }
}

struct AgentRunLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentRunAttributes.self) { context in
            LockScreenView(context: context)
                .activityBackgroundTint(Color(hex: 0x0B0D10))
                .activitySystemActionForegroundColor(Color(hex: 0xE8C764))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text("\(context.state.iteration)/\(context.state.maxIterations)")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    } icon: {
                        Image(systemName: "sparkles")
                    }
                    .foregroundStyle(Color(hex: 0xE8C764))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.currentTool)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color(hex: 0x9BA3AE))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.headline)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(hex: 0xF5F6F7))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(value: context.state.progress)
                        .tint(Color(hex: 0xC9A227))
                }
            } compactLeading: {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color(hex: 0xE8C764))
            } compactTrailing: {
                ProgressView(value: context.state.progress)
                    .progressViewStyle(.circular)
                    .tint(Color(hex: 0x35D2C0))
            } minimal: {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color(hex: 0xE8C764))
            }
        }
    }
}

struct LockScreenView: View {
    let context: ActivityViewContext<AgentRunAttributes>

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color(hex: 0xC9A227).opacity(0.18)).frame(width: 38, height: 38)
                Image(systemName: "sparkles")
                    .font(.system(size: 16))
                    .foregroundStyle(Color(hex: 0xE8C764))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(context.state.headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xF5F6F7))
                    .lineLimit(1)
                Text("\(context.state.phase) · step \(context.state.iteration)/\(context.state.maxIterations) · \(context.state.currentTool)")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(hex: 0x9BA3AE))
                    .lineLimit(1)
                ProgressView(value: context.state.progress)
                    .tint(Color(hex: 0x35D2C0))
                    .scaleEffect(x: 1, y: 0.7)
            }
        }
        .padding(12)
    }
}

// MARK: - Home screen status widget

struct AgentStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AgentStatus", provider: StatusProvider()) { entry in
            StatusWidgetView(entry: entry)
                .containerBackground(Color(hex: 0x0B0D10), for: .widget)
        }
        .configurationDisplayName("ApexAgent")
        .description("Current run state and deliverables.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

struct StatusEntry: TimelineEntry {
    var date: Date
    var snapshot: RunSnapshot?
}

struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(StatusEntry(date: Date(), snapshot: RunSnapshot.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        let entry = StatusEntry(date: Date(), snapshot: RunSnapshot.read())
        // Refresh every 5 minutes when idle; the app reloads on run events.
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(300))))
    }
}

struct StatusWidgetView: View {
    let entry: StatusEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(hex: 0xE8C764))
                Text("ApexAgent")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xE8C764))
                Spacer()
                Circle()
                    .fill(entry.snapshot?.isActive == true ? Color(hex: 0x35D2C0) : Color(hex: 0x646C77))
                    .frame(width: 6, height: 6)
            }

            if let snapshot = entry.snapshot {
                Text(snapshot.headline)
                    .font(.system(size: family == .systemSmall ? 12 : 14, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xF5F6F7))
                    .lineLimit(2)
                Text(snapshot.phase)
                    .font(.system(size: 10))
                    .foregroundStyle(Color(hex: 0x9BA3AE))
                if family != .accessoryRectangular {
                    ProgressView(value: snapshot.progress)
                        .tint(Color(hex: 0xC9A227))
                }
            } else {
                Text("No active run")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(hex: 0xF5F6F7))
                Text("Open the app to start")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(hex: 0x9BA3AE))
            }
            Spacer(minLength: 0)
        }
        .padding(2)
    }
}
