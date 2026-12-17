import Foundation
import Network

struct TelegramByteRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
    var count: Int64 { end - start + 1 }
    static func parse(_ header: String?, size: Int64) throws -> TelegramByteRange {
        guard size > 0 else { throw TelegramError(code: 416, message: "This file has no readable content.") }
        guard let header else { return TelegramByteRange(start: 0, end: size - 1) }
        guard header.lowercased().hasPrefix("bytes="), !header.contains(",") else { throw invalid }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw invalid }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { throw invalid }
            return TelegramByteRange(start: max(0, size - suffix), end: size - 1)
        }
        guard let start = Int64(parts[0]), start >= 0, start < size else { throw invalid }
        let end: Int64
        if parts[1].isEmpty { end = size - 1 }
        else { guard let requested = Int64(parts[1]), requested >= start else { throw invalid }; end = min(requested, size - 1) }
        return TelegramByteRange(start: start, end: end)
    }
    private static var invalid: TelegramError { TelegramError(code: 416, message: "Requested file range is unavailable.") }
}

/// Closing a stream invalidates queued reads before asynchronous TDLib cleanup runs.
final class TelegramPlaybackDownloadOwner: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var closed = false
    var isClosed: Bool { lock.withLock { closed } }
    func close() { lock.withLock { closed = true } }
}

