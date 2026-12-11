// The Stash page of the headset panel: a thumbnail grid and lists of
// performers, studios and tags. Drawn with CoreGraphics into the panel's
// texture (UIOverlay owns the cursor and tells which element it is over).
// Main thread only
import AppKit
import ImageIO

// Screenshots, a few at a time, scaled down off the main thread
private final class StashThumbnails {
    private let cache = NSCache<NSString, CGImage>()
    private var queue: [StashScene] = []
    private var running: [String: URLSessionTask] = [:]
    private var failed = Set<String>()
    var onUpdate: (() -> Void)?

    init() {
        cache.countLimit = 200
    }

    // nil while it is loading (or if it can't be)
    func image(for scene: StashScene) -> CGImage? {
        guard let url = scene.screenshot else { return nil }
        let key = url.absoluteString
        if let image = cache.object(forKey: key as NSString) { return image }
        if running[key] == nil, !failed.contains(key),
           !queue.contains(where: { $0.screenshot == url }) {
            queue.append(scene)
            pump()
        }
        return nil
    }

    // Leaving a page: its screenshots must not compete with playback
    func cancel() {
        queue.removeAll()
        running.values.forEach { $0.cancel() }
        running.removeAll()
        failed.removeAll()
    }

    private func pump() {
        while running.count < 3, !queue.isEmpty {
            let scene = queue.removeFirst()
            guard let url = scene.screenshot else { continue }
            let key = url.absoluteString
            // Side-by-side video: show the left eye, as the file list does
            let sideBySide = scene.height > 0 && Double(scene.width) / Double(scene.height) >= 1.9
            let task = URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
                let image = data.flatMap { Self.decode($0, leftHalf: sideBySide) }
                DispatchQueue.main.async {
                    guard let self, (error as? URLError)?.code != .cancelled else { return }
                    self.running[key] = nil
                    if let image {
                        self.cache.setObject(image, forKey: key as NSString)
                    } else {
                        self.failed.insert(key)
                    }
                    self.onUpdate?()
                    self.pump()
                }
            }
            running[key] = task
            task.resume()
        }
    }

    private static func decode(_ data: Data, leftHalf: Bool) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        guard leftHalf else { return image }
        return image.cropping(to: CGRect(x: 0, y: 0, width: image.width / 2, height: image.height)) ?? image
    }
}

final class StashView {
    private enum Action {
        case tab(StashTab), scene(StashScene), name(StashName)
        case files, back, prev, next, close, retry
    }

    var onChange: (() -> Void)?
    var onOpenScene: ((StashScene) -> Void)?
    var onFiles: (() -> Void)?
    var onClose: (() -> Void)?

    private let client: StashClient
    private let thumbnails = StashThumbnails()
    private var browser = StashBrowser()
    private var scenes: [StashScene] = []
    private var names: [StashName] = []
    private var total = 0
    private var loading = false
    private var failure: String?
    private var request: URLSessionTask?
    // What `scenes`/`names` belong to; differs from browser.generation while stale
    private var shown = -1
    private var visible = false

    private static let retryRect = CGRect(x: 412, y: 196, width: 200, height: 56)

    init(client: StashClient) {
        self.client = client
        thumbnails.onUpdate = { [weak self] in self?.onChange?() }
    }

    // MARK: - Lifecycle

    // Shown (again): the same tab and page, freshly asked — after the report
    // of the video just stopped, so its progress bar is current
    func appear() {
        visible = true
        ActivityReporter.afterPending { [weak self] in
            if let self, self.visible {
                self.load()
            }
        }
    }

    func disappear() {
        visible = false
        request?.cancel()
        request = nil
        loading = false
        thumbnails.cancel()
    }

    private func load() {
        request?.cancel()
        let generation = browser.generation
        if shown != generation {
            // Another page: don't leave the old one up under the new number
            scenes = []
            names = []
            thumbnails.cancel()
        }
        loading = true
        failure = nil
        if let listing = browser.listing {
            request = client.scenes(listing, page: browser.page) { [weak self] result in
                self?.apply(generation, result.map { (total: $0.count, scenes: $0.scenes, names: []) })
            }
        } else if let kind = browser.nameKind {
            request = client.names(kind, page: browser.page) { [weak self] result in
                self?.apply(generation, result.map { (total: $0.count, scenes: [], names: $0.names) })
            }
        }
        onChange?()
    }

