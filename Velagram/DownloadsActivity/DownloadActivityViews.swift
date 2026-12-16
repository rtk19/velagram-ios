import SwiftUI
import UIKit

struct DownloadActivityCard: View {
    let state: DownloadActivityAttributes.ContentState
    var stale = false
    private var accent: Color { Color(red: state.red, green: state.green, blue: state.blue) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(state.activeCount > 1 ? "\(state.activeCount) downloads" : state.status, systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(accent).font(.caption.weight(.semibold))
                Spacer()
                DownloadActivityPercentage(fraction: state.fraction).font(.subheadline.bold()).foregroundStyle(.white)
            }
            ForEach(state.items.prefix(2)) { item in
                HStack(spacing: 10) {
                    DownloadActivityCover(filename: item.artwork).frame(width: 30, height: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        Text(item.detail).font(.caption2).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                        if let fraction = item.fraction { ProgressView(value: fraction).tint(accent) }
                        else { Text("Preparing…").font(.caption2).foregroundStyle(.white.opacity(0.5)) }
                    }
                }
            }
            HStack {
                Text(stale ? "Waiting for an update…" : (state.activeCount > 2 ? "+\(state.activeCount - 2) more · \(state.completedCount) finished" : state.status))
                Spacer()
                Text(state.speed).monospacedDigit()
            }.font(.caption2).foregroundStyle(.white.opacity(0.55))
        }.padding(12)
    }
}
struct DownloadActivityCover: View {
    let filename: String?
    var body: some View {
        GeometryReader { geometry in
            Group {
                if let filename, let url = DownloadActivityAssets.url(filename), let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    ZStack { Color.white.opacity(0.08); Image(systemName: "film").font(.caption).foregroundStyle(.white.opacity(0.65)) }
                }
            }.frame(width: geometry.size.width, height: geometry.size.height)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}
struct DownloadActivityPercentage: View {
    let fraction: Double?
    var body: some View {
        Text(fraction.map { "\(Int(min(1, max(0, $0)) * 100))%" } ?? "—").monospacedDigit()
    }
}