actor TelegramFileReader {
    static let prefetchBytes: Int64 = 16_777_216
    let transport: any TelegramTransport
    let fileID: Int
    let diagnostics: PlaybackDiagnostics?
    nonisolated let downloadOwner = TelegramPlaybackDownloadOwner()
    // TDLib's confirmed downloaded ranges remain readable while the server's
    // cache lease is held. Do not ask TDLib twice for every 256 KB HTTP write.
    private struct CachedSpan {
        let path: String
        let start: Int64
        let end: Int64 // exclusive
        let completed: Bool
    }
    private var cachedSpans: [CachedSpan] = []
    private var requestedStart: Int64 = 0
    private var requestedEnd: Int64 = 0
    private var lastReadOffset: Int64?
    private var recoveredMissingCache = false
    let bufferTimeout: TimeInterval
    private let downloads: TelegramDownloads?
    init(transport: any TelegramTransport, fileID: Int, bufferTimeout: TimeInterval = 90, diagnostics: PlaybackDiagnostics? = nil, downloads: TelegramDownloads? = nil) { self.transport = transport; self.fileID = fileID; self.bufferTimeout = bufferTimeout; self.diagnostics = diagnostics; self.downloads = downloads }
    func read(offset: Int64, count: Int) async throws -> Data {
        guard offset >= 0, count > 0 else { return Data() }
        let seek = lastReadOffset.map { abs(offset - $0) > Self.prefetchBytes / 4 } ?? true
        lastReadOffset = offset
        if let span = cachedSpans.last(where: { offset >= $0.start && offset < $0.end }),
           span.completed || span.end - offset >= Self.prefetchBytes / 4 {
            do {
                return try await Self.readCached(path: span.path, offset: offset, count: Int(min(Int64(count), span.end - offset)))
            } catch {
                // Cache metadata can outlive its backing file after relocation.
                // Re-enter the normal recovery path rather than serving holes.
                cachedSpans.removeAll { $0.path == span.path }
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        var waitingID: UUID?
        defer { if let waitingID { diagnostics?.endRead(waitingID) } }
        let deadline = Date().addingTimeInterval(bufferTimeout)
        var requested = false
        while Date() < deadline {
            try Task.checkCancellation()
            let json = try await transport.call("getFile", ["file_id": .integer(Int64(fileID))])
            guard let file = TelegramFile(json) else { throw TelegramError(code: -1, message: "Telegram file is unavailable.") }
            try Task.checkCancellation()
            diagnostics?.sample(file)
            let available: Int64
            if file.completed {
                available = max(0, file.size - offset)
            } else {
                let prefix = try await transport.call("getFileDownloadedPrefixSize", ["file_id": .integer(Int64(fileID)), "offset": .integer(offset)])
                available = min(max(0, prefix["size"].int64 ?? 0), max(0, file.size - offset))
            }
            if available > 0, !file.localPath.isEmpty {
                if waitingID != nil { diagnostics?.event("read_ready", ["offset": Double(offset), "wait_seconds": ProcessInfo.processInfo.systemUptime - started]) }
                let readCount = Int(min(Int64(count), available))
                guard let path = Self.readablePath(file.localPath) else {
                    diagnostics?.event("cache_path_missing", ["cached_bytes": Double(file.downloadedSize), "completed": file.completed ? 1 : 0])
                    guard !recoveredMissingCache else { throw TelegramError(code: -1, message: "The cached Telegram file is unavailable. Please retry this source.") }
                    recoveredMissingCache = true
                    // Only discard stale local metadata when no backing file exists.
                    _ = try await transport.call("deleteFile", ["file_id": .integer(Int64(fileID))])
                    requested = false
                    continue
                }
                if !file.completed, available < Self.prefetchBytes / 4, offset + available < file.size,
                   !file.downloading || offset < requestedStart || offset >= requestedEnd {
                    requestedStart = offset; requestedEnd = file.size
                    diagnostics?.event("prefetch", ["offset": Double(offset), "available": Double(available), "limit": 0])
                    try await requestDownload(offset: offset, priority: 16)
                }
                cachedSpans.removeAll { $0.path == path && $0.start >= offset && $0.end <= offset + available }
                cachedSpans.append(CachedSpan(path: path, start: offset, end: offset + available, completed: file.completed))
                if cachedSpans.count > 8 { cachedSpans.removeFirst(cachedSpans.count - 8) }
                return try await Self.readCached(path: path, offset: offset, count: readCount)
            }
            if waitingID == nil { waitingID = diagnostics?.beginRead(offset, count: count) }
            if (!requested && (seek || offset < requestedStart || offset >= requestedEnd)) || !file.downloading {
                diagnostics?.event("download_request", ["offset": Double(offset), "limit": 0, "active": file.downloading ? 1 : 0, "prefix_offset": Double(file.downloadOffset), "prefix_bytes": Double(file.downloadedPrefixSize)])
                try await requestDownload(offset: offset, priority: 32)
                requestedStart = offset; requestedEnd = file.size
                requested = true
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        diagnostics?.event("read_timeout", ["offset": Double(offset)])
        throw TelegramError(code: 408, message: "Telegram is taking too long to buffer this file. Check the connection and retry.")
    }
    private func requestDownload(offset: Int64, priority: Int64) async throws {
        let coordinator: TelegramDownloads
        if let downloads { coordinator = downloads } else { coordinator = await TelegramDownloads.shared }
        try await coordinator.requestPlaybackRange(transport: transport, fileID: fileID, offset: offset, limit: 0, priority: priority, owner: downloadOwner)
    }
    private nonisolated static func readCached(path: String, offset: Int64, count: Int) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            let bytes = try handle.read(upToCount: count) ?? Data()
            guard !bytes.isEmpty else { throw TelegramError(code: -1, message: "Telegram's downloaded file could not be read.") }
            return bytes
        }.value
    }
    nonisolated static func readablePath(_ path: String) -> String? {
        let manager = FileManager.default
        if manager.fileExists(atPath: path) { return path }
        // iOS can relocate an app container when updating/reinstalling a build.
        guard let marker = path.range(of: "/VelagramTelegram/") else { return nil }
        let suffix = String(path[marker.upperBound...])
        let root = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "VelagramTelegram").standardizedFileURL
        let candidate = root.appending(path: suffix).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/"), manager.fileExists(atPath: candidate.path) else { return nil }
        return candidate.path
    }

}

/// A loopback-only, randomly addressed HTTP byte-range endpoint. No media bytes
/// or Telegram credentials are exposed on Wi-Fi or sent to a remote proxy.
final class TelegramStreamServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Velagram.Telegram.stream")
    private let lock = NSLock()
    private var connections: [UUID: NWConnection] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let readBytes: @Sendable (Int64, Int) async throws -> Data
    private let host: String
    private var baseURL: URL?
    private var resources: [String: (Data, String)] = [:]
    private var fragments: [String: TelegramMP4Index] = [:]
    private var fragmentedURL: URL?
    private let diagnostics: PlaybackDiagnostics?
    private let size: Int64
    private let mime: String
    private let onFailure: @Sendable (String) -> Void
    private let stopDownload: @Sendable () -> Void
    private let token = UUID().uuidString + UUID().uuidString
    private var stopped = false
    private let cacheLease: CacheUsage.Lease

    init(transport: any TelegramTransport, media: TelegramMedia, networkSharing: Bool = false, localFile: URL? = nil, diagnostics: PlaybackDiagnostics? = nil, onFailure: @escaping @Sendable (String) -> Void = { _ in }) throws {
        guard let id = media.fileID, media.size > 0 else { throw TelegramError(code: -1, message: "Telegram did not provide a downloadable file size.") }
        self.cacheLease = try CacheUsage.shared.reader(resources: CacheUsage.resources(fileID: id, chatID: media.chatID, url: localFile))
        self.diagnostics = diagnostics
        let reader = TelegramFileReader(transport: transport, fileID: id, diagnostics: diagnostics)
        let owner = reader.downloadOwner
        stopDownload = {
            owner.close()
            Task { @MainActor in await TelegramDownloads.shared.endPlayback(transport: transport, fileID: id, owner: owner) }
        }
        if let localFile {
            readBytes = { offset, count in
                let handle = try FileHandle(forReadingFrom: localFile); defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset)); return try handle.read(upToCount: count) ?? Data()
            }
        } else { readBytes = { try await reader.read(offset: $0, count: $1) } }
        size = media.size
        if networkSharing {
            guard let address = LocalNetworkAddress.wifiIPv4() else { throw TelegramError(code: -1, message: "Connect this device and your TV to the same Wi-Fi network.") }
            host = address
        } else { host = "127.0.0.1" }
        self.onFailure = onFailure
        mime = media.mimeType.isEmpty ? (media.isVideo ? "video/mp4" : "application/octet-stream") : media.mimeType
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        listener = try NWListener(using: parameters)
    }
    func start(filename: String) async throws -> URL {
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { promise in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let port = self.listener.port { promise.resume(returning: port) }
                    else { promise.resume(throwing: TelegramError(code: -1, message: "Could not open the local media stream.")) }
                case .failed(let error): self.listener.stateUpdateHandler = nil; promise.resume(throwing: error)
                case .cancelled: self.listener.stateUpdateHandler = nil; promise.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
        let ext = (filename as NSString).pathExtension
        let safeExtension = ext.allSatisfy(\.isLetter) && ext.count < 12 ? ext : "mp4"
        let url = URL(string: "http://\(host):\(port.rawValue)/\(token)/stream.\(safeExtension)")!
        lock.withLock { baseURL = url }
        return url
    }
    private func accept(_ connection: NWConnection) {
        let id = UUID()
        let allowed = lock.withLock { if stopped { return false }; connections[id] = connection; return true }
        guard allowed else { connection.cancel(); return }
        connection.start(queue: queue)
        let task = Task { [weak self] in
            guard let self else { connection.cancel(); return }
            defer { connection.cancel(); self.lock.withLock { self.connections[id] = nil; self.tasks[id] = nil } }
            do { try await serve(connection, onDisconnect: { [weak self] in self?.lock.withLock { self?.tasks[id]?.cancel() } }) }
            catch let error as TelegramError { self.diagnostics?.event("stream_error", ["code": Double(error.code)]); self.onFailure(error.localizedDescription) }
            catch { self.diagnostics?.event(Task.isCancelled ? "range_cancelled" : "range_io_error", ["code": Double((error as NSError).code)]) }
        }
        lock.withLock { tasks[id] = task }
    }
    private func serve(_ connection: NWConnection, onDisconnect: @escaping @Sendable () -> Void) async throws {
        var header = Data()
        while header.range(of: Data("\r\n\r\n".utf8)) == nil {
            let chunk = try await receive(connection)
            guard !chunk.isEmpty, header.count + chunk.count <= 16_384 else { return }
            header.append(chunk)
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, complete, error in
            // VLC may send TCP FIN after its GET while continuing to read.
            // Closing the request direction does not cancel the response.
            if complete { self?.diagnostics?.event("request_half_closed") }
            if error != nil { onDisconnect() }
        }
        let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ").map(String.init)
        guard request.count >= 2, ["GET", "HEAD"].contains(request[0]), request[1].hasPrefix("/\(token)/") else {
            try await send(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: connection); return
        }
        if let resource = lock.withLock({ resources[request[1]] }) {
            let response = "HTTP/1.1 200 OK\r\nContent-Type: \(resource.1)\r\nContent-Length: \(resource.0.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            try await send(Data(response.utf8), to: connection)
            if request[0] != "HEAD" { try await send(resource.0, to: connection) }
            return
        }
        let path = request[1] as NSString
        let fragmentPrefix = path.deletingLastPathComponent + "/" + path.lastPathComponent.components(separatedBy: "_").first!
        if let index = lock.withLock({ fragments[fragmentPrefix] }),
           let number = Int((path.deletingPathExtension as NSString).lastPathComponent.components(separatedBy: "_").last ?? "") {
            do {
                let data = try await index.fragment(number) { [self] offset, count in try await readExactly(offset, count) }
                let response = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                try await send(Data(response.utf8), to: connection)
                if request[0] != "HEAD" { try await send(data, to: connection) }
            } catch {
                try await send(Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: connection)
            }
            return
        }
        guard request[1].hasPrefix("/\(token)/stream.") else {
            try await send(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: connection); return
        }
        let rangeHeader = lines.first { $0.lowercased().hasPrefix("range:") }.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        let range: TelegramByteRange
        do { range = try TelegramByteRange.parse(rangeHeader, size: size) }
        catch {
            try await send(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: connection); return
        }
        diagnostics?.event("http_range", ["start": Double(range.start), "end": Double(range.end), "head": request[0] == "HEAD" ? 1 : 0])
        let contentRange = rangeHeader == nil ? "" : "Content-Range: bytes \(range.start)-\(range.end)/\(size)\r\n"
        let response = "HTTP/1.1 \(rangeHeader == nil ? "200 OK" : "206 Partial Content")\r\nAccept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nContent-Type: \(mime)\r\nContent-Length: \(range.count)\r\n\(contentRange)Connection: close\r\n\r\n"
        try await send(Data(response.utf8), to: connection)
        guard request[0] != "HEAD" else { return }
        var offset = range.start
        while offset <= range.end {
            try Task.checkCancellation()
            let bytes = try await readBytes(offset, Int(min(262_144, range.end - offset + 1)))
            try await send(bytes, to: connection); diagnostics?.delivered(bytes.count); offset += Int64(bytes.count)
        }
    }
    private func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { promise in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, error in
                if let error { promise.resume(throwing: error) } else { promise.resume(returning: data ?? Data()) }
            }
        }
    }
    private func send(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (promise: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { promise.resume(throwing: error) } else { promise.resume() }
            })
        }
    }
    private func readExactly(_ offset: Int64, _ count: Int) async throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            try Task.checkCancellation()
            let bytes = try await readBytes(offset + Int64(data.count), min(count - data.count, 262_144))
            guard !bytes.isEmpty else { throw TelegramMP4Index.invalid }
            data += bytes
        }
        return data
    }

    func publishFragmentedMP4() async throws -> URL {
        if let existing = lock.withLock({ fragmentedURL }) { return existing }
        let index = try await TelegramMP4Index.read(size: size) { [self] offset, count in
            try await readExactly(offset, count)
        }
        let prefix = "mp4-" + UUID().uuidString
        guard let initURL = addResource(name: prefix + "-init.mp4", data: index.initialization, mimeType: "video/mp4") else {
            throw TelegramMP4Index.invalid
        }
        let durations = zip(index.boundaries.dropFirst(), index.boundaries).map { $0 - $1 }
        let target = Int(ceil(durations.max() ?? 1))
        var playlist = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-MAP:URI=\"\(initURL.absoluteString)\"\n"
        for (number, duration) in durations.enumerated() {
            let url = initURL.deletingLastPathComponent().appendingPathComponent("\(prefix)_\(number).m4s")
            playlist += "#EXTINF:\(String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), duration)),\n\(url.absoluteString)\n"
        }
        playlist += "#EXT-X-ENDLIST\n"
        guard let url = addResource(name: prefix + ".m3u8", data: Data(playlist.utf8), mimeType: "application/vnd.apple.mpegurl") else {
            throw TelegramMP4Index.invalid
        }
        lock.withLock {
            fragments[initURL.deletingLastPathComponent().appendingPathComponent(prefix).path] = index
            fragmentedURL = url
        }
        return url
    }

    func addResource(name: String, data: Data, mimeType: String) -> URL? {
        lock.withLock {
            guard let baseURL, !name.contains("/"), !name.contains("..") else { return nil }
            let url = baseURL.deletingLastPathComponent().appendingPathComponent(name)
            resources[url.path] = (data, mimeType)
            return url
        }
    }
    func stop() {
        let active = lock.withLock { () -> ([NWConnection], [Task<Void, Never>])? in
            guard !stopped else { return nil }
            stopped = true
            let values = (Array(connections.values), Array(tasks.values)); connections = [:]; tasks = [:]
            return values
        }
        guard let active else { return }
        stopDownload()
        active.0.forEach { $0.cancel() }; active.1.forEach { $0.cancel() }
        listener.cancel(); cacheLease.release()
    }
    deinit { stop() }
}

