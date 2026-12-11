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
