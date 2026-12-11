import Foundation

// Where the MP4 header is read from: a file, or a Stash stream (range requests)
protocol ByteSource {
    func size() throws -> UInt64
    // Up to `count` bytes; shorter only at the end
    func read(at offset: UInt64, count: Int) throws -> Data
}

private struct FileByteSource: ByteSource {
    let handle: FileHandle
    func size() throws -> UInt64 { try handle.seekToEnd() }
    func read(at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
}

// hev1 → hvc1 retag. AVFoundation refuses HEVC tagged hev1, yet many such
// files already carry the VPS/SPS/PPS in the track header (hvcC box), i.e.
// they are hvc1 in everything but the label. The fix is 4 bytes in the sample
// description; the media data is untouched. Swift port of tools/tag-hvc1 —
// stricter: the VPS has to be present too.
//
// The player never edits a file on its own: the user confirms with the H key
// (see AppDelegate.fixHEV1). `tools/tag-hvc1 -r <file>` reverts it.

enum HEVTag {
    struct Failure: Error {
        let message: String
    }

    enum Inspection {
        case fixable([UInt64])   // file offsets of the 4-byte tags to rewrite
        case notHev1             // nothing to do (or no HEVC track at all)
        case needsRemux(String)  // hev1 whose parameter sets live only in the stream
        case unreadable(String)
    }

    private struct Entry {
        let type: String
        let offset: UInt64
        let size: UInt64
        var tagOffset: UInt64 { offset + 4 }  // the 4-char sample-entry tag follows the size
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]

    // MARK: - Public

    // Reads only box headers and the sample descriptions: fast even for an
    // 8K file on a slow external disk, but still call it off the main thread
    static func inspect(_ url: URL) -> Inspection {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return .unreadable("cannot open the file")
        }
        defer { try? fh.close() }
        return inspect(source: FileByteSource(handle: fh))
    }

    static func inspect(source: ByteSource) -> Inspection {
        do {
            let size = try source.size()
            let hev1 = try findEntries(source, start: 0, end: size).filter { $0.type == "hev1" }
            if hev1.isEmpty {
                return .notHev1
            }
            for entry in hev1 {
                if let problem = try missingParameterSets(source, entry) {
                    return .needsRemux(problem)
                }
            }
            return .fixable(hev1.map { $0.tagOffset })
        } catch {
            return .unreadable("cannot parse the MP4 header")
        }
    }

    // Rewrites the tags and checks the result. Throws a user-presentable message
    static func fix(_ url: URL) throws {
        let offsets: [UInt64]
        switch inspect(url) {
        case .fixable(let o): offsets = o
        case .notHev1: throw Failure(message: "The file has no hev1 track")
        case .needsRemux(let why): throw Failure(message: "Cannot retag: \(why) — use tools/fix-hev1")
        case .unreadable(let why): throw Failure(message: "Cannot retag: \(why)")
        }
        let fh: FileHandle
        do {
            fh = try FileHandle(forUpdating: url)
        } catch {
            throw Failure(message: "No write access to the file (read-only disk?) — use tools/fix-hev1")
        }
        defer { try? fh.close() }
        do {
            // Check every spot before writing any
            for offset in offsets {
                try fh.seek(toOffset: offset)
                guard try fh.read(upToCount: 4) == Data("hev1".utf8) else {
                    throw Failure(message: "The file changed while it was being checked")
                }
            }
            for offset in offsets {
                try fh.seek(toOffset: offset)
                try fh.write(contentsOf: Data("hvc1".utf8))
            }
            try fh.synchronize()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message: "Writing the tag failed: \(error.localizedDescription)")
        }
        guard case .notHev1 = inspect(url) else {
            throw Failure(message: "The tag did not change — use tools/fix-hev1")
        }
    }

    // MARK: - MP4 parsing

    private static func read(_ source: ByteSource, at offset: UInt64, _ count: Int) throws -> Data {
        let data = try source.read(at: offset, count: count)
        guard data.count == count else { throw Failure(message: "truncated") }
        return data
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> UInt64 {
        b[i..<i + 4].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) << 8 | Int(b[i + 1])
    }

    // Sample description entries (stsd) of every track
    private static func findEntries(_ source: ByteSource, start: UInt64, end: UInt64) throws -> [Entry] {
        var out: [Entry] = []
        var pos = start
        while pos + 8 <= end {
            let header = [UInt8](try read(source, at: pos, 8))
            var size = u32(header, 0)
            let type = String(decoding: header[4..<8], as: UTF8.self)
            var body = pos + 8
            if size == 1 { // 64-bit size
                let big = [UInt8](try read(source, at: body, 8))
                size = u32(big, 0) << 32 | u32(big, 4)
                body = pos + 16
            } else if size == 0 { // to the end of the enclosing box
                size = end - pos
            }
            guard size >= 8, pos + size <= end else { break }

            if containers.contains(type) {
                out += try findEntries(source, start: body, end: pos + size)
            } else if type == "stsd" {
                let stsdEnd = pos + size
                let count = u32([UInt8](try read(source, at: body + 4, 4)), 0) // after version + flags
                var entryPos = body + 8
                var seen: UInt64 = 0
                while seen < count, entryPos + 8 <= stsdEnd {
                    let eh = [UInt8](try read(source, at: entryPos, 8))
                    let entrySize = u32(eh, 0)
                    guard entrySize >= 8, entryPos + entrySize <= stsdEnd else { break }
                    out.append(Entry(
                        type: String(decoding: eh[4..<8], as: UTF8.self),
                        offset: entryPos, size: entrySize))
                    entryPos += entrySize
                    seen += 1
                }
            }
            pos += size
        }
        return out
    }

    // nil — the hvcC box holds VPS, SPS and PPS; otherwise what is missing
    private static func missingParameterSets(_ source: ByteSource, _ entry: Entry) throws -> String? {
        let data = [UInt8](try read(source, at: entry.offset, Int(min(entry.size, 65536))))
        let marker: [UInt8] = Array("hvcC".utf8)
        guard data.count > marker.count,
              let idx = (0...(data.count - marker.count)).first(where: {
                  data[$0..<$0 + marker.count].elementsEqual(marker)
              }) else {
            return "no hvcC box"
        }
        let box = Array(data[(idx + 4)...])
        guard box.count >= 23 else { return "hvcC truncated" }

        var kinds = Set<Int>()
        var p = 23
        for _ in 0..<Int(box[22]) {
            guard p + 3 <= box.count else { return "hvcC corrupted" }
            let nalType = Int(box[p] & 0x3F)
            let n = u16(box, p + 1)
            p += 3
            for _ in 0..<n {
                guard p + 2 <= box.count else { return "hvcC corrupted" }
                p += 2 + u16(box, p)
            }
            if n > 0 {
                kinds.insert(nalType)
            }
        }
        let missing = [(32, "VPS"), (33, "SPS"), (34, "PPS")].filter { !kinds.contains($0.0) }
        return missing.isEmpty ? nil : "no " + missing.map { $0.1 }.joined(separator: "/") + " in the header"
    }
}
