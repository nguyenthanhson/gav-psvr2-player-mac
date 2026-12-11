// What the player tells Stash about watching: resume position, seconds played,
// play count. Foundation only — also built by `make test`
import Foundation

// Wall-clock seconds spent actually playing (not paused, not buffering), so
// seeks and playback rate don't inflate them. Stash's web player counts alike
struct PlayTimeTracker {
    private(set) var unsent = 0.0 // since the last report
    private(set) var total = 0.0  // this opening
    private(set) var isPlaying = false
    private var last = 0.0

    mutating func sample(playing: Bool, now: Double) {
        if isPlaying && now > last {
            unsent += now - last
            total += now - last
        }
        isPlaying = playing
        last = now
    }

    mutating func takeUnsent() -> Double {
        defer { unsent = 0 }
        return unsent
    }
}

enum ResumeRule {
    // The position to store; 0 resets it; nil leaves what Stash has
    static func resumeTime(position: Double, duration: Double) -> Double? {
        guard position.isFinite, duration.isFinite, duration > 60 else { return nil }
        if position >= duration - 30 { return 0 }
        return position > 15 ? position : nil
    }
}

// While the saved position is still being sought, the player's position means
// nothing and must not overwrite it
struct ResumeGate {
    private(set) var isOpen = true

    mutating func arm() {
        isOpen = false
    }

    mutating func seekFinished(_ finished: Bool) {
        if finished { isOpen = true }
    }
}

protocol ActivitySink {
    // done must not need the main thread: quitting waits for it there
    func saveActivity(sceneID: String, resumeTime: Double?, playDuration: Double,
                      done: @escaping (Error?) -> Void)
    func addPlay(sceneID: String, done: @escaping (Error?) -> Void)
}

// One per opening of a scene; main thread
final class ActivityReporter {
    private static let reportEvery = 10.0
    private static let playCountsAfter = 30.0
    // Longer than a request may take (StashClient.mutationTimeout)
    static let sendWait = 10.0
    // One at a time across all videos, so an older position can't land last
    private static let queue = DispatchQueue(label: "stash.activity")

    private let sceneID: String
    private let sink: ActivitySink
    private var tracker = PlayTimeTracker()
    private var hasPlayed = false
    private var countedPlay = false
    private var closed = false

    init(sceneID: String, sink: ActivitySink) {
        self.sceneID = sceneID
        self.sink = sink
    }

    // position nil: not known yet (see ResumeGate)
    func sample(playing: Bool, position: Double?, duration: Double, now: Double) {
        guard !closed else { return }
        let wasPlaying = tracker.isPlaying
        tracker.sample(playing: playing, now: now)
        if playing { hasPlayed = true }
        countPlayIfDue()
        if tracker.unsent >= Self.reportEvery || (wasPlaying && !playing) {
            report(position: position, duration: duration)
        }
    }

    // A video that never played reports nothing
    func close(position: Double?, duration: Double, now: Double) {
        guard !closed else { return }
        closed = true
        tracker.sample(playing: false, now: now)
        guard hasPlayed else { return }
        countPlayIfDue()
        report(position: position, duration: duration)
    }

    static func drain(timeout: Double) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    // On the main thread, once everything reported so far has been delivered:
    // what Stash is asked next includes it
    static func afterPending(_ block: @escaping () -> Void) {
        queue.async { DispatchQueue.main.async(execute: block) }
    }

    private func countPlayIfDue() {
        guard !countedPlay, tracker.total >= Self.playCountsAfter else { return }
        countedPlay = true
        let id = sceneID, sink = sink
        Self.send("play count") { sink.addPlay(sceneID: id, done: $0) }
    }

    // Stash adds the duration to its total: it is taken before sending and a
    // failed report is dropped, never resent
    private func report(position: Double?, duration: Double) {
        let played = tracker.takeUnsent()
        let resume = position.flatMap { ResumeRule.resumeTime(position: $0, duration: duration) }
        guard played > 0 || resume != nil else { return }
        let id = sceneID, sink = sink
        Self.send("activity") {
            sink.saveActivity(sceneID: id, resumeTime: resume, playDuration: played, done: $0)
        }
    }

    private static func send(_ what: String, _ call: @escaping (@escaping (Error?) -> Void) -> Void) {
        queue.async {
            let done = DispatchSemaphore(value: 0)
            call { error in
                if let error {
                    print("[stash] \(what) not saved: \((error as? StashError)?.message ?? "\(error)")")
                }
                done.signal()
            }
            _ = done.wait(timeout: .now() + sendWait)
        }
    }
}

// "Buffering…" once a stream has been waiting for data for a second
struct BufferingNotice {
    private var waitingSince: Double?
    private var shown = false

    // true — show it, false — take it down, nil — no change
    mutating func sample(waiting: Bool, now: Double) -> Bool? {
        if !waiting {
            waitingSince = nil
        } else if waitingSince == nil {
            waitingSince = now
        }
        let wanted = waitingSince.map { now - $0 > 1 } ?? false
        guard wanted != shown else { return nil }
        shown = wanted
        return wanted
    }
}
