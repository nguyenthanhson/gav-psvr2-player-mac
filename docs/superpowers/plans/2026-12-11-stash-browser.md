# Stash Browser Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Browse a Stash library inside the headset, stream videos from it, and record resume position, play time and play count back to Stash.

**Architecture:** A `MediaSource` value replaces "everything derives from the file URL". Stash logic that can be tested (queries, parsing, paging state, layout, play-time counting, byte patching) lives in Foundation-only files compiled both into the app and into a small `make test` binary; AppKit drawing lives in `stashview.swift`.

**Tech Stack:** Swift (swiftc via `player/Makefile`), AVFoundation, AppKit/CoreGraphics, ImageIO, Stash GraphQL (v0.32).

**Spec:** `docs/superpowers/specs/2026-12-11-stash-browser-design.md`

## Global Constraints

- Code, comments, UI strings, logs, docs and commit messages in English. Log tag `[stash]`.
- No new dependencies, no SwiftPM, no Xcode project. `make` must succeed with no new warnings (some deprecation warnings exist today).
- Every new Swift file goes into the `psvr2player` rule in `player/Makefile` (dependency list and `swiftc` line).
- All overlay and playback state is main-thread. Network, image decoding and `hev1` inspection never block it.
- With `stashURL` unset, the player behaves exactly as today and shows no Stash button.
- Local files keep their saved keys (`url.path`) in `resumePositions` and `fileFormats`.
- Never modify media on the server. The only writes are `sceneSaveActivity` and `sceneAddPlay`.
- Tests and manual checks read from a real server freely, but write activity only to a scene the user has named for testing.
- The repo is public: no real server addresses, host names or library contents in code, docs or commits.
- Run the app only through `player/play`.

## Review Focus

1. Stop or quit before the resume seek lands, or after a video that never opened: the saved position stays untouched. (Task 5)
2. Scenes with empty title, no file, no `oshash` or null `resume_time`: listed with fallbacks or skipped, never a crash or a failed page. (Task 1)
3. A slow response arriving after the tab or page changed: ignored. (Task 6)
4. `stashURL` typed with a trailing slash, `/graphql`, no scheme, or garbage: normalised, or treated as unset with one log line. (Task 1)
5. The network dropping mid-playback: "Buffering…", no play time counted, no hang on Stop or quit. (Tasks 5, 8)

## File Structure

| File (under `player/`) | Responsibility |
|---|---|
| `media.swift` (new, Foundation) | `MediaSource`: what is being played |
| `stashmodel.swift` (new, Foundation) | Config, models, GraphQL bodies, parsing, browser state, panel layout |
| `stashclient.swift` (new, Foundation) | HTTP calls |
| `stashloader.swift` (new, AVFoundation) | Range-based byte source, in-flight `hev1` retag |
| `activity.swift` (new, Foundation) | Play-time counting and reporting |
| `stashview.swift` (new, AppKit) | Grid and name lists, thumbnails |
| `tests/main.swift` (new) | Assertion harness for the Foundation files |
| `main.swift`, `overlay.swift`, `meta.swift`, `subtitles.swift`, `hevtag.swift` | Adapted |

Commit at the end of every task.

---

### Task 1: Server setting, queries, client, test harness

**Files:**
- Create: `player/media.swift`, `player/stashmodel.swift`, `player/stashclient.swift`, `player/tests/main.swift`
- Modify: `player/Makefile`, `player/Info.plist`, `.gitignore` (add `player/tests/run`), `player/main.swift` (`applicationDidFinishLaunching`)

**Interfaces — Produces:**