    private func apply(_ generation: Int,
                       _ result: Result<(total: Int, scenes: [StashScene], names: [StashName]), StashError>) {
        guard generation == browser.generation else { return } // an answer to an earlier page
        loading = false
        switch result {
        case .success(let reply):
            total = reply.total
            if browser.clamp(total: total) {
                load()
                return
            }
            scenes = reply.scenes
            names = reply.names
            shown = generation
        case .failure(let error):
            print("[stash] \(error.message)")
            failure = error.message
        }
        onChange?()
    }

    // MARK: - Input

    private var elements: [(rect: CGRect, action: Action)] {
        var out: [(CGRect, Action)] = zip(StashLayout.tabs, StashTab.allCases).map { ($0, .tab($1)) }
        out.append((StashLayout.files, .files))
        out.append((StashLayout.close, .close))
        if failure != nil {
            out.append((Self.retryRect, .retry))
            return out
        }
        out.append((StashLayout.prev, .prev))
        out.append((StashLayout.next, .next))
        if browser.selected != nil {
            out.append((StashLayout.back, .back))
        }
        if browser.listing != nil {
            for (i, scene) in scenes.prefix(StashLayout.tiles.count).enumerated() {
                out.append((StashLayout.tiles[i].union(StashLayout.titles[i]), .scene(scene)))
            }
        } else {
            out += zip(StashLayout.names, names).map { ($0, .name($1)) }
        }
        return out
    }

    var rects: [CGRect] { elements.map(\.rect) }

    func click(_ index: Int) {
        let current = elements
        guard current.indices.contains(index) else { return }
        switch current[index].action {
        case .tab(let tab):
            browser.select(tab, newSeed: Int.random(in: 0..<100_000_000))
            total = 0
            load()
        case .scene(let scene):
            onOpenScene?(scene)
        case .name(let name):
            browser.open(name)
            total = name.count
            load()
        case .back:
            browser.back()
            total = 0
            load()
        case .prev:
            scroll(-1)
        case .next:
            scroll(1)
        case .retry:
            load()
        case .files:
            onFiles?()
        case .close:
            onClose?()
        }
    }

    // Pages; not before the first reply has told how many there are
    func scroll(_ delta: Int) {
        guard !loading, failure == nil else { return }
        let before = browser.generation
        browser.page(by: delta, total: total)
        if browser.generation != before {
            load()
        }
    }

    // MARK: - Drawing

    // The current NSGraphicsContext must be ctx
    func draw(_ ctx: CGContext, hovered: Int) {
        let current = elements
        for (i, element) in current.enumerated() {
            let hover = i == hovered
            switch element.action {
            case .tab(let tab):
                let selected = tab == browser.tab
                button(ctx, element.rect, selected ? (browser.selected?.name ?? tab.title) : tab.title,
                       hover: hover, highlighted: selected)
            case .scene(let scene):
                if let slot = StashLayout.tiles.firstIndex(where: { element.rect.contains($0) }) {
                    drawTile(ctx, scene, slot: slot, hover: hover)
                }
            case .name(let name):
                button(ctx, element.rect, "", hover: hover)
                let count = CGRect(x: element.rect.maxX - 74, y: element.rect.minY, width: 62,
                                   height: element.rect.height)
                text(name.name, in: CGRect(x: element.rect.minX + 14, y: element.rect.minY,
                                           width: element.rect.width - 96, height: element.rect.height),
                     size: 22, alignment: .left)
                text("\(name.count)", in: count, size: 20, color: NSColor(white: 0.65, alpha: 1),
                     alignment: .right)
            case .files: button(ctx, element.rect, "Files", hover: hover)
            case .close: button(ctx, element.rect, "Close", hover: hover)
            case .back: button(ctx, element.rect, "Back", hover: hover)
            case .prev: button(ctx, element.rect, "◀", hover: hover)
            case .next: button(ctx, element.rect, "▶", hover: hover)
            case .retry: button(ctx, element.rect, "Retry", hover: hover)
            }
        }

        let middle = CGRect(x: 40, y: 262, width: 944, height: 44)
        if let failure {
            text("Can't reach Stash", in: middle, size: 32)
            text(failure, in: CGRect(x: 40, y: 140, width: 944, height: 32), size: 20,
                 color: NSColor(white: 0.65, alpha: 1))
            return
        }
        if loading && scenes.isEmpty && names.isEmpty {
            text("Loading…", in: middle, size: 28, color: NSColor(white: 0.7, alpha: 1))
        } else if !loading && scenes.isEmpty && names.isEmpty {
            text(total == 0 ? "Nothing here" : "Nothing playable on this page", in: middle, size: 28,
                 color: NSColor(white: 0.7, alpha: 1))
        }
        if total > 0 {
            text("\(browser.page) / \(StashBrowser.pageCount(total: total, perPage: browser.perPage))",
                 in: StashLayout.pageLabel, size: 24, color: NSColor(white: 0.8, alpha: 1))
        }
    }

