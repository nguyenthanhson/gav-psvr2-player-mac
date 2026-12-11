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
- Plain HTTP must work from the `.app` bundle launched through `open`, to an IP
  address or a hostname. Whether this needs an App Transport Security exception
  or a local network usage description in `Info.plist` is unverified: the first
  implementation step is a smoke test of one query and one stream from the
  bundle.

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
defaults write local.psvr2player stashURL "http://192.0.2.10:9999"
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
- **Recent** is newest added first. **Random** keeps its order while paging;
  clicking the tab again reshuffles.
- Only `.mp4`, `.m4v` and `.mov` files are listed, filtered in the query, so
  every tile can be opened.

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

## Playback

- Stream URL: the scene's `paths.stream`.
- Format detection uses the scene's file name (`files[0].basename`), then track
  metadata as for local files.
- Manual format choices are remembered per scene. The stream URL's path
  (`/scene/<id>/stream`) is already a stable per-scene key.
- Local-only behaviour must be skipped for stream URLs: sidecar `.srt` search,
  MKV remux, the `H` retag prompt, `lastDir`/`lastFile`, and anything that
  treats the URL as a file path (the picker's start folder).
- Wherever the player shows or logs the file name, a Stash video shows its
  scene file name, not `stream`.
- When playback stalls waiting for data, show a "Buffering…" notice. Files with
  a bitrate above what the network delivers will stall; that is expected.

### `hev1` over the network

AVFoundation refuses HEVC tagged `hev1`. When VPS/SPS/PPS are in the `hvcC` box
only the 4-byte tag is wrong, so it is corrected in flight:

1. For HEVC scenes, read the `moov` box with HTTP range requests and run the
   existing `HEVTag` inspection on it (it needs a byte source other than a
   local file).
2. If fixable, open the asset under a custom URL scheme with an
   `AVAssetResourceLoaderDelegate` that forwards range requests to Stash and
   rewrites the tag bytes as they pass.
3. If the parameter sets are missing, show "This video can't be played" and
   keep the current view.

A throwaway prototype confirmed this on an 8K `hev1` file: playback started and
seeking worked. The delegate must handle cancelled and open-ended requests, and
must not block while fetching the content length.

## Activity in Stash

- On open, resume from Stash's `resume_time`. Stash is the only resume store for
  Stash videos, so watching in the web UI carries over. `ResumeStore` is neither
  read nor written for stream URLs (today `loadVideo`, `savePosition` and the
  end-of-file observer all use it).
- Every 10 s of playback, on stop, on switching videos and on quit:
  `sceneSaveActivity(id, resume_time, playDuration)`, where `playDuration` is
  the seconds actually played since the last report.
- Same position rules as local files: nothing saved before 15 s or for clips
  under 60 s; within 30 s of the end the position is reset to 0.
- `sceneAddPlay(id)` once per opening, after 30 s of actual playback.
- A failed report is logged and dropped; it never interrupts playback. Quit
  waits at most 2 s for the last one.

## Verification

No test suite exists. Check with `make`, then in the preview window against a
real server: each tab, paging, Back, an H.264 scene, an `hev1` scene, resume in
both directions with the web UI, play count, server unreachable, and a local
file to confirm nothing changed. Headset-only checks: target size, readability
and frame misses (`[stat] miss`) while thumbnails load.

## Left to the builder

File split (a separate file for the Stash client and one for the view is
suggested, since `overlay.swift` is already large), thumbnail cache size, exact
styling, and request timeouts.
