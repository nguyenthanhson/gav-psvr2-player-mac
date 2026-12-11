// Checks for the Foundation-only files: `make test` (no XCTest, no server)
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