```swift
// media.swift
struct StashRef: Equatable { let server: URL; let sceneID: String; let oshash: String?
                             let resumeTime: Double; let videoCodec: String }
struct MediaSource: Equatable {
    enum Origin: Equatable { case local, stash(StashRef) }
    let url: URL            // file URL, or the scene's http stream URL
    let displayName: String
    let origin: Origin
    static func local(_ url: URL) -> MediaSource
    var isLocal: Bool { get }
    var persistenceKey: String { get }
}

// stashmodel.swift
enum StashConfig { static func serverURL(from raw: String?) -> URL?
                   static var server: URL? { get } }   // UserDefaults "stashURL"
struct StashScene: Equatable {
    let id, title, basename, videoCodec: String; let oshash: String?
    let duration, resumeTime: Double; let width, height: Int
    let screenshot: URL?; let stream: URL
    var displayTitle: String { get }              // title, else basename
    func source(server: URL) -> MediaSource       // displayName = basename
}
struct StashName: Equatable { let id, name: String; let count: Int }
enum StashNameKind: String { case performers, studios, tags }
enum SceneListing: Equatable { case recent, random(seed: Int), by(StashNameKind, id: String) }
enum StashQuery {                                  // each returns a JSON request body
    static func scenes(_ listing: SceneListing, page: Int) -> [String: Any]   // per_page 8, page from 1
    static func names(_ kind: StashNameKind, page: Int) -> [String: Any]      // per_page 18
    static func scene(id: String) -> [String: Any]
    static func version() -> [String: Any]
    static func saveActivity(id: String, resumeTime: Double?, playDuration: Double) -> [String: Any]
    static func addPlay(id: String) -> [String: Any]
}
enum StashError: Error { case unreachable(String), server(String), badResponse }
enum StashParse {
    static func scenes(_ data: Data) throws -> (count: Int, scenes: [StashScene])
    static func names(_ data: Data, kind: StashNameKind) throws -> (count: Int, names: [StashName])
    static func scene(_ data: Data) throws -> StashScene?
}

// stashclient.swift — completions on the main queue
final class StashClient {
    let server: URL
    init(server: URL, session: URLSession = .shared)
    @discardableResult func scenes(_ listing: SceneListing, page: Int,
        completion: @escaping (Result<(count: Int, scenes: [StashScene]), StashError>) -> Void) -> URLSessionTask
    @discardableResult func names(_ kind: StashNameKind, page: Int,
        completion: @escaping (Result<(count: Int, names: [StashName]), StashError>) -> Void) -> URLSessionTask
    func scene(id: String, completion: @escaping (Result<StashScene?, StashError>) -> Void)
    func version(completion: @escaping (Result<String, StashError>) -> Void)
}
```

Query facts (checked against Stash 0.32):
- Scenes: `findScenes(filter: FindFilterType, scene_filter: SceneFilterType)`, fields `count scenes { id title resume_time files { basename duration width height video_codec fingerprints { type value } } paths { screenshot stream } }`.
- Every scene listing filters `path: {value: "(?i)\\.(mp4|m4v|mov)$", modifier: MATCHES_REGEX}`.
- Recent and by-name: `sort: "created_at", direction: DESC`. Random: `sort: "random_<seed>"`.
- By name: `performers: {value: [id], modifier: INCLUDES}`; `studios` and `tags` take the same plus `depth: 0`.
- Names: `findPerformers` / `findStudios` / `findTags` with `performer_filter` / `studio_filter` / `tag_filter` `{scene_count: {value: 0, modifier: GREATER_THAN}}`, `sort: "scenes_count", direction: DESC`, fields `id name scene_count`.
- Mutations: `sceneSaveActivity(id: ID!, resume_time: Float, playDuration: Float)` (omit `resume_time` when nil), `sceneAddPlay(id: ID!) { count }` (it returns an object, so it needs the selection; `sceneSaveActivity` returns a plain Boolean).

- [ ] **Step 1: Add the harness and `make test`**

`tests/main.swift` defines `func check(_ ok: Bool, _ what: String, line: Int = #line)`, counts failures, and ends with `print("\(passed) passed, \(failed) failed"); exit(failed == 0 ? 0 : 1)`. Makefile target `test` compiles the Foundation files plus `tests/main.swift` into `tests/run` with `-framework AVFoundation` and runs it.

- [ ] **Step 2: Write the failing tests**

