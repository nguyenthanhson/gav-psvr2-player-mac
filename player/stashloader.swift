// macOS refuses HEVC tagged hev1. A local file can be retagged on disk; a
// Stash stream is corrected as the bytes pass through, and the file on the
// server is never touched
import AVFoundation

private func rangeRequest(_ url: URL, _ range: String) -> URLRequest {
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
    return request
}

// MARK: - Reading the header

// Blocking reads over HTTP ranges: never use on the main thread
final class HTTPByteSource: ByteSource {
    private static let blockSize = 64 * 1024
    private let url: URL
    private let length: UInt64
    private var blocks: [UInt64: Data] = [:] // the header walk revisits the same spots

    init(url: URL) throws {
        self.url = url
        let (_, response) = try Self.fetch(rangeRequest(url, "0-1"))
        let contentRange = response.value(forHTTPHeaderField: "Content-Range")
        guard Self.accepts(status: response.statusCode, contentRange: contentRange, requestedOffset: 0),
              let total = contentRange.flatMap(Self.totalLength) else {
            throw StashError.server("no byte ranges (HTTP \(response.statusCode))")
        }
        length = total
    }

    static func totalLength(contentRange: String) -> UInt64? {
        contentRange.split(separator: "/").last.flatMap { UInt64($0) }
    }

    // A partial reply that starts where it was asked to: anything else would
    // put bytes (and the patched tag) at the wrong offset
    static func accepts(status: Int, contentRange: String?, requestedOffset: UInt64) -> Bool {
        status == 206 && contentRange?.hasPrefix("bytes \(requestedOffset)-") == true
    }

    func size() throws -> UInt64 { length }

    func read(at offset: UInt64, count: Int) throws -> Data {
        var out = Data()
        var pos = offset
        let end = min(length, offset + UInt64(count))
        while pos < end {
            let index = pos / UInt64(Self.blockSize)
            let data = try block(index)
            let from = Int(pos - index * UInt64(Self.blockSize))
            let take = min(data.count - from, Int(end - pos))
            guard take > 0 else { break }
            out += data.subdata(in: from..<from + take)
            pos += UInt64(take)
        }
        return out
    }

    private func block(_ index: UInt64) throws -> Data {
        if let data = blocks[index] { return data }
        let start = index * UInt64(Self.blockSize)
        let last = min(length, start + UInt64(Self.blockSize)) - 1
        let (data, response) = try Self.fetch(rangeRequest(url, "\(start)-\(last)"))
        guard Self.accepts(status: response.statusCode,
                           contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                           requestedOffset: start) else {
            throw StashError.server("bad range reply (HTTP \(response.statusCode))")
        }
        blocks[index] = data
        return data
    }

    private static func fetch(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let done = DispatchSemaphore(value: 0)
        var result: Result<(Data, HTTPURLResponse), StashError> = .failure(.badResponse)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let data, let response = response as? HTTPURLResponse {
                result = .success((data, response))
            } else if let error {
                result = .failure(.unreachable(error.localizedDescription))
            }
            done.signal()
        }.resume()
        done.wait()
        return try result.get()
    }
}

// MARK: - Serving the corrected bytes

// All delegate callbacks, AVFoundation's and URLSession's, run on one queue
final class RetagLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate {
    private struct Pending {
        let request: AVAssetResourceLoadingRequest
        let task: URLSessionDataTask
        var position: UInt64
    }

    private let url: URL
    private let length: UInt64
    private let tagOffsets: [UInt64]
    private let contentType: String
    private let queue = DispatchQueue(label: "stash.retag")
    private var pending: [Int: Pending] = [:]
    private var invalidated = false
    private lazy var session: URLSession = {
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        return URLSession(configuration: .ephemeral, delegate: self, delegateQueue: operations)
    }()

    init(url: URL, length: UInt64, tagOffsets: [UInt64], contentType: String) {
        self.url = url
        self.length = length
        self.tagOffsets = tagOffsets
        self.contentType = contentType
    }

    // AVFoundation holds the delegate weakly: keep the loader while playing
    func makeAsset() -> AVURLAsset {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.scheme = "stashhev" // an unknown scheme makes AVFoundation ask us
        let asset = AVURLAsset(url: parts.url!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    // The session retains its delegate until told otherwise
    func invalidate() {
        queue.async { [self] in
            invalidated = true
            // Whoever is still waiting for bytes has to be told
            for entry in pending.values {
                entry.request.finishLoading(with: URLError(.cancelled))
            }
            pending.removeAll()
            session.invalidateAndCancel()
        }
    }

    static func patch(_ data: inout Data, startingAt offset: UInt64, tagOffsets: [UInt64]) {
        let end = offset + UInt64(data.count)
        for tag in tagOffsets {
            for (i, byte) in "hvc1".utf8.enumerated() {
                let at = tag + UInt64(i)
                if at >= offset && at < end {
                    data[data.startIndex + Int(at - offset)] = byte
                }
            }
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        // AVFoundation may still ask after Stop; a task on an invalidated session throws
        guard !invalidated else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(length)
            info.isByteRangeAccessSupported = true
        }
        guard let wanted = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let start = UInt64(wanted.requestedOffset)
        let last = wanted.requestsAllDataToEndOfResource ? "" : "\(start + UInt64(wanted.requestedLength) - 1)"
        let task = session.dataTask(with: rangeRequest(url, "\(start)-\(last)"))
        pending[task.taskIdentifier] = Pending(request: request, task: task, position: start)
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel request: AVAssetResourceLoadingRequest) {
        for (id, entry) in pending where entry.request === request {
            pending[id] = nil
            entry.task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let entry = pending[dataTask.taskIdentifier] else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        guard HTTPByteSource.accepts(status: http?.statusCode ?? 0,
                                     contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
                                     requestedOffset: entry.position) else {
            print("[stash] bad range reply (HTTP \(http?.statusCode ?? 0))")
            pending[dataTask.taskIdentifier] = nil
            entry.request.finishLoading(with: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard var entry = pending[dataTask.taskIdentifier] else { return }
        var bytes = Data(data)
        Self.patch(&bytes, startingAt: entry.position, tagOffsets: tagOffsets)
        entry.request.dataRequest?.respond(with: bytes)
        entry.position += UInt64(bytes.count)
        pending[dataTask.taskIdentifier] = entry
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = pending.removeValue(forKey: task.taskIdentifier) else { return }
        if let error {
            entry.request.finishLoading(with: error)
        } else {
            entry.request.finishLoading()
        }
    }
}

// MARK: - How to open a scene's stream

enum StreamOpening {
    case direct
    case retag(RetagLoader)
    case unplayable(String)

    // Blocking: reads the header over the network for HEVC
    static func prepare(url: URL, videoCodec: String, contentType: String) -> StreamOpening {
        guard ["hevc", "h265"].contains(videoCodec.lowercased()) else { return .direct }
        do {
            let source = try HTTPByteSource(url: url)
            switch HEVTag.inspect(source: source) {
            case .notHev1:
                return .direct
            case .fixable(let offsets):
                return .retag(RetagLoader(url: url, length: try source.size(),
                                          tagOffsets: offsets, contentType: contentType))
            case .needsRemux(let why), .unreadable(let why):
                return .unplayable(why)
            }
        } catch {
            return .unplayable((error as? StashError)?.message ?? error.localizedDescription)
        }
    }
}
