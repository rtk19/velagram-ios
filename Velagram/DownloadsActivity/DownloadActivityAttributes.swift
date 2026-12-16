import ActivityKit
import Foundation
import CryptoKit

struct DownloadActivityItem: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var detail: String
    var received: Int64
    var total: Int64
    var fraction: Double?
    var artwork: String?
}
struct DownloadActivityAttributes: ActivityAttributes {
    var sessionID: String
    struct ContentState: Codable, Hashable, Sendable {
        var items: [DownloadActivityItem]
        var activeCount: Int
        var completedCount: Int
        var fraction: Double?
        var speed: String
        var status: String
        var red: Double
        var green: Double
        var blue: Double
    }
    static func progress(_ items: [DownloadActivityItem]) -> Double? {
        guard !items.isEmpty, items.allSatisfy({ $0.fraction != nil }) else { return nil }
        let weights = items.map { Double(max(1, $0.total)) }
        return min(1, max(0, zip(items, weights).reduce(0) { $0 + min(1, max(0, $1.0.fraction ?? 0)) * $1.1 } / weights.reduce(0, +)))
    }
}
enum DownloadActivityAssets {
    static func itemID(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    static func artworkFilename(_ itemID: String) -> String {
        SHA256.hash(data: Data(itemID.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() + ".jpg"
    }
    static let group = "group.com.refael.Velagram.downloads"
    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("DownloadArtwork", isDirectory: true)
    }
    static func url(_ filename: String) -> URL? {
        guard filename == (filename as NSString).lastPathComponent, filename.hasSuffix(".jpg") else { return nil }
        return directory?.appendingPathComponent(filename)
    }
}
