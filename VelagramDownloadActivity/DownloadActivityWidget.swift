import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

@main struct VelagramDownloadActivityBundle: WidgetBundle {
    var body: some Widget { VelagramDownloadActivity() }
}
struct VelagramDownloadActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            DownloadActivityCard(state: context.state, stale: context.isStale)
                .activityBackgroundTint(Color(red: 0.055, green: 0.065, blue: 0.085))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "velagram://downloads"))
        } dynamicIsland: { context in
            let state = context.state
            let accent = Color(red: state.red, green: state.green, blue: state.blue)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { DownloadActivityCover(filename: state.items.first?.artwork).frame(width: 34, height: 46) }
                DynamicIslandExpandedRegion(.trailing) { DownloadActivityPercentage(fraction: state.fraction).font(.title3.bold()).foregroundStyle(accent) }
                DynamicIslandExpandedRegion(.center) {
                    Text(state.activeCount > 1 ? "\(state.activeCount) downloads" : state.items.first?.title ?? state.status)
                        .font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(state.items.first?.detail ?? state.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView(value: state.fraction ?? 0).tint(accent)
                        HStack {
                            Text(state.items.count > 1 ? state.items[1].title : (context.isStale ? "Waiting for an update…" : state.status)).lineLimit(1)
                            Spacer()
                            Text(state.speed).monospacedDigit()
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(accent)
                    if state.activeCount > 1 { Text("\(state.activeCount)").font(.caption2.bold()) }
                }
            } compactTrailing: {
                DownloadActivityPercentage(fraction: state.fraction).font(.caption.bold()).frame(width: 38)
            } minimal: {
                ZStack {
                    Circle().stroke(accent.opacity(0.25), lineWidth: 2)
                    Circle().trim(from: 0, to: state.fraction ?? 0).stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                    Image(systemName: "arrow.down").font(.system(size: 9, weight: .bold))
                }.padding(3)
            }.keylineTint(accent).widgetURL(URL(string: "velagram://downloads"))
        }
    }
}