    private func drawTile(_ ctx: CGContext, _ scene: StashScene, slot: Int, hover: Bool) {
        let tile = StashLayout.tiles[slot]
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: tile, cornerWidth: 10, cornerHeight: 10, transform: nil))
        ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
        ctx.fill(tile)
        if let image = thumbnails.image(for: scene), image.width > 0, image.height > 0 {
            // Whole picture, letterboxed: portrait videos are common
            let scale = min(tile.width / CGFloat(image.width), tile.height / CGFloat(image.height))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            ctx.draw(image, in: CGRect(x: tile.midX - w / 2, y: tile.midY - h / 2, width: w, height: h))
        }
        if scene.resumeTime > 0, scene.duration > 0 {
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: tile.minX, y: tile.minY,
                            width: tile.width * min(1, scene.resumeTime / scene.duration), height: 6))
        }
        ctx.restoreGState()

        if scene.height > 0 {
            badge(ctx, "\(scene.height)p", x: tile.minX + 6, y: tile.maxY - 30)
        }
        if scene.duration > 0 {
            let s = Int(scene.duration.rounded())
            let time = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60)
            badge(ctx, time, x: tile.maxX - 6, y: tile.minY + 10, fromRight: true)
        }
        if hover {
            ctx.addPath(CGPath(roundedRect: tile, cornerWidth: 10, cornerHeight: 10, transform: nil))
            ctx.setStrokeColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.setLineWidth(5)
            ctx.strokePath()
        }
        text(scene.displayTitle, in: StashLayout.titles[slot], size: 18,
             color: hover ? .white : NSColor(white: 0.8, alpha: 1), alignment: .left)
    }

    private func button(_ ctx: CGContext, _ rect: CGRect, _ label: String, hover: Bool,
                        highlighted: Bool = false) {
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil))
        if hover {
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 0.95))
        } else if highlighted {
            ctx.setFillColor(CGColor(red: 0.24, green: 0.33, blue: 0.52, alpha: 0.95))
        } else {
            ctx.setFillColor(CGColor(red: 0.20, green: 0.22, blue: 0.27, alpha: 0.95))
        }
        ctx.fillPath()
        if !label.isEmpty {
            text(label, in: rect.insetBy(dx: 8, dy: 0), size: 24)
        }
    }

    private func badge(_ ctx: CGContext, _ label: String, x: CGFloat, y: CGFloat, fromRight: Bool = false) {
        let width = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold)]).size().width + 12
        let rect = CGRect(x: fromRight ? x - width : x, y: y, width: width, height: 24)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.75))
        ctx.fillPath()
        text(label, in: rect, size: 16)
    }

    // One line, vertically centred, cut with an ellipsis
    private func text(_ string: String, in rect: CGRect, size: CGFloat, color: NSColor = .white,
                      alignment: NSTextAlignment = .center) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attributed = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color, .paragraphStyle: style,
        ])
        let height = ceil(attributed.size().height)
        attributed.draw(in: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
    }
}