```swift
check(StashConfig.serverURL(from: "http://192.168.1.10:9999/")?.absoluteString == "http://192.168.1.10:9999", "slash")
check(StashConfig.serverURL(from: "http://nas:9999/graphql")?.absoluteString == "http://nas:9999", "graphql suffix")
check(StashConfig.serverURL(from: " nas:9999 ")?.absoluteString == "http://nas:9999", "no scheme")
check(StashConfig.serverURL(from: "") == nil && StashConfig.serverURL(from: "ftp://x") == nil
      && StashConfig.serverURL(from: "http://") == nil, "garbage")

let json = Data("""
{"data":{"findScenes":{"count":3,"scenes":[
 {"id":"1","title":"","resume_time":null,"files":[{"basename":"a_180_sbs.mp4","duration":61.5,"width":3840,"height":1920,
   "video_codec":"hevc","fingerprints":[{"type":"oshash","value":"abc"}]}],"paths":{"screenshot":null,"stream":"http://s/scene/1/stream"}},
 {"id":"2","title":"T","resume_time":12,"files":[{"basename":"b.mp4","duration":5,"width":1,"height":1,"video_codec":"h264",
   "fingerprints":[]}],"paths":{"screenshot":"http://s/x","stream":"http://s/scene/2/stream"}},
 {"id":"3","title":"no file","resume_time":0,"files":[],"paths":{"stream":"http://s/scene/3/stream"}}]}}}
""".utf8)
let r = try! StashParse.scenes(json)
check(r.count == 3 && r.scenes.count == 2, "unreadable scene is skipped; count stays the server total, which drives paging")
check(r.scenes[0].displayTitle == "a_180_sbs.mp4" && r.scenes[0].resumeTime == 0, "fallbacks")
let server = URL(string: "http://s")!
check(r.scenes[0].source(server: server).persistenceKey == "stash:oshash:abc", "oshash key")
check(r.scenes[1].source(server: server).persistenceKey == "stash:http://s/scene/2", "fallback key")
check(MediaSource.local(URL(fileURLWithPath: "/v/a.mp4")).persistenceKey == "/v/a.mp4", "local key unchanged")
// a GraphQL "errors" reply throws StashError.server with its message
// StashQuery.scenes(.random(seed: 42), page: 3) has sort "random_42", page 3, per_page 8 and the path filter
// StashQuery.saveActivity(id: "1", resumeTime: nil, playDuration: 10) has no resume_time variable
```

Turn the three trailing comments into `check` calls.

- [ ] **Step 3: Run `make test`** — expected: compile errors for the missing types.
- [ ] **Step 4: Implement the three files** to the interfaces above. `StashConfig.server` logs once if the value is set but unusable.
- [ ] **Step 5: Run `make test`** — expected: `0 failed`.
- [ ] **Step 6: Add the `Info.plist` keys** exactly as in the spec's "Network settings" section.
- [ ] **Step 7: Smoke-test from the bundle.** At launch, if a server is set, call `version` and log `[stash] server version <v>` or `[stash] unreachable: <reason>`. Run `defaults write local.psvr2player stashURL "<server>"`, `make`, `./play`. Expected: the version line. Then, with temporary code that is not committed, load `.duration` of an `AVURLAsset` on one scene's `paths.stream` from the same bundle and log it. Expected: the duration. A `-1022` error from either means the plist keys are wrong; stop and fix before Task 2.
- [ ] **Step 8: Commit** — "Add Stash client, queries and a test harness."

---

### Task 2: Play a `MediaSource` instead of a bare URL

No behaviour change for local files.

**Files:**
- Modify: `player/main.swift` (`VideoSource`, `Renderer.config.didSet`, `Renderer.stopVideo`, `application(_:open:)`, `updateControlStatus`, `loadVideo`, `fixHEV1`, `remux`), `player/meta.swift`, `player/overlay.swift`, `player/subtitles.swift`

**Interfaces:**
- Consumes: `MediaSource` (Task 1).
- Produces:

