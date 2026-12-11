// Stash (https://github.com/stashapp/stash): server setting, models, GraphQL
// request bodies and reply parsing. Foundation only — also built by `make test`
import Foundation

enum StashConfig {
    // `defaults write local.psvr2player stashURL "http://host:9999"`
    static var server: URL? {
        let raw = UserDefaults.standard.string(forKey: "stashURL")
        let url = serverURL(from: raw)
        if url == nil, let raw, !raw.isEmpty, !warned {
            warned = true
            print("[stash] stashURL is not a usable http(s) address: \(raw)")
        }
        return url
    }
    private static var warned = false

    static func serverURL(from raw: String?) -> URL? {
        var text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            text = "http://" + text
        }
        guard var parts = URLComponents(string: text),
              parts.scheme == "http" || parts.scheme == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/graphql") { path.removeLast("/graphql".count) }
        parts.path = path
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

// MARK: - Models

struct StashScene: Equatable {
    let id: String
    let title: String
    let basename: String
    let videoCodec: String
    let oshash: String?
    let duration: Double
    let resumeTime: Double
    let width: Int
    let height: Int
    let screenshot: URL?
    let stream: URL

    var displayTitle: String { title.isEmpty ? basename : title }

    func source(server: URL) -> MediaSource {
        MediaSource(url: stream, displayName: basename, origin: .stash(StashRef(
            server: server, sceneID: id, oshash: oshash,
            resumeTime: resumeTime, videoCodec: videoCodec)))
    }
}

struct StashName: Equatable {
    let id: String
    let name: String
    let count: Int
}

enum StashNameKind: String {
    case performers, studios, tags

    var query: String { "find" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var filterArgument: String { String(rawValue.dropLast()) + "_filter" }
    var filterType: String {
        switch self {
        case .performers: return "PerformerFilterType"
        case .studios: return "StudioFilterType"
        case .tags: return "TagFilterType"
        }
    }
}

enum SceneListing: Equatable {
    case recent
    case random(seed: Int)
    case by(StashNameKind, id: String)
}

// MARK: - Requests

enum StashQuery {
    static let scenesPerPage = 8
    static let namesPerPage = 18
    // Containers AVFoundation can open
    private static let playable = #"(?i)\.(mp4|m4v|mov)$"#
    private static let sceneFields = "id title resume_time files { basename duration width height "
        + "video_codec fingerprints { type value } } paths { screenshot stream }"

    static func scenes(_ listing: SceneListing, page: Int) -> [String: Any] {
        var find: [String: Any] = ["page": page, "per_page": scenesPerPage,
                                   "sort": "created_at", "direction": "DESC"]
        var filter: [String: Any] = ["path": ["value": playable, "modifier": "MATCHES_REGEX"]]
        switch listing {
        case .recent:
            break
        case .random(let seed):
            find["sort"] = "random_\(seed)"
        case .by(let kind, let id):
            var criterion: [String: Any] = ["value": [id], "modifier": "INCLUDES"]
            if kind != .performers { criterion["depth"] = 0 }
            filter[kind.rawValue] = criterion
        }
        return body("query($f: FindFilterType, $s: SceneFilterType) { findScenes(filter: $f, "
            + "scene_filter: $s) { count scenes { \(sceneFields) } } }", ["f": find, "s": filter])
    }

    static func names(_ kind: StashNameKind, page: Int) -> [String: Any] {
        let find: [String: Any] = ["page": page, "per_page": namesPerPage,
                                   "sort": "scenes_count", "direction": "DESC"]
        let used: [String: Any] = ["scene_count": ["value": 0, "modifier": "GREATER_THAN"]]
        return body("query($f: FindFilterType, $x: \(kind.filterType)) { \(kind.query)(filter: $f, "
            + "\(kind.filterArgument): $x) { count \(kind.rawValue) { id name scene_count } } }",
            ["f": find, "x": used])
    }

    static func scene(id: String) -> [String: Any] {
        body("query($id: ID) { findScene(id: $id) { \(sceneFields) } }", ["id": id])
    }

    static func version() -> [String: Any] {
        body("{ version { version } }", [:])
    }

    // Stash adds playDuration to its total; an omitted resume_time is left alone
    static func saveActivity(id: String, resumeTime: Double?, playDuration: Double) -> [String: Any] {
        var vars: [String: Any] = ["id": id, "d": playDuration]
        if let resumeTime { vars["t"] = resumeTime }
        return body("mutation($id: ID!, $t: Float, $d: Float) { "
            + "sceneSaveActivity(id: $id, resume_time: $t, playDuration: $d) }", vars)
    }

    static func addPlay(id: String) -> [String: Any] {
        body("mutation($id: ID!) { sceneAddPlay(id: $id) { count } }", ["id": id])
    }

    private static func body(_ query: String, _ variables: [String: Any]) -> [String: Any] {
        ["query": query, "variables": variables]
    }
}

// MARK: - Replies

enum StashError: Error {
    case unreachable(String)
    case server(String)
    case badResponse

    var message: String {
        switch self {
        case .unreachable(let why): return why
        case .server(let why): return why
        case .badResponse: return "unexpected reply from the server"
        }
    }
}

enum StashParse {
    // The "data" object; a GraphQL error reply throws its first message
    static func payload(_ data: Data) throws -> [String: Any] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw StashError.badResponse
        }
        if let errors = root["errors"] as? [[String: Any]], let first = errors.first {
            throw StashError.server(first["message"] as? String ?? "unknown error")
        }
        guard let payload = root["data"] as? [String: Any] else { throw StashError.badResponse }
        return payload
    }

