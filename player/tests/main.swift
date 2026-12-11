// Checks for the Foundation-only files: `make test` (no XCTest, no server)
import AVFoundation
import Foundation

var passed = 0, failed = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok {
        passed += 1
    } else {
        failed += 1
        print("FAIL line \(line): \(what)")
    }
}

// MARK: - Server setting

check(StashConfig.serverURL(from: "http://192.168.1.10:9999/")?.absoluteString == "http://192.168.1.10:9999", "slash")
check(StashConfig.serverURL(from: "http://nas:9999/graphql")?.absoluteString == "http://nas:9999", "graphql suffix")
check(StashConfig.serverURL(from: " nas:9999 ")?.absoluteString == "http://nas:9999", "no scheme")
check(StashConfig.serverURL(from: "https://nas/stash/")?.absoluteString == "https://nas/stash", "proxy prefix kept")
check(StashConfig.serverURL(from: "") == nil && StashConfig.serverURL(from: "ftp://x") == nil
      && StashConfig.serverURL(from: "http://") == nil && StashConfig.serverURL(from: nil) == nil, "garbage")

// MARK: - Parsing

let scenesJSON = Data("""
{"data":{"findScenes":{"count":3,"scenes":[
 {"id":"1","title":"","resume_time":null,"files":[{"basename":"a_180_sbs.mp4","duration":61.5,"width":3840,"height":1920,
   "video_codec":"hevc","fingerprints":[{"type":"oshash","value":"abc"}]}],"paths":{"screenshot":null,"stream":"http://s/scene/1/stream"}},
 {"id":"2","title":"T","resume_time":12,"files":[{"basename":"b.mp4","duration":5,"width":1,"height":1,"video_codec":"h264",
   "fingerprints":[]}],"paths":{"screenshot":"http://s/x","stream":"http://s/scene/2/stream"}},
 {"id":"3","title":"no file","resume_time":0,"files":[],"paths":{"stream":"http://s/scene/3/stream"}}]}}}
""".utf8)
let parsed = try! StashParse.scenes(scenesJSON)
check(parsed.count == 3 && parsed.scenes.count == 2,
      "unreadable scene is skipped; count stays the server total, which drives paging")
check(parsed.scenes[0].displayTitle == "a_180_sbs.mp4" && parsed.scenes[0].resumeTime == 0, "fallbacks")
check(parsed.scenes[1].displayTitle == "T" && parsed.scenes[1].resumeTime == 12, "given values")

let server = URL(string: "http://s")!
let first = parsed.scenes[0].source(server: server)
check(first.persistenceKey == "stash:oshash:abc", "oshash key")
check(first.displayName == "a_180_sbs.mp4" && !first.isLocal, "format detection sees the file name")
check(parsed.scenes[1].source(server: server).persistenceKey == "stash:http://s/scene/2", "fallback key")
let local = MediaSource.local(URL(fileURLWithPath: "/v/a.mp4"))
check(local.persistenceKey == "/v/a.mp4" && local.displayName == "a.mp4" && local.isLocal, "local key unchanged")

