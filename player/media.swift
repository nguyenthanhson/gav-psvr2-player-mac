// What is being played. Name, storage key and file-only behaviour come from
// here, not from the URL: a Stash scene's URL is just ".../scene/12/stream"
import Foundation

struct StashRef: Equatable {
    let server: URL
    let sceneID: String
    let oshash: String?     // Stash's file fingerprint
    let resumeTime: Double  // as Stash had it when the scene was listed
    let videoCodec: String
}

struct MediaSource: Equatable {
    enum Origin: Equatable {
        case local
        case stash(StashRef)
    }

    let url: URL            // file URL, or the scene's http stream URL
    let displayName: String // UI, log and format detection
    let origin: Origin

    static func local(_ url: URL) -> MediaSource {
        MediaSource(url: url, displayName: url.lastPathComponent, origin: .local)
    }

    var isLocal: Bool { origin == .local }

    // Key of the per-video stores. The fingerprint survives a change of server
    // address and can't collide between servers
    var persistenceKey: String {
        switch origin {
        case .local:
            return url.path
        case .stash(let ref):
            if let hash = ref.oshash, !hash.isEmpty {
                return "stash:oshash:\(hash)"
            }
            return "stash:\(ref.server.absoluteString)/scene/\(ref.sceneID)"
        }
    }
}

// A dictionary kept under one UserDefaults key, one entry per video
// (MediaSource.persistenceKey). Cached: the picker reads it on every redraw
struct KeyedStore<Value> {
    private let name: String
    private let defaults: UserDefaults
    private var cache: [String: Value]

    init(name: String, defaults: UserDefaults = .standard) {
        self.name = name
        self.defaults = defaults
        cache = defaults.dictionary(forKey: name) as? [String: Value] ?? [:]
    }

    subscript(video: String) -> Value? {
        get { cache[video] }
        set {
            cache[video] = newValue
            defaults.set(cache, forKey: name)
        }
    }
}

// A video output that delivers nothing is replaced after a couple of seconds
// (see VideoSource). A stream that is still buffering is not that
enum FrameWatchdog {
    static func waitingForData(isStream: Bool, isPlaying: Bool) -> Bool {
        isStream && !isPlaying
    }
}
