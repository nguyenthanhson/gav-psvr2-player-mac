// Subtitles: sidecar .srt files next to the video and text tracks embedded in
// the file (MP4 tx3g/mov_text, WebVTT, captions; an MKV gets its text
// subtitles converted to mov_text by the remuxer).
//
// SubtitleController owns the track list and answers "what text is on screen
// now". Sidecar cues are parsed here and looked up by playback time;
// embedded tracks are delivered by AVPlayerItemLegibleOutput (AVFoundation
// does the demuxing and timing, we only receive attributed strings).
// SubtitleBitmap turns the current text into a small texture that the shader
// places as a world-anchored quad (see `Uniforms.p8`).

import AppKit
import AVFoundation
import Metal

struct SubtitleCue {
    let start: Double
    let end: Double
    let text: String
}

// MARK: - SRT

enum SRT {
    // Files come in all encodings: UTF-8 (with or without BOM), UTF-16, and
    // legacy 8-bit code pages. Windows-1252 is the best guess for the last
    static func decode(_ data: Data) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let s = String(data: data, encoding: .utf16) { return s }
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .windowsCP1252) { return s }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    // "00:01:02,345", "00:01:02.345", "01:02,345"
    private static func seconds(_ s: Substring) -> Double? {
        let parts = s.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
            .split(separator: ":").map(String.init)
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    // Compiled once; most cues carry no markup at all, so clean() checks first.
    private static let htmlTag = try! NSRegularExpression(pattern: "<[^>]+>")
    private static let assTag = try! NSRegularExpression(pattern: "\\{\\\\[^}]*\\}")

    private static func strip(_ re: NSRegularExpression, from t: String) -> String {
        re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
    }

    static func clean(_ text: String) -> String {
        var t = text
        // <i>, <font color=…>, ASS-style {\an8}
        if t.contains("<") { t = strip(htmlTag, from: t) }
        if t.contains("{") { t = strip(assTag, from: t) }
        if t.contains("&") {
            for (entity, ch) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
                t = t.replacingOccurrences(of: entity, with: ch)
            }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parse(_ data: Data) -> [SubtitleCue] {
        var text = decode(data)
        // utf8, not contains("\r"): Swift treats "\r\n" as one Character
        if text.utf8.contains(13) {
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        var cues: [SubtitleCue] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let times = lines[ti].components(separatedBy: "-->")
            guard times.count == 2,
                  let start = seconds(Substring(times[0])),
                  // The end may be followed by position settings (VTT-style)
                  let end = seconds(Substring(times[1].split(separator: " ", omittingEmptySubsequences: true).first ?? "")),
                  end > start else { continue }
            let body = clean(lines[(ti + 1)...].joined(separator: "\n"))
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }
}

// MARK: - Tracks

final class SubtitleController: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    enum Kind {
        case sidecar(URL)
        case embedded(AVMediaSelectionOption)
    }

    struct Track {
        let label: String
        let kind: Kind
    }

    private(set) var tracks: [Track] = []
    // nil — subtitles off
    private(set) var selected: Int?

    private let item: AVPlayerItem
    private var group: AVMediaSelectionGroup?
    private var cues: [SubtitleCue] = []
    // Latest text from the legible output (embedded tracks)
    private var embeddedText: String?

    private static let defaultsKey = "subtitleChoice" // label of the last choice, "" = off

    // url: the local video file to look for sidecar .srt next to; nil — a stream
    init(item: AVPlayerItem, sidecarsFor url: URL?) {
        self.item = item
        super.init()
        let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
        output.suppressesPlayerRendering = true // we draw the text ourselves
        output.setDelegate(self, queue: .main)
        item.add(output)

        let asset = item.asset
        Task { @MainActor [weak self] in
            let sidecars = await Task.detached { url.map(Self.findSidecars) ?? [] }.value
            let group = try? await asset.loadMediaSelectionGroup(for: .legible)
            self?.setTracks(sidecars: sidecars, group: group)
        }
    }

    // MARK: Discovery

    // movie.srt, movie.en.srt, movie_vi.srt … next to movie.mp4/.mkv
    private static func findSidecars(for video: URL) -> [Track] {
        let dir = video.deletingLastPathComponent()
        let base = video.deletingPathExtension().lastPathComponent.lowercased()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var found: [Track] = []
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where f.pathExtension.lowercased() == "srt" {
            let stem = f.deletingPathExtension().lastPathComponent
            guard stem.lowercased().hasPrefix(base) else { continue }
            let suffix = String(stem.dropFirst(base.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            var label = "External"
            if !suffix.isEmpty {
                label = suffix
                if suffix.count <= 3, let name = Locale.current.localizedString(forLanguageCode: suffix.lowercased()) {
                    label = name
                }
            }
            found.append(Track(label: label, kind: .sidecar(f)))
        }
        return found
    }

    private func setTracks(sidecars: [Track], group: AVMediaSelectionGroup?) {
        self.group = group
        var all = sidecars
        // AVFoundation adds a synthesized "Forced" twin for text tracks: skip it
        for option in group?.options ?? []
        where !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
            all.append(Track(label: option.displayName, kind: .embedded(option)))
        }
        tracks = all
        // The system may enable a caption track on its own: start from "off"
        // so that what is shown always matches `selected`
        if let group { item.select(nil, in: group) }
        if !all.isEmpty {
            print("[subs] tracks: " + all.map(\.label).joined(separator: ", "))
        }
        // Restore the last choice (by label) when this file has it
        let saved = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? ""
        if !saved.isEmpty, let i = all.firstIndex(where: { $0.label == saved }) {
            select(i, remember: false)
        }
    }

    // MARK: Selection

    var currentLabel: String { selected.map { tracks[$0].label } ?? "Off" }

    // Off → track 1 → … → track N → off
    @discardableResult
    func cycle() -> String {
        guard !tracks.isEmpty else { return "No subtitles" }
        let next: Int? = selected.map { $0 + 1 < tracks.count ? $0 + 1 : nil } ?? 0
        select(next)
        return currentLabel
    }

    func select(_ index: Int?, remember: Bool = true) {
        if let i = index, !tracks.indices.contains(i) { return }
        selected = index
        cues = []
        embeddedText = nil
        if let group { item.select(nil, in: group) }
        if let i = index {
            switch tracks[i].kind {
            case .sidecar(let url):
                if let data = try? Data(contentsOf: url) {
                    cues = SRT.parse(data)
                    print("[subs] \(url.lastPathComponent): \(cues.count) cues")
                } else {
                    print("[subs] cannot read \(url.lastPathComponent)")
                }
            case .embedded(let option):
                if let group { item.select(option, in: group) }
            }
        }
        if remember {
            UserDefaults.standard.set(index.map { tracks[$0].label } ?? "", forKey: Self.defaultsKey)
        }
    }

    // MARK: Lookup

    func currentText(at time: Double) -> String? {
        guard selected != nil else { return nil }
        if !cues.isEmpty {
            // Last cue that has started; a few before it may still be active
            var lo = 0, hi = cues.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if cues[mid].start <= time { lo = mid + 1 } else { hi = mid }
            }
            // Allocation-free in the common case (between cues / nothing active)
            var result: String?
            for cue in cues[max(0, lo - 4)..<lo] where cue.end > time {
                result = result.map { $0 + "\n" + cue.text } ?? cue.text
            }
            return result
        }
        return embeddedText
    }

    // MARK: AVPlayerItemLegibleOutputPushDelegate

    func legibleOutput(_ output: AVPlayerItemLegibleOutput,
                       didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers nativeSamples: [Any],
                       forItemTime itemTime: CMTime) {
        let text = strings.map { SRT.clean($0.string) }.filter { !$0.isEmpty }.joined(separator: "\n")
        embeddedText = text.isEmpty ? nil : text
    }
}

// MARK: - Rendering

// Draws the subtitle text into a texture. The texture is replaced (not
// rewritten) when the text changes: the previous one may still be sampled by
// a frame in flight, and the command buffer keeps what it was bound with.
final class SubtitleBitmap {
    static let width = 1024
    static let height = 176

    private let device: MTLDevice
    private(set) var texture: MTLTexture?
    private var shown: String?

    init(device: MTLDevice) {
        self.device = device
    }

    func update(text: String?) {
        guard text != shown else { return }
        shown = text
        texture = text.flatMap { render($0) }
    }

    private func render(_ text: String) -> MTLTexture? {
        let w = Self.width, h = Self.height
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let maxW = CGFloat(w) - 48
        let maxH = CGFloat(h) - 16

        // Shrink long texts until they fit the plate
        var framesetter: CTFramesetter?
        var size = CGSize.zero
        for fontSize in [40.0, 34.0, 28.0, 24.0] {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor.white,
                .strokeColor: NSColor.black,
                .strokeWidth: -6.0, // fill + outline
                .paragraphStyle: paragraph,
            ]
            let fs = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            size = CTFramesetterSuggestFrameSizeWithConstraints(
                fs, CFRange(location: 0, length: 0), nil,
                CGSize(width: maxW, height: .greatestFiniteMagnitude), nil)
            framesetter = fs
            if size.height <= maxH { break }
        }
        guard let fs = framesetter else { return nil }

        // Translucent plate hugging the text, text bottom-aligned
        let textW = ceil(min(size.width, maxW)) + 4
        let textH = ceil(min(size.height, maxH))
        let plate = CGRect(x: (CGFloat(w) - textW) / 2 - 16, y: 4,
                           width: textW + 32, height: textH + 16)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.45))
        ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.fillPath()

        let rect = CGRect(x: (CGFloat(w) - textW) / 2, y: 12, width: textW, height: textH)
        let frame = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0),
                                             CGPath(rect: rect, transform: nil), nil)
        CTFrameDraw(frame, ctx)

        guard let data = ctx.data else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                    withBytes: data, bytesPerRow: w * 4)
        return tex
    }
}