do {
    _ = try StashParse.scenes(Data(#"{"errors":[{"message":"boom"}],"data":null}"#.utf8))
    check(false, "errors must throw")
} catch StashError.server(let message) {
    check(message == "boom", "server message")
} catch {
    check(false, "wrong error \(error)")
}
check((try? StashParse.scenes(Data("<html>".utf8))) == nil, "not JSON")

let one = try! StashParse.scene(Data(#"{"data":{"findScene":null}}"#.utf8))
check(one == nil, "missing scene")

let names = try! StashParse.names(Data("""
{"data":{"findStudios":{"count":40,"studios":[{"id":"7","name":"N","scene_count":3}]}}}
""".utf8), kind: .studios)
check(names.count == 40 && names.names == [StashName(id: "7", name: "N", count: 3)], "names")

// MARK: - Queries

func variables(_ body: [String: Any]) -> [String: Any] { body["variables"] as? [String: Any] ?? [:] }
let random = variables(StashQuery.scenes(.random(seed: 42), page: 3))
let find = random["f"] as! [String: Any]
check(find["sort"] as? String == "random_42" && find["page"] as? Int == 3 && find["per_page"] as? Int == 8,
      "random paging")
let path = (random["s"] as! [String: Any])["path"] as! [String: String]
check(path["modifier"] == "MATCHES_REGEX" && path["value"] == #"(?i)\.(mp4|m4v|mov)$"#, "only playable files")
let byTag = variables(StashQuery.scenes(.by(.tags, id: "5"), page: 1))
let tagFilter = (byTag["s"] as! [String: Any])["tags"] as! [String: Any]
check(tagFilter["value"] as? [String] == ["5"] && tagFilter["depth"] as? Int == 0
      && (byTag["f"] as! [String: Any])["sort"] as? String == "created_at", "by tag")
check(variables(StashQuery.names(.performers, page: 2))["f"].flatMap { ($0 as? [String: Any])?["per_page"] as? Int } == 18,
      "18 names per page")
check(variables(StashQuery.saveActivity(id: "1", resumeTime: nil, playDuration: 10))["t"] == nil, "no resume_time")
check(variables(StashQuery.saveActivity(id: "1", resumeTime: 0, playDuration: 10))["t"] as? Double == 0, "reset sent")
check((StashQuery.addPlay(id: "1")["query"] as! String).contains("{ count }"), "addPlay selects count")

// MARK: - Frame watchdog (when to try another pixel format)

check(FrameWatchdog.waitingForData(isStream: true, isPlaying: false), "buffering stream: don't count")
check(!FrameWatchdog.waitingForData(isStream: true, isPlaying: true), "playing stream with no picture: count")
check(!FrameWatchdog.waitingForData(isStream: false, isPlaying: false), "local files as before")

// MARK: - hev1 over HTTP

check(HTTPByteSource.totalLength(contentRange: "bytes 0-1/3928539866") == 3928539866, "length")
check(HTTPByteSource.totalLength(contentRange: "bytes 0-1/*") == nil, "unknown length")
check(HTTPByteSource.accepts(status: 206, contentRange: "bytes 100-199/500", requestedOffset: 100), "good range")
check(!HTTPByteSource.accepts(status: 200, contentRange: nil, requestedOffset: 0), "200 refused")
check(!HTTPByteSource.accepts(status: 206, contentRange: "bytes 0-99/500", requestedOffset: 100), "wrong offset")

var head = Data("0123456789he".utf8), tail = Data("v1456789".utf8)
RetagLoader.patch(&head, startingAt: 0, tagOffsets: [10])
RetagLoader.patch(&tail, startingAt: 12, tagOffsets: [10])
check(String(decoding: head + tail, as: UTF8.self) == "0123456789hvc1456789", "tag split across chunks")
var other = Data("abcdef".utf8)
RetagLoader.patch(&other, startingAt: 100, tagOffsets: [10])
check(other == Data("abcdef".utf8), "chunk away from the tag is untouched")

struct MemorySource: ByteSource {
    let data: Data
    func size() throws -> UInt64 { UInt64(data.count) }
    func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset < UInt64(data.count) else { return Data() }
        return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + count))
    }
}
if case .notHev1 = HEVTag.inspect(source: MemorySource(data: Data())) { check(true, "empty") }
else { check(false, "empty source is not hev1") }
// A minimal moov > trak > mdia > minf > stbl > stsd with one hev1 entry and no hvcC
func box(_ type: String, _ body: Data) -> Data {
    var size = UInt32(body.count + 8).bigEndian
    return Data(bytes: &size, count: 4) + Data(type.utf8) + body
}
let entry = box("hev1", Data(repeating: 0, count: 78))
let stsd = box("stsd", Data([0, 0, 0, 0, 0, 0, 0, 1]) + entry)
let moov = box("moov", box("trak", box("mdia", box("minf", box("stbl", stsd)))))
if case .needsRemux = HEVTag.inspect(source: MemorySource(data: moov)) { check(true, "no hvcC") }
else { check(false, "hev1 without hvcC needs a remux") }

// MARK: - Played time and reporting

var t = PlayTimeTracker()
t.sample(playing: true, now: 0); t.sample(playing: true, now: 4)
t.sample(playing: false, now: 5); t.sample(playing: true, now: 65); t.sample(playing: true, now: 66)
check(t.total == 6, "pause and stall are not counted (got \(t.total))")
check(t.takeUnsent() == 6 && t.unsent == 0 && t.total == 6, "taken once")
check(ResumeRule.resumeTime(position: 10, duration: 600) == nil, "before 15 s")
check(ResumeRule.resumeTime(position: 100, duration: 600) == 100, "middle")
check(ResumeRule.resumeTime(position: 580, duration: 600) == 0, "last 30 s resets")
check(ResumeRule.resumeTime(position: 30, duration: 50) == nil, "short clip")
check(ResumeRule.resumeTime(position: .nan, duration: 600) == nil
      && ResumeRule.resumeTime(position: 100, duration: .nan) == nil, "unknown time")
var gate = ResumeGate(); check(gate.isOpen, "nothing to resume")
gate.arm(); check(!gate.isOpen, "closed while resuming")
gate.seekFinished(false); check(!gate.isOpen, "interrupted or failed seek keeps it closed")
gate.seekFinished(true); check(gate.isOpen, "landed")

final class FakeSink: ActivitySink {
    var saves: [(position: Double?, duration: Double)] = []
    var plays = 0
    var failure: Error?
    func saveActivity(sceneID: String, resumeTime: Double?, playDuration: Double,
                      done: @escaping (Error?) -> Void) {
        saves.append((resumeTime, playDuration))
        done(failure)
    }
    func addPlay(sceneID: String, done: @escaping (Error?) -> Void) {
        plays += 1
        done(failure)
    }
}
// Samples once a second, as the player does; position follows the clock
func watch(_ seconds: Int, resumeKnown: Bool = true, failing: Bool = false) -> FakeSink {
    let sink = FakeSink()
    if failing { sink.failure = StashError.badResponse }
    let reporter = ActivityReporter(sceneID: "1", sink: sink)
    for i in 0...seconds {
        reporter.sample(playing: seconds > 0, position: resumeKnown ? Double(100 + i) : nil,
                        duration: 600, now: Double(i))
    }
    reporter.close(position: resumeKnown ? Double(100 + seconds) : nil, duration: 600, now: Double(seconds))
    ActivityReporter.drain(timeout: 5)
    return sink
}
let never = watch(0)
check(never.saves.isEmpty && never.plays == 0, "never played: nothing reported")
let watched = watch(45)
check(watched.saves.reduce(0) { $0 + $1.duration } == 45 && watched.plays == 1, "45 s: durations add up, one play")
let positions = watched.saves.compactMap { $0.position }
check(positions == positions.sorted() && positions.last == 145, "positions in order, ending where it stopped")
check(watch(20).plays == 0, "20 s is not a play")
let blind = watch(45, resumeKnown: false)
check(blind.saves.reduce(0) { $0 + $1.duration } == 45 && blind.saves.allSatisfy { $0.position == nil },
      "resume seek not landed: time counts, no position")
let broken = watch(25, failing: true)
check(broken.saves.reduce(0) { $0 + $1.duration } == 25, "a failed report is not resent")

let stalled = FakeSink()
let reporter = ActivityReporter(sceneID: "1", sink: stalled)
reporter.sample(playing: true, position: 100, duration: 600, now: 0)
reporter.sample(playing: true, position: 103, duration: 600, now: 3)
reporter.sample(playing: false, position: 103, duration: 600, now: 4)
ActivityReporter.drain(timeout: 5)
check(stalled.saves.count == 1 && stalled.saves[0].duration == 4, "pausing reports what was played")
reporter.close(position: 103, duration: 600, now: 90)
reporter.close(position: 103, duration: 600, now: 91)
ActivityReporter.drain(timeout: 5)
check(stalled.saves.reduce(0) { $0 + $1.duration } == 4, "paused time and a second close add nothing")

// MARK: - Browser state and panel layout

var b = StashBrowser()
check(b.tab == .recent && b.listing == .recent, "starts on Recent")
b.page(by: -1, total: 100); check(b.gridPage == 1, "no page 0")
b.page(by: 99, total: 17); check(b.gridPage == 3, "17 scenes are 3 pages")
b.page(by: 1, total: 0); check(b.gridPage == 1, "empty result is one page")
b.select(.random, newSeed: 7); b.page(by: 1, total: 100)
check(b.listing == .random(seed: 7) && b.gridPage == 2, "seed kept while paging")
let before = b.generation; b.select(.random, newSeed: 9)
check(b.seed == 9 && b.gridPage == 1 && b.generation != before, "reclick reshuffles, old replies are stale")
b.page(by: 2, total: 24); check(b.clamp(total: 8) && b.gridPage == 1, "library shrank")
check(!b.clamp(total: 8), "already in range")
b.select(.recent, newSeed: 11); b.select(.random, newSeed: 12)
check(b.seed == 12, "coming back to Random from another tab takes the new seed")

b.select(.performers, newSeed: 1)
check(b.listing == nil && b.nameKind == .performers, "a name list has no scene listing")
b.page(by: 1, total: 40); check(b.listPage == 2, "18 names per page")
b.page(by: 5, total: 40); check(b.listPage == 3, "40 names are 3 pages")
b.open(StashName(id: "4", name: "P", count: 20))
check(b.listing == .by(.performers, id: "4") && b.gridPage == 1, "name opens its scenes")
b.page(by: 1, total: 20); b.back()
check(b.listing == nil && b.selected == nil && b.listPage == 3, "back to the same list page")
check(StashBrowser.pageCount(total: 17, perPage: 8) == 3 && StashBrowser.pageCount(total: 0, perPage: 8) == 1,
      "page count")

let panel = CGRect(x: 0, y: 0, width: 1024, height: 512)
let bottom = [StashLayout.files, StashLayout.back, StashLayout.prev, StashLayout.pageLabel,
              StashLayout.next, StashLayout.close]
let all = StashLayout.tabs + StashLayout.tiles + StashLayout.titles + bottom
check(StashLayout.tabs.count == 5 && StashLayout.tiles.count == 8 && StashLayout.titles.count == 8
      && StashLayout.names.count == 18, "element counts")
check((all + StashLayout.names).allSatisfy { panel.contains($0) }, "inside the panel")
func disjoint(_ rects: [CGRect]) -> Bool {
    rects.indices.allSatisfy { i in rects.indices.allSatisfy { j in i == j || !rects[i].intersects(rects[j]) } }
}
check(disjoint(all), "tabs, tiles, titles and buttons don't overlap")
check(disjoint(StashLayout.tabs + StashLayout.names + bottom), "name list doesn't overlap")
check(StashLayout.tiles[0].minY > StashLayout.tiles[4].minY, "first row is on top")

// MARK: - Buffering notice

var notice = BufferingNotice()
check(notice.sample(waiting: true, now: 0) == nil, "not at once")
check(notice.sample(waiting: true, now: 0.9) == nil, "a short wait stays silent")
check(notice.sample(waiting: true, now: 1.1) == true, "shown after a second")
check(notice.sample(waiting: true, now: 5) == nil, "only changes are reported")
check(notice.sample(waiting: false, now: 6) == false, "cleared")
check(notice.sample(waiting: false, now: 7) == nil, "and stays cleared")
check(notice.sample(waiting: true, now: 8) == nil, "the next wait starts over")

// MARK: - Stopping a hev1 stream

// Connections are taken by the kernel and never answered
func silentServerPort() -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(fd, $0, size)
            _ = listen(fd, 8)
            _ = getsockname(fd, $0, &size)
        }
    }
    return UInt16(bigEndian: address.sin_port)
}
func startLoading(_ asset: AVURLAsset) -> DispatchSemaphore {
    let finished = DispatchSemaphore(value: 0)
    Task.detached {
        _ = try? await asset.load(.duration)
        finished.signal()
    }
    return finished
}
let silent = URL(string: "http://127.0.0.1:\(silentServerPort())/scene/1/stream")!