```swift
ResumeStore.position(for key: String) -> Double?      ResumeStore.set(_ pos: Double?, for key: String)
FormatStore.config(for key: String) -> PlaybackConfig?  FormatStore.set(_ cfg: PlaybackConfig?, for key: String)
VideoSource.init(source: MediaSource, device: MTLDevice, asset: AVURLAsset? = nil)
let source: MediaSource                               // replaces VideoSource.url
SubtitleController.init(item: AVPlayerItem, sidecarsFor url: URL?)
UIOverlay.setCurrentSource(_ source: MediaSource)     // replaces setCurrentFile
AppDelegate.loadVideo(_ url: URL)                     // kept: .mkv handling, then play(.local(url))
AppDelegate.play(_ source: MediaSource, asset: AVURLAsset? = nil, resumeAt: Double?)
```

Rules from the spec's "Playback source" table:
- `url.lastPathComponent` → `source.displayName` for format detection, logs and the remote window.
- `ResumeStore` is read and written only when `source.isLocal` (`savePosition`, end-of-file observer, resume in `play`'s caller). `loadVideo` passes the stored position as `resumeAt`; `play` shows "Resuming from …" when `resumeAt > 15`.
- Sidecar search, the `H` prompt (`onHEV1`) and `currentFile`/`lastFile` updates happen only for local sources, so `openPicker` never derives a folder from a stream URL.

- [ ] **Step 1: Record a baseline.** With the current build, open a local file, change its format with `F`, play past 20 s, quit. Note `defaults read local.psvr2player fileFormats` and `resumePositions`.
- [ ] **Step 2: Make the changes** above; delete `VideoSource.url` so the compiler finds every call site.
- [ ] **Step 3: `make && make test`** — expected: clean, `0 failed`.
- [ ] **Step 4: Verify.** Reopen the same file: same format, "Resuming from …", sidecar `.srt` still listed by `J`, Stop opens the picker at the file's folder, `defaults` keys unchanged.
- [ ] **Step 5: Commit** — "Describe what is playing with MediaSource instead of the file URL."

---

### Task 3: Play a Stash scene

**Files:** Modify `player/main.swift` (startup arguments, `AppDelegate`, `VideoSource`).

**Interfaces:**
- Consumes: `StashClient.scene(id:)`, `StashScene.source(server:)`, `AppDelegate.play`.
- Produces:

```swift
AppDelegate.openScene(_ scene: StashScene)       // resumeAt = scene.resumeTime
var onFailed: (() -> Void)?                      // VideoSource: item.status became .failed
```

- A command-line argument `stash:<sceneID>` opens that scene (`./play stash:123`); it is a developer shortcut and must not be turned into a file URL. AppKit also reports command-line arguments through `application(_:open:)`, so that method must ignore the `stash:` form (or a URL whose last component starts with it) instead of handing it to `loadVideo`.
- `openScene` and `loadVideo` bump a shared open-generation counter so a late async open is dropped.
- `onFailed` for a Stash source: OSD "This video can't be played", log the error, `Renderer.stopVideo()` (from Task 6 this lands back in the grid).

- [ ] **Step 1: Implement.**
- [ ] **Step 2: Verify with an H.264 scene** (`make && ./play stash:<id>`): picture and sound, seeking works, log shows the scene's file name and detected projection, a scene with a web-set resume position starts there, an unknown id logs `[stash]` and does not crash, and the log shows no `open request` or second load for the `stash:` argument.
- [ ] **Step 3: Commit** — "Stream a Stash scene by id."

---

### Task 4: `hev1` over the network

**Files:**
- Create: `player/stashloader.swift`
- Modify: `player/hevtag.swift`, `player/main.swift` (`openScene`, `VideoSource` retains the loader), `player/Makefile`, `player/tests/main.swift`

**Interfaces — Produces:**

```swift
protocol ByteSource { func size() throws -> UInt64; func read(at offset: UInt64, count: Int) throws -> Data }
HEVTag.inspect(source: ByteSource) -> HEVTag.Inspection   // inspect(_ url:) wraps a file ByteSource

final class HTTPByteSource: ByteSource {        // blocking; off the main thread; 64 KB block cache
    init(url: URL) throws                        // probes Range bytes=0-1
    static func totalLength(contentRange: String) -> UInt64?
    static func accepts(status: Int, contentRange: String?, requestedOffset: UInt64) -> Bool
}
final class RetagLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate {
    init(url: URL, length: UInt64, tagOffsets: [UInt64])
    func makeAsset() -> AVURLAsset               // custom scheme "stashhev"; the delegate is held weakly by AVFoundation
    func invalidate()
    static func patch(_ data: inout Data, startingAt offset: UInt64, tagOffsets: [UInt64])
}
enum StreamOpening { case direct, retag(RetagLoader), unplayable(String)
    static func prepare(url: URL, videoCodec: String) -> StreamOpening }   // blocking

// Task 2's signatures gain the loader, because AVFoundation holds the delegate weakly:
VideoSource.init(source: MediaSource, device: MTLDevice, asset: AVURLAsset? = nil, loader: RetagLoader? = nil)
AppDelegate.play(_ source: MediaSource, asset: AVURLAsset? = nil, loader: RetagLoader? = nil, resumeAt: Double?)
```

`VideoSource` stores the loader for as long as it plays. `prepare` returns `.direct` for non-HEVC or `.notHev1`, `.retag` for `.fixable`, `.unplayable` for `.needsRemux`, `.unreadable` or a failed probe.

- [ ] **Step 1: Write the failing tests**

```swift
check(HTTPByteSource.totalLength(contentRange: "bytes 0-1/3928539866") == 3928539866, "length")
check(HTTPByteSource.accepts(status: 206, contentRange: "bytes 100-199/500", requestedOffset: 100), "good range")
check(!HTTPByteSource.accepts(status: 200, contentRange: nil, requestedOffset: 0), "200 refused")
check(!HTTPByteSource.accepts(status: 206, contentRange: "bytes 0-99/500", requestedOffset: 100), "wrong offset")
// patch: a tag at offset 10, delivered as chunks [0,12) and [12,20), ends up "hvc1" across the boundary
var a = Data("0123456789he".utf8), b = Data("v1456789".utf8)
RetagLoader.patch(&a, startingAt: 0, tagOffsets: [10]); RetagLoader.patch(&b, startingAt: 12, tagOffsets: [10])
check(String(decoding: a + b, as: UTF8.self) == "0123456789hvc1456789", "tag split across chunks")
```

Also: `HEVTag.inspect(source:)` over an in-memory `ByteSource` holding `Data()` returns `.notHev1` or `.unreadable`, never traps.

- [ ] **Step 2: `make test`** — expected: compile errors.
- [ ] **Step 3: Implement.** The delegate forwards each loading request as one ranged `URLSessionDataTask` (`bytes=a-` when `requestsAllDataToEndOfResource`), checks `accepts` in `didReceive response` and fails the request otherwise, patches and responds per chunk, cancels the task in `didCancel`. Content information comes from `length` (`public.mpeg-4`, byte ranges supported), so nothing blocks; the content type follows the scene file's extension (`com.apple.quicktime-movie` for `.mov`, else `public.mpeg-4`), passed in as a `contentType: String` argument of `init` and `prepare`.
- [ ] **Step 4: Wire into `openScene`:** `prepare` on a background queue, then `play` with `loader.makeAsset()` if retagging; `.unplayable` shows "This video can't be played" and logs why. `VideoSource.stop()` calls `invalidate()`.
- [ ] **Step 5: `make && make test`**, then open a `hev1` HEVC scene: it plays and seeks; an `hvc1` scene still plays directly (log says which).
- [ ] **Step 6: Commit** — "Retag hev1 streams in flight."

---

### Task 5: Record activity in Stash

**Files:**
- Create: `player/activity.swift`
- Modify: `player/stashclient.swift`, `player/main.swift` (`VideoSource`, `applicationWillTerminate`), `player/Makefile`, `player/tests/main.swift`

**Interfaces — Produces:**

```swift
struct PlayTimeTracker {
    private(set) var unsent: Double; private(set) var total: Double
    mutating func sample(playing: Bool, now: Double)   // adds the time since the last sample if it was playing then
    mutating func takeUnsent() -> Double
}
enum ResumeRule { static func resumeTime(position: Double, duration: Double) -> Double? }
struct ResumeGate {                                    // may a position be reported?
    private(set) var isOpen: Bool                      // starts true
    mutating func arm()                                // a resume seek is about to be issued
    mutating func seekFinished(_ finished: Bool)       // opens only when finished
}
protocol ActivitySink {                                // done is called off the main thread
    func saveActivity(sceneID: String, resumeTime: Double?, playDuration: Double, done: @escaping (Error?) -> Void)
    func addPlay(sceneID: String, done: @escaping (Error?) -> Void)
}
extension StashClient: ActivitySink
final class ActivityReporter {
    init(sceneID: String, sink: ActivitySink)
    func sample(playing: Bool, position: Double?, duration: Double, now: Double)   // nil: send no position
    func close(position: Double?, duration: Double, now: Double)
    static func drain(timeout: Double)                 // waits for queued reports
}
```

`StashClient`'s `ActivitySink` methods call `done` directly on the URLSession queue, not through the main-queue path the other client calls use: `drain` blocks the main thread at quit, so a main-queue callback would stall for the full timeout and lose the last report.

All reporters share one serial queue; each job sends and waits for `done` (10 s at most), which keeps reports ordered across videos.

- [ ] **Step 1: Write the failing tests**

```swift
var t = PlayTimeTracker()
t.sample(playing: true, now: 0); t.sample(playing: true, now: 4)
t.sample(playing: false, now: 5); t.sample(playing: true, now: 65); t.sample(playing: true, now: 66)
check(t.total == 6, "pause and stall are not counted")
check(t.takeUnsent() == 6 && t.unsent == 0, "taken once")
check(ResumeRule.resumeTime(position: 10, duration: 600) == nil, "before 15 s")
check(ResumeRule.resumeTime(position: 100, duration: 600) == 100, "middle")
check(ResumeRule.resumeTime(position: 580, duration: 600) == 0, "last 30 s resets")
check(ResumeRule.resumeTime(position: 30, duration: 50) == nil, "short clip")
var gate = ResumeGate(); check(gate.isOpen, "nothing to resume")
gate.arm(); check(!gate.isOpen, "closed while resuming")
gate.seekFinished(false); check(!gate.isOpen, "interrupted or failed seek keeps it closed")
gate.seekFinished(true); check(gate.isOpen, "landed")
```

With a recording fake sink, drive the reporter one sample per second, then `drain`:
- never played, then `close` → no calls at all (failed open);
- 45 s of play with `position: nil` → durations sum to 45 and every `resumeTime` is nil (resume seek not landed);
- 45 s of play then `close` → `playDuration` values sum to 45, exactly one `addPlay`, positions in the order sent;
- 20 s of play → no `addPlay`;
- a sink that returns an error → the lost duration is not resent.

- [ ] **Step 2: `make test`** — expected: compile errors.
- [ ] **Step 3: Implement `activity.swift`.** Report when `unsent >= 10`, on playing → not playing, and on `close`; `addPlay` once when `total >= 30`. `close` sends nothing if playback never started.
- [ ] **Step 4: Wire into `VideoSource`** for Stash sources: sample from KVO on `player.timeControlStatus` (`playing == (.playing)`) and a 1 s timer, `now = CACurrentMediaTime()`, `position = gate.isOpen ? (pendingSeek?.seconds ?? player.currentTime().seconds) : nil`. Add `VideoSource.resume(at seconds: Double)`, which calls `gate.arm()` and then `seek(to:)`; `AppDelegate.play` uses it for `resumeAt > 15`. `seek(to:)` passes its completion's `finished` to `gate.seekFinished` (only the newest seek's completion counts, as for `pendingSeek`). `stop()` calls `close` once. `applicationWillTerminate` stops the Stash source and calls `ActivityReporter.drain(timeout: 2)`. Failures log `[stash]` only.
- [ ] **Step 5: `make && make test`.**
- [ ] **Step 6: Verify on the scene the user names** (ask first): play 45 s with a pause in the middle, Stop; the web UI shows play count +1, play duration up by about the played seconds, and the right resume position. Stop within a second of reopening: the position is unchanged.
- [ ] **Step 7: Commit** — "Record resume position, play time and play count in Stash."

