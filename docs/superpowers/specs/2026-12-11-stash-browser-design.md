# Stash browser in the headset — design

## Intent

Browse a [Stash](https://github.com/stashapp/stash) library from inside the
headset and play videos from it, without taking the headset off, mounting
shares or running anything extra on the server. Libraries can hold tens of
thousands of videos, so browsing is by thumbnail, not by folder.

## Goals

- A **Stash** view in the existing in-headset panel: thumbnail grid and paging.
- Tabs: Recent, Random, Performers, Studios, Tags.
- Playback streamed directly from Stash, including most `hev1` HEVC files.
- Resume position, play duration and play count are recorded in Stash.

## Non-goals (first version)

- Typed search.
- Stash servers that require a password or API key.
- Stash captions / external subtitles (subtitles embedded in the file still work).
- Containers AVFoundation can't open (MKV, AVI, WMV, FLV, WebM, TS) and Stash's
  transcoded streams.
- Editing anything in Stash other than playback activity (no tags, ratings,
  deletes).

## Anti-goals

- Modifying media files on the server, ever.
- Browsing that causes dropped frames during playback.
- Any change in how local files behave.

## Constraints

- Code, UI strings, logs and docs in English.
- No new dependencies. `make` stays the only build step and must be clean.
- The panel is a 1024×512 texture driven by a virtual cursor; all overlay and
  playback state lives on the main thread.
- Network and image decoding never block the main/render thread.
- Plain HTTP must work from the `.app` bundle to private-network servers (see
  Network settings). A server on a public host name needs `https`.

## Network settings (`Info.plist`)

Measured with throwaway app bundles on macOS 27: without keys, App Transport
Security rejects `http` (error -1022) to Tailscale addresses (`100.64/10`) and
to `*.ts.net` names, for both `URLSession` and `AVPlayer`. Private LAN addresses
and unqualified host names already work. `NSAllowsLocalNetworking` does not help
with Tailscale. Address-range keys do take effect: with only `100.64.0.0/10` an
IP in that range loads, and with an unrelated range it is still rejected. These
two exceptions are sufficient, and arbitrary loads stay off:

```xml
<key>NSAppTransportSecurity</key>
<dict>
  <key>NSExceptionDomains</key>
  <dict>
    <key>100.64.0.0/10</key>
    <dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
          <key>NSIncludesSubdomains</key><true/></dict>
    <key>ts.net</key>
    <dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
          <key>NSIncludesSubdomains</key><true/></dict>
  </dict>
</dict>
<key>NSLocalNetworkUsageDescription</key>
<string>To browse and play videos from a Stash server.</string>
```

Not verified: the local network prompt when reaching another machine on the LAN,
and the address-range exception on macOS older than 27 (if it is not honoured
there, a `ts.net` name still works).

## Approaches considered

| Approach | Trade-off |
|---|---|
| **Player talks to Stash directly** (chosen) | Nothing to install on the server. Formats macOS can't open stay unplayable. |
| Helper service on the server | Could convert unplayable files, but is a second program to write and keep running. |
| Stash web UI rendered into the panel | Reuses all of Stash's UI, but unreadable and hard to drive at panel size. |

Mounting a network share was also ruled out: it loses thumbnails, performers
and tags.

## Configuration

One setting, the server's base URL, in `UserDefaults`:

```sh
defaults write local.psvr2player stashURL "http://192.168.1.10:9999"
```

Unset: no Stash button appears and the player behaves exactly as today.
The README documents the command.

## Browsing

### Grid (layout chosen from mockups)

```
[Recent] [Random] [Performers] [Studios] [Tags]
 ▢ ▢ ▢ ▢        4 × 2 thumbnails, title under each
 ▢ ▢ ▢ ▢
[Files]            ◀   3 / 120   ▶            [Close]
```

- Each tile: screenshot, duration, resolution, title (file name if untitled),
  and a progress bar when Stash has a resume position.
- Side-by-side frames (aspect ≥ 1.9) show the left eye only, as the file
  picker does.
- Mouse wheel pages as well as ◀ ▶.
- **Recent** is newest added first.
- **Random** uses Stash's seeded sort, `random_<seed>` (seed below 10^8). The
  seed is kept for the browsing session, so each page is one ordinary query and
  the order is stable at any library size; clicking the tab again picks a new
  seed. If the library changes in between, offsets shift and a video may repeat
  or be skipped at a page edge; accepted. A page past the new end is clamped.
- Only `.mp4`, `.m4v` and `.mov` files are listed, filtered in the query, so
  every tile can be opened.
- Page numbers come from the server's total, since paging happens on the server.
  An entry the player can't read leaves its page short, never renumbers pages.

### Performers, Studios, Tags

A list of names with video counts, 3 columns × 6 rows per page, most videos
first, entries with no videos left out (counts are Stash's own, so they may
include formats the grid doesn't list). Picking a name shows its videos (newest
first) in the grid, with a **Back** button that returns to the same list page.

### Getting there and back

- The file picker gets a **Stash** button; the grid's **Files** button returns.
- **Stop** during a Stash video returns to the tab and page it was opened from.
- Started without a file, the player opens whichever of the two was used last.
- The panel hides on inactivity as it does now; reopening restores the page.

### Failure

If Stash can't be reached, the view says so, with **Retry** and **Files**.
A failed thumbnail leaves a placeholder. A video whose stream fails to open
shows a notice and returns to the grid. The log tag is `[stash]`.

## Playback source

Today filename, format detection, persistence, subtitles and navigation are all
derived from the video's `URL`. Replace that with one value describing what is
being played; `VideoSource` owns it, and call sites ask it instead of inspecting
the URL:

| Field | Local file | Stash scene |
|---|---|---|
| origin | file | server, scene ID |
| playback URL | file URL | the scene's `paths.stream` (always `http`) |
| display name (UI, log, format detection) | file name | `files[0].basename` |
| persistence key (`FormatStore`) | `url.path`, as today | `stash:oshash:<hash>` |
| resume store | `ResumeStore` | Stash only |
| sidecar `.srt` search | yes | no (embedded tracks only) |
| MKV remux, `H` retag prompt, `lastDir`/`lastFile` | yes | no |
| where Stop goes | file picker | Stash view |

Local keys are unchanged, so saved formats and positions survive.

The Stash key uses the file's `oshash` fingerprint rather than server plus scene
ID: it can't collide between different videos on different servers, and it
survives changing `stashURL` (say, from a Tailscale to a LAN address). If a file
has no `oshash`, use the server URL plus scene ID. The custom URL used for the
`hev1` proxy is private to the loader and never stored or shown.

## Stop and browser context

The Stash view holds its own context (tab, selected name, list page, grid page,
random seed) independently of what is playing. **Stop** asks the source where to
go: a Stash video reopens the view with that context, a local file opens the
picker as today. Opening a local file from outside while a Stash video plays
makes it a local source. The picker derives its start folder only from local
sources.

## Playback

- Format detection uses the display name, then track metadata, as now.
- When playback stalls waiting for data, show a "Buffering…" notice. Files with
  a bitrate above what the network delivers will stall; that is expected.

### `hev1` over the network

AVFoundation refuses HEVC tagged `hev1`. When VPS/SPS/PPS are in the `hvcC` box
only the 4-byte tag is wrong, so it is corrected in flight:

1. For HEVC scenes, probe with `Range: bytes=0-1`. Require status 206 and a
   `Content-Range` that gives the total length.
2. Read the `moov` box with range requests and run the existing `HEVTag`
   inspection on it (it needs a byte source other than a local file).
3. If not `hev1`, play the stream URL directly. If fixable, open the asset under
   a custom URL scheme with an `AVAssetResourceLoaderDelegate` that forwards
   range requests to Stash and rewrites the tag bytes as they pass.
4. If the parameter sets are missing, the probe fails or `moov` can't be parsed,
   show "This video can't be played", log why, and stay in the grid.

During playback every response must be a 206 starting at the requested offset.
Anything else fails that request with an error; bytes at an unknown offset are
never passed on. The delegate must handle cancelled and open-ended requests, and
must not block while fetching.

A throwaway prototype confirmed in-flight retagging on an 8K `hev1` file:
playback started and seeking worked. Stash 0.32 answers range requests with 206.

## Activity in Stash

### Counting played time

A per-opening session object, on the main thread:

- **Counting** while `player.timeControlStatus == .playing`; **not counting**
  while paused or waiting (buffering, stall). Observe changes of that property
  and measure with a monotonic clock, which also excludes system sleep.
- Time is wall-clock seconds, not media seconds, so playback rate and seeks do
  not inflate it. Stash's web player counts the same way.
- Two totals: `unsent` (since the last report) and `total` (this opening).
- A report takes `unsent` and zeroes it before sending. Stash *adds*
  `playDuration`, so a failed report is dropped, never resent.

### When and what to report

- Report when `unsent` reaches 10 s, on leaving the playing state, on closing
  the source (Stop, switching videos) and on quit:
  `sceneSaveActivity(id, resume_time, playDuration)`.
- Reports are sent one at a time, in order, so an older position can't overwrite
  a newer one.
- On open, resume from the scene's `resume_time`. `ResumeStore` is neither read
  nor written for Stash scenes (today `loadVideo`, `savePosition` and the
  end-of-file observer all use it).
- When there is a position to resume, no position is reported until a seek has
  completed successfully (played time still is). After that, a pending seek
  reports its target. Nothing at all is reported for a video that never played.
  Otherwise the saved position could be overwritten.
- Same position rules as local files: no position sent before 15 s or for clips
  under 60 s; within 30 s of the end it is reset to 0.
- `sceneAddPlay(id)` once per opening, when `total` reaches 30 s.
- A failed report is logged and never interrupts playback. Quit waits at most
  2 s for the last one.

## Verification

No test suite exists. Check with `make`, then in the preview window against a
real server: each tab, paging (Random forward and back), Back, Stop returning to
the same page, an H.264 scene, an `hev1` scene, played time across pause and
buffering,
resume in both directions with the web UI, play count, server unreachable, and a
local file to confirm nothing changed. Headset-only checks: target size, readability
and frame misses (`[stat] miss`) while thumbnails load.

## Left to the builder

File split (a separate file for the Stash client and one for the view is
suggested, since `overlay.swift` is already large), thumbnail cache size, exact
styling, and request timeouts.