// The source remains a progressive file. Only the sample tables are read up
// front. Each HTTP request assembles one fragment from its original byte spans.
struct TelegramMP4Index: Sendable {
    struct Box {
        let type: String
        let body: Data
    }
    struct Sample: Sendable {
        let offset: Int64
        let size: Int
        let time: UInt64
        let duration: UInt32
        let composition: UInt32
        let sync: Bool
    }
    struct Track: Sendable {
        let id: UInt32
        let scale: UInt32
        let video: Bool
        let samples: [Sample]
    }

    let initialization: Data
    let tracks: [Track]
    let boundaries: [Double]
    static let invalid = URLError(.cannotDecodeContentData)

    static func read(size: Int64, bytes: @Sendable (Int64, Int) async throws -> Data) async throws -> Self {
        var offset: Int64 = 0
        var fileType: Data?
        var movie: Data?
        while offset <= size - 8, fileType == nil || movie == nil {
            try Task.checkCancellation()
            let header = try await bytes(offset, Int(min(16, size - offset)))
            let small = try number(header, 0)
            let type = String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self)
            let headerSize = small == 1 ? 16 : 8
            let length = small == 1 ? try wide(header, 8) : small == 0 ? UInt64(size - offset) : UInt64(small)
            guard length >= headerSize, length <= UInt64(size - offset) else { throw invalid }
            if type == "ftyp" || type == "moov" {
                guard length <= 32 * 1024 * 1024 else { throw invalid }
                let body = try await bytes(offset + Int64(headerSize), Int(length) - headerSize)
                guard body.count == Int(length) - headerSize else { throw invalid }
                if type == "ftyp" { fileType = box(type, body + Data("iso6".utf8)) } else { movie = body }
            }
            offset += Int64(length)
        }
        guard let fileType, let movie else { throw invalid }
        var tracks: [Track] = []
        var rebuilt = Data()
        for child in try boxes(movie) {
            switch child.type {
            case "mvex": throw invalid
            case "trak":
                let (track, metadata) = try parseTrack(child.body, fileSize: size)
                tracks.append(track)
                rebuilt += box("trak", metadata)
            case "mvhd": rebuilt += box(child.type, try clearingDuration(child.body, shortOffset: 16, longOffset: 24))
            default: rebuilt += box(child.type, child.body)
            }
        }
        guard let video = tracks.first(where: \.video), let last = video.samples.last,
              video.samples.first?.sync == true else { throw invalid }
        var boundaries: [Double] = [0]
        for sample in video.samples where sample.sync {
            let time = Double(sample.time) / Double(video.scale)
            if time - boundaries[boundaries.count - 1] >= 4 { boundaries.append(time) }
        }
        boundaries.append(Double(last.time + UInt64(last.duration)) / Double(video.scale))
        var defaults = Data()
        for track in tracks {
            defaults += box("trex", words([0, track.id, 1, 0, 0, 0]))
        }
        return Self(initialization: fileType + box("moov", rebuilt + box("mvex", defaults)),
                    tracks: tracks, boundaries: boundaries)
    }

    private static func parseTrack(_ data: Data, fileSize: Int64) throws -> (Track, Data) {
        let children = try boxes(data)
        let tkhd = try required("tkhd", children)
        let media = try boxes(required("mdia", children))
        let mdhd = try required("mdhd", media)
        let handler = try required("hdlr", media)
        let kind = String(decoding: handler.dropFirst(8).prefix(4), as: UTF8.self)
        guard ["vide", "soun", "sbtl", "text", "subt"].contains(kind) else { throw invalid }
        let scale = try number(mdhd, mdhd.first == 1 ? 20 : 12)
        let id = try number(tkhd, tkhd.first == 1 ? 20 : 12)
        guard scale > 0, id > 0 else { throw invalid }
        let minf = try boxes(required("minf", media))
        let tables = try boxes(required("stbl", minf))
        let description = try required("stsd", tables)
        guard try number(description, 4) == 1 else { throw invalid }
        let codec = String(decoding: description.dropFirst(12).prefix(4), as: UTF8.self)
        guard ["avc1", "avc3", "hvc1", "hev1", "mp4a", "ac-3", "ec-3", "tx3g"].contains(codec) else { throw invalid }
        let sizes = try required("stsz", tables)
        let count = Int(try number(sizes, 8))
        let fixedSize = try number(sizes, 4)
        guard count > 0, count <= 2_000_000 else { throw invalid }
        let durations = try expand(required("stts", tables), count: count)
        let composition = try tables.first(where: { $0.type == "ctts" }).map { try expand($0.body, count: count) }
        let sync = try tables.first(where: { $0.type == "stss" }).map { Set(try entries($0.body, stride: 4).map { try number($0, 0) }) }
        let mapping = try entries(required("stsc", tables), stride: 12)
        let wideOffsets = tables.first(where: { $0.type == "co64" })?.body
        let offsets = try entries(wideOffsets ?? required("stco", tables), stride: wideOffsets == nil ? 4 : 8)
        var samples: [Sample] = []
        var time: UInt64 = 0
        var map = 0
        guard !mapping.isEmpty, try number(mapping[0], 0) == 1 else { throw invalid }
        for (chunk, entry) in offsets.enumerated() {
            while map + 1 < mapping.count, try number(mapping[map + 1], 0) <= chunk + 1 { map += 1 }
            guard try number(mapping[map], 8) == 1 else { throw invalid }
            let start = try wideOffsets == nil ? UInt64(number(entry, 0)) : wide(entry, 0)
            guard start <= UInt64(fileSize) else { throw invalid }
            var offset = Int64(start)
            for _ in 0..<Int(try number(mapping[map], 4)) {
                let index = samples.count
                guard index < count else { throw invalid }
                let size = Int(fixedSize == 0 ? try number(sizes, 12 + index * 4) : fixedSize)
                guard size <= fileSize - offset else { throw invalid }
                samples.append(Sample(offset: offset, size: size, time: time, duration: durations[index],
                                      composition: composition?[index] ?? 0,
                                      sync: sync?.contains(UInt32(index + 1)) ?? true))
                offset += Int64(size)
                time += UInt64(durations[index])
            }
        }
        guard samples.count == count else { throw invalid }
        let empty = box("stsd", description) + box("stts", words([0, 0])) + box("stsc", words([0, 0]))
            + box("stsz", words([0, 0, 0])) + box("stco", words([0, 0]))
        let newMinf = replace(minf, type: "stbl", body: empty)
        let emptyMediaHeader = try clearingDuration(mdhd, shortOffset: 16, longOffset: 24)
        let newMedia = media.reduce(into: Data()) { result, child in
            let body = child.type == "minf" ? newMinf : child.type == "mdhd" ? emptyMediaHeader : child.body
            result += box(child.type, body)
        }
        let emptyTrackHeader = try clearingDuration(tkhd, shortOffset: 20, longOffset: 28)
        let newTrack = children.reduce(into: Data()) { result, child in
            let body = child.type == "mdia" ? newMedia : child.type == "tkhd" ? emptyTrackHeader : child.body
            result += box(child.type, body)
        }
        return (Track(id: id, scale: scale, video: kind == "vide", samples: samples), newTrack)
    }

    func fragment(_ index: Int, bytes: @Sendable (Int64, Int) async throws -> Data) async throws -> Data {
        guard index >= 0, index < boundaries.count - 1 else { throw Self.invalid }
        let begin = boundaries[index], end = boundaries[index + 1]
        let groups = tracks.compactMap { track -> (Track, ArraySlice<Sample>)? in
            let from = Self.lowerBound(track.samples, time: begin * Double(track.scale))
            let to = index == boundaries.count - 2 ? track.samples.count :
                Self.lowerBound(track.samples, time: end * Double(track.scale))
            return from < to ? (track, track.samples[from..<to]) : nil
        }
        func header(offset: Int) -> Data {
            var offset = offset
            var body = Self.box("mfhd", Self.words([0, UInt32(index + 1)]))
            for (track, samples) in groups {
                let time = samples.first!.time
                let tfhd = Self.box("tfhd", Self.words([0x020000, track.id]))
                let tfdt = Self.box("tfdt", Self.words([0x01000000, UInt32(time >> 32), UInt32(truncatingIfNeeded: time)]))
                var run = Self.words([0x01000F01, UInt32(samples.count), UInt32(offset)])
                for sample in samples {
                    run += Self.words([sample.duration, UInt32(sample.size), sample.sync ? 0x02000000 : 0x01010000, sample.composition])
                    offset += sample.size
                }
                body += Self.box("traf", tfhd + tfdt + Self.box("trun", run))
            }
            return Self.box("moof", body)
        }
        let payloadSize = groups.reduce(0) { total, group in total + group.1.reduce(0) { $0 + $1.size } }
        guard payloadSize < 64 * 1024 * 1024 else { throw Self.invalid }
        let moof = header(offset: header(offset: 0).count + 8)
        // Audio and video chunks are generally interleaved on disk. Read them
        // in file order, then write each sample into its track's fragment run.
        var outputOffset = 0
        let reads = groups.flatMap { _, samples in
            samples.map { sample in
                defer { outputOffset += sample.size }
                return (sample: sample, output: outputOffset)
            }
        }.sorted { $0.sample.offset < $1.sample.offset }
        var payload = Data(count: payloadSize)
        var cursor = 0
        while cursor < reads.count {
            try Task.checkCancellation()
            let begin = cursor
            let offset = reads[cursor].sample.offset
            var end = offset + Int64(reads[cursor].sample.size)
            cursor += 1
            while cursor < reads.count {
                let next = reads[cursor].sample
                guard next.offset <= end + 4096, next.offset + Int64(next.size) - offset <= 262_144 else { break }
                end = max(end, next.offset + Int64(next.size))
                cursor += 1
            }
            let data = try await bytes(offset, Int(end - offset))
            guard data.count == end - offset else { throw Self.invalid }
            for read in reads[begin..<cursor] {
                let source = Int(read.sample.offset - offset)
                payload.replaceSubrange(read.output..<(read.output + read.sample.size),
                                        with: data[source..<(source + read.sample.size)])
            }
        }
        return moof + Self.box("mdat", payload)
    }

    private static func lowerBound(_ samples: [Sample], time: Double) -> Int {
        var low = 0, high = samples.count
        while low < high {
            let middle = (low + high) / 2
            if Double(samples[middle].time) < time - 0.0001 { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func clearingDuration(_ data: Data, shortOffset: Int, longOffset: Int) throws -> Data {
        let long = data.first == 1
        let offset = long ? longOffset : shortOffset
        let count = long ? 8 : 4
        guard offset + count <= data.count else { throw invalid }
        var result = data
        result.resetBytes(in: offset..<(offset + count))
        return result
    }

    private static func replace(_ boxes: [Box], type: String, body: Data) -> Data {
        boxes.reduce(into: Data()) { $0 += box($1.type, $1.type == type ? body : $1.body) }
    }
    private static func required(_ name: String, _ boxes: [Box]) throws -> Data {
        guard let value = boxes.first(where: { $0.type == name }) else { throw invalid }
        return value.body
    }
    private static func entries(_ data: Data, stride: Int) throws -> [Data] {
        let count = Int(try number(data, 4))
        guard count <= (data.count - 8) / stride else { throw invalid }
        return (0..<count).map { data.subdata(in: (8 + $0 * stride)..<(8 + ($0 + 1) * stride)) }
    }
    private static func expand(_ data: Data, count: Int) throws -> [UInt32] {
        var result: [UInt32] = []
        result.reserveCapacity(count)
        for entry in try entries(data, stride: 8) {
            let repetitions = Int(try number(entry, 0))
            guard repetitions <= count - result.count else { throw invalid }
            result.append(contentsOf: repeatElement(try number(entry, 4), count: repetitions))
        }
        guard result.count == count else { throw invalid }
        return result
    }
    private static func boxes(_ data: Data) throws -> [Box] {
        var result: [Box] = []
        var cursor = 0
        while cursor < data.count {
            let length = Int(try number(data, cursor))
            guard length >= 8, length <= data.count - cursor else { throw invalid }
            let type = String(decoding: data[(cursor + 4)..<(cursor + 8)], as: UTF8.self)
            result.append(Box(type: type, body: data.subdata(in: (cursor + 8)..<(cursor + length))))
            cursor += length
        }
        return result
    }
    private static func number(_ data: Data, _ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= data.count - 4 else { throw invalid }
        return data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }
    private static func wide(_ data: Data, _ offset: Int) throws -> UInt64 {
        (UInt64(try number(data, offset)) << 32) | UInt64(try number(data, offset + 4))
    }
    private static func words(_ values: [UInt32]) -> Data {
        var result = Data()
        for value in values {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { result.append(contentsOf: $0) }
        }
        return result
    }
    private static func box(_ type: String, _ body: Data) -> Data {
        words([UInt32(body.count + 8)]) + Data(type.utf8) + body
    }
}