---

### Task 6: Grid view (Recent, Random)

**Files:**
- Create: `player/stashview.swift`
- Modify: `player/stashmodel.swift`, `player/overlay.swift`, `player/main.swift` (`Renderer.stopVideo`, `PlayerView.scrollWheel`, `applicationDidFinishLaunching`, `remux`), `player/Makefile`, `player/tests/main.swift`

**Interfaces — Produces:**

```swift
// stashmodel.swift
enum StashTab: CaseIterable { case recent, random, performers, studios, tags }
struct StashBrowser {
    private(set) var tab: StashTab        // starts .recent
    private(set) var selected: StashName?
    private(set) var listPage, gridPage: Int   // from 1
    private(set) var seed: Int            // < 100_000_000
    private(set) var generation: Int      // bumps on every change of what is shown
    mutating func select(_ tab: StashTab, newSeed: Int)  // reclicking Random reshuffles
    mutating func open(_ name: StashName); mutating func back()
    mutating func page(by delta: Int, total: Int)        // clamped; total is the server count
    mutating func clamp(total: Int) -> Bool              // true if the current page was past the end; reload
    var listing: SceneListing? { get }    // nil while a name list is showing
}
enum StashLayout {                         // CG coordinates, origin bottom-left, 1024×512
    static var tabs: [CGRect]; static var tiles: [CGRect]; static var titles: [CGRect]; static var names: [CGRect]
    static let files, back, prev, pageLabel, next, close: CGRect
}
// stashview.swift
final class StashView {
    init(client: StashClient)
    var onChange: (() -> Void)?; var onOpenScene: ((StashScene) -> Void)?
    var onFiles: (() -> Void)?; var onClose: (() -> Void)?
    var rects: [CGRect] { get }                     // one per clickable element
    func click(_ index: Int)
    func draw(_ ctx: CGContext, hovered: Int)
    func scroll(_ delta: Int)
    func appear(); func disappear()                 // (re)load; cancel requests and thumbnails
}
// overlay.swift
func openStash(); func openBrowser()               // last used: UserDefaults "lastBrowser" = "files" | "stash"
```