    static func scenes(_ data: Data) throws -> (count: Int, scenes: [StashScene]) {
        guard let found = try payload(data)["findScenes"] as? [String: Any],
              let count = found["count"] as? Int,
              let list = found["scenes"] as? [[String: Any]] else { throw StashError.badResponse }
        return (count, list.compactMap(makeScene))
    }

    static func scene(_ data: Data) throws -> StashScene? {
        let payload = try payload(data)
        return (payload["findScene"] as? [String: Any]).flatMap(makeScene)
    }

    static func names(_ data: Data, kind: StashNameKind) throws -> (count: Int, names: [StashName]) {
        guard let found = try payload(data)[kind.query] as? [String: Any],
              let count = found["count"] as? Int,
              let list = found[kind.rawValue] as? [[String: Any]] else { throw StashError.badResponse }
        let names = list.compactMap { entry -> StashName? in
            guard let id = entry["id"] as? String, let name = entry["name"] as? String else { return nil }
            return StashName(id: id, name: name, count: entry["scene_count"] as? Int ?? 0)
        }
        return (count, names)
    }

    // nil — nothing to play (no file or no stream)
    private static func makeScene(_ raw: [String: Any]) -> StashScene? {
        guard let id = raw["id"] as? String,
              let file = (raw["files"] as? [[String: Any]])?.first,
              let basename = file["basename"] as? String,
              let paths = raw["paths"] as? [String: Any],
              let stream = (paths["stream"] as? String).flatMap({ URL(string: $0) }) else { return nil }
        let prints = file["fingerprints"] as? [[String: Any]] ?? []
        return StashScene(
            id: id,
            title: raw["title"] as? String ?? "",
            basename: basename,
            videoCodec: file["video_codec"] as? String ?? "",
            oshash: prints.first { $0["type"] as? String == "oshash" }?["value"] as? String,
            duration: (file["duration"] as? NSNumber)?.doubleValue ?? 0,
            resumeTime: (raw["resume_time"] as? NSNumber)?.doubleValue ?? 0,
            width: file["width"] as? Int ?? 0,
            height: file["height"] as? Int ?? 0,
            screenshot: (paths["screenshot"] as? String).flatMap { URL(string: $0) },
            stream: stream)
    }
}

// MARK: - Browser state

enum StashTab: CaseIterable {
    case recent, random, performers, studios, tags

    var title: String {
        switch self {
        case .recent: return "Recent"
        case .random: return "Random"
        case .performers: return "Performers"
        case .studios: return "Studios"
        case .tags: return "Tags"
        }
    }
}

// What the Stash view shows. Kept while a video plays, so Stop comes back to it
struct StashBrowser {
    private(set) var tab = StashTab.recent
    private(set) var selected: StashName?
    private(set) var listPage = 1
    private(set) var gridPage = 1
    private(set) var seed = 0
    // Changes with what is shown: replies to older requests are dropped
    private(set) var generation = 0

    var nameKind: StashNameKind? {
        switch tab {
        case .performers: return .performers
        case .studios: return .studios
        case .tags: return .tags
        case .recent, .random: return nil
        }
    }

    // nil — a list of names is showing
    var listing: SceneListing? {
        switch tab {
        case .recent: return .recent
        case .random: return .random(seed: seed)
        default:
            guard let kind = nameKind, let selected else { return nil }
            return .by(kind, id: selected.id)
        }
    }

    var page: Int { listing == nil ? listPage : gridPage }
    var perPage: Int { listing == nil ? StashQuery.namesPerPage : StashQuery.scenesPerPage }

    static func pageCount(total: Int, perPage: Int) -> Int {
        max(1, (total + perPage - 1) / perPage)
    }

    // Choosing Random (again) reshuffles
    mutating func select(_ tab: StashTab, newSeed: Int) {
        self.tab = tab
        if tab == .random { seed = newSeed }
        selected = nil
        listPage = 1
        gridPage = 1
        generation += 1
    }

    mutating func open(_ name: StashName) {
        selected = name
        gridPage = 1
        generation += 1
    }

    mutating func back() {
        selected = nil
        generation += 1
    }

    // total: the server's count
    mutating func page(by delta: Int, total: Int) {
        move(to: page + delta, total: total)
    }

    // True if the current page was past the end (the library shrank): reload
    mutating func clamp(total: Int) -> Bool {
        move(to: page, total: total)
    }

    @discardableResult
    private mutating func move(to wanted: Int, total: Int) -> Bool {
        let target = min(max(1, wanted), Self.pageCount(total: total, perPage: perPage))
        guard target != page else { return false }
        if listing == nil {
            listPage = target
        } else {
            gridPage = target
        }
        generation += 1
        return true
    }
}

// MARK: - Panel layout

// CG coordinates (origin bottom-left) in the 1024×512 panel texture
enum StashLayout {
    // Given from the top, as drawn
    private static func rect(_ x: Double, _ top: Double, _ width: Double, _ height: Double) -> CGRect {
        CGRect(x: x, y: 512 - top - height, width: width, height: height)
    }

    static let tabs = (0..<5).map { rect(20 + Double($0) * 198, 16, 190, 52) }
    static let tiles = (0..<8).map { rect(20 + Double($0 % 4) * 248, 84 + Double($0 / 4) * 180, 240, 136) }
    static let titles = (0..<8).map { rect(20 + Double($0 % 4) * 248, 222 + Double($0 / 4) * 180, 240, 28) }
    static let names = (0..<18).map { rect(20 + Double($0 % 3) * 332, 84 + Double($0 / 3) * 58, 320, 52) }
    static let files = rect(20, 446, 200, 50)
    static let back = rect(232, 446, 110, 50)
    static let prev = rect(352, 446, 70, 50)
    static let pageLabel = rect(430, 446, 164, 50)
    static let next = rect(602, 446, 70, 50)
    static let close = rect(804, 446, 200, 50)
}