let busyLoader = RetagLoader(url: silent, length: 100_000, tagOffsets: [], contentType: "public.mpeg-4")
let busyAsset = busyLoader.makeAsset()
let busy = startLoading(busyAsset)
Thread.sleep(forTimeInterval: 0.5)
busyLoader.invalidate()
check(busy.wait(timeout: .now() + 3) == .success, "stopping ends a load still waiting for bytes")

let goneLoader = RetagLoader(url: silent, length: 100_000, tagOffsets: [], contentType: "public.mpeg-4")
let goneAsset = goneLoader.makeAsset()
goneLoader.invalidate()
check(startLoading(goneAsset).wait(timeout: .now() + 3) == .success,
      "a request arriving after stop is refused, not a crash")

// MARK: - Report order

check(StashClient.mutationTimeout < ActivityReporter.sendWait,
      "a report gives up before the queue moves on to the next one")

final class SlowSink: ActivitySink {
    var delivered = false
    func saveActivity(sceneID: String, resumeTime: Double?, playDuration: Double,
                      done: @escaping (Error?) -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            self.delivered = true
            done(nil)
        }
    }
    func addPlay(sceneID: String, done: @escaping (Error?) -> Void) { done(nil) }
}
let slow = SlowSink()
let leaving = ActivityReporter(sceneID: "1", sink: slow)
leaving.sample(playing: true, position: 100, duration: 600, now: 0)
leaving.close(position: 105, duration: 600, now: 5)
var seenDelivered: Bool?
ActivityReporter.afterPending { seenDelivered = slow.delivered }
let limit = Date().addingTimeInterval(3)
while seenDelivered == nil && Date() < limit {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
}
check(seenDelivered == true, "what follows Stop waits for the last report to arrive")

// MARK: - Per-video stores

let suite = "psvr2player.tests"
UserDefaults.standard.removePersistentDomain(forName: suite)
let scratch = UserDefaults(suiteName: suite)!
scratch.set(["/old.mp4": 5.0], forKey: "resumePositions")
var store = KeyedStore<Double>(name: "resumePositions", defaults: scratch)
store["/v/a.mp4"] = 42
check(scratch.dictionary(forKey: "resumePositions") as? [String: Double] == ["/old.mp4": 5, "/v/a.mp4": 42],
      "saved under the store's name, next to earlier entries")
check(scratch.object(forKey: "/v/a.mp4") == nil, "no stray key per video")
store["/v/a.mp4"] = nil
check(store["/v/a.mp4"] == nil && store["/old.mp4"] == 5, "removal")
UserDefaults.standard.removePersistentDomain(forName: suite)

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