Layout, given top-left as in the approved mockup (convert with `y = 512 - top - h`):
tabs `(20 + i*198, 16, 190, 52)`; tiles `(20 + c*248, 84 + r*180, 240, 136)` in 4×2; titles 28 high directly under (+2); names `(20 + c*332, 84 + r*58, 320, 52)` in 3×6; bottom row top 446, height 50: Files `(20, w 200)`, Back `(232, w 110)`, ◀ `(352, w 70)`, page `(430, w 164)`, ▶ `(602, w 70)`, Close `(804, w 200)`.

- [ ] **Step 1: Write the failing tests**

```swift
var b = StashBrowser()
b.page(by: -1, total: 100); check(b.gridPage == 1, "no page 0")
b.page(by: 99, total: 17); check(b.gridPage == 3, "17 scenes are 3 pages")
b.select(.random, newSeed: 7); b.page(by: 1, total: 100)
check(b.listing == .random(seed: 7) && b.gridPage == 2, "seed kept while paging")
let g = b.generation; b.select(.random, newSeed: 9)
check(b.seed == 9 && b.gridPage == 1 && b.generation != g, "reclick reshuffles, old replies are stale")
b.page(by: 2, total: 24); check(b.clamp(total: 8) && b.gridPage == 1, "library shrank")
check(!b.clamp(total: 8), "already in range")
```

Plus: after `select(.performers)`, `page(by: 1, …)`, `open(name)`, `back()` the list page is 2 again and `listing == nil`; every `StashLayout` rect lies inside 1024×512 and no two tiles, titles or bottom buttons overlap.

- [ ] **Step 2: `make test`** — expected: compile errors.
- [ ] **Step 3: Implement the model, then `StashView`** for Recent and Random (name tabs may draw an empty list until Task 7).
  - A reply is applied only if `generation` still matches; then `clamp(total:)`, reloading if it moved.
  - Page numbers use the server `count`. A page whose entries were all skipped shows "Nothing playable on this page" and still pages.
  - Thumbnails: at most 3 downloads at once, decoded off main with ImageIO to ≤ 480 px, left half only when `width / height >= 1.9`, `NSCache` of 200, cancelled on page change and `disappear`.
  - Tile: screenshot (placeholder on failure), duration, height as `<h>p`, progress bar from `resumeTime`, title truncated with an ellipsis.
  - Failure: "Can't reach Stash" with Retry and Files.
- [ ] **Step 4: Wire into `UIOverlay`** as a `.stash` panel mode that treats `.picker` as it does today (no auto-hide, stays up with no video, click outside hides only with a video). The picker gets a fifth bottom button "Stash" only when `StashConfig.server != nil`.
  - The `StashView` instance lives as long as the overlay, so tab and page survive playback.
  - `Renderer.stopVideo()` goes to `openStash()` for a Stash source, `openPicker()` otherwise; `remux` always ends on the picker.
  - Everywhere the player opens the picker unprompted (launch with no file, `tick` with no video) uses `openBrowser()`.
  - Mouse wheel pages the grid.
- [ ] **Step 5: `make && make test`**, then verify in the preview window: both tabs, Random forward and back shows the same videos, opening a tile plays it, Stop returns to the same page, Files and back, wrong `stashURL` shows Retry, unset `stashURL` shows no Stash button.
- [ ] **Step 6: Commit** — "Add the Stash grid to the headset panel."

---

### Task 7: Performers, Studios, Tags

**Files:** Modify `player/stashview.swift`.

**Interfaces:** Consumes `StashClient.names`, `StashBrowser.open/back`, `StashLayout.names/back`.

- [ ] **Step 1: Implement** the 3×6 list (`name` truncated, count right-aligned), its paging (18 per page), opening a name into the grid with the name shown, and Back (visible only inside a name).
- [ ] **Step 2: `make && make test`**, verify each of the three tabs: counts descending, a name opens its videos, Back returns to the same list page, Stop from such a video returns to that grid page.
- [ ] **Step 3: Commit** — "Browse Stash by performer, studio and tag."

---

### Task 8: Buffering notice, docs, full check

**Files:** Modify `player/main.swift`, `README.md`, `CLAUDE.md`.

- [ ] **Step 1: Show "Buffering…"** as the sticky OSD while a Stash source is `.waitingToPlayAtSpecifiedRate` for more than 1 s; clear it only if this code set it (the MKV remux uses the same slot).
- [ ] **Step 2: Document.** README: what the Stash view does, the `defaults write local.psvr2player stashURL …` command with an example private address, limits (MP4/M4V/MOV, no password support, `http` only on private networks and Tailscale), and a line crediting `GAVProject/gav-psvr2-player-mac`. CLAUDE.md: the new files, `make test`, `MediaSource`, and that the Foundation files must stay free of AppKit.
- [ ] **Step 3: Run the spec's "Verification" list** end to end, including turning the network off mid-playback (notice appears, Stop and quit still work) and one local file. Record what was and wasn't checked; headset-only checks (target size, readability, `[stat] miss` while thumbnails load) need the user.
- [ ] **Step 4: `make clean && make && make test`.**
- [ ] **Step 5: Commit** — "Add buffering notice and document the Stash browser."
