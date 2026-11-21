# Implementation and validation record

## Decisions

- App name for this initial implementation: **Music**.
- macOS deployment target: 15.0. Xcode 26.3, Swift 6.2.4, Swift 5 language mode.
- Only MP3/M4A; files remain in their original folder. Symbolic links and hidden/package descendants are skipped.
- File metadata writes are explicit and direct; organizational `#tags` live only in SQLite.
- Standard playback is the default for Mac speakers and AirPods. EQ defaults off.
- Playlists match any selected tag by default, retain custom order, append new matches, and support manual inclusions/exclusions. Track identity, not audio-content hash, defines uniqueness.
- Queue is a playback snapshot. Later tag edits change the saved playlist; Play Next/Add to Queue change current playback ordering.
- No network, analytics, background helper, or streaming service.

## Measured on the supplied folder

Read-only scan into a temporary index on 2026-11-07:

| Check | Result |
| --- | --- |
| Supported files discovered | 9,978 |
| Playable files indexed | 9,977 (one scan warning) |
| Initial metadata scan | 19.73 s |
| Unchanged reconciliation | 2.06 s |
| 200-row page at offset 5,000 | 2.31 ms |
| Search count + first 200 rows | 4.92 ms |
| Full queue metadata fetch | 10.58 ms |

These are local measurements, not universal performance guarantees. Total resident memory has not yet been profiled in Instruments. Artwork and PCM buffers are bounded; queue metadata still scales with the queue length.

## Native app checks performed

- Optimized sandboxed `.app` built, signed, launched and visually inspected through native UI.
- Folder picker/bookmark access, recursive indexing and startup restore verified with generated fixtures.
- FSEvents verified outside the command sandbox: adding a nested fixture changed count 2→3; removing it changed count 3→2 without manual refresh.
- Direct metadata UI save updated the disposable MP3 title and the table refreshed automatically.
- `⌘T` opened tag editor; creating a tag applied it and showed correct 1/1 membership.
- Created a live tag playlist through the interface.
- Connected the app to the requested real music folder and verified 9,977 indexed tracks with artwork. The scan issue was `Metasexual.mp3: Audio duration is unavailable.`
- Mini-player layout visually verified.
- Silent native MP3 diagnostic: validated Xing/LAME encoder delay 576 and padding 1,170; reference waveform aligned at sample 576 (RMSE approximately 0.000009), and trimmed 13,230 source samples produced exactly 14,400 frames at 48 kHz.
- Silent native AAC diagnostic: 13,230 source samples at 44.1 kHz produced 14,400 frames at 48 kHz, exactly 0.3 seconds.

## Tests

Final automated run: 27 tests passed; three audio tests skipped because sandbox codec/audio-unit services were unavailable. The opt-in benchmark is skipped in the normal suite and was run separately. Native silent diagnostics additionally verified AAC and trimmed MP3 sample counts.

Tests cover playlist append order/deduplication/manual overrides/exclusions/all-tag matching, paging and queues beyond 1,000 tracks, scan cancellation/partial failure/missing root/rename/removal/root switch, unchanged metadata skip, direct MP3/M4A editing with audio byte preservation, artwork decoding/removal, malformed tag refusal, EQ settings/restore where hardware services are available, bounded decoding/resampling, album shuffle, and MP3 Xing/LAME parsing.

The tool execution sandbox cannot start FSEvents or load some Apple codec/audio-unit services; native application checks supplement it. Xcode command-line build exits before useful diagnostics in this sandbox. SwiftPM debug/release builds succeed, and project/plist syntax is validated. Open the Xcode project locally to validate its signing setup and build path.

## Remaining release gates

- Broaden validation of sample-accurate compressed gapless boundaries across representative MP3 encoders, AAC/ALAC, mixed formats, seeks and output-device changes. Preserve intentional silence; never guess trimming from waveform silence.
- Exclusive native-format bit-perfect backend for compatible hardware is not implemented. Do not expose a misleading enabled switch. Built-in speakers and Bluetooth do not establish a verified bit-perfect output path.
- Verify physical keyboard media keys and device volume/mute, AirPods disconnect/reconnect, sleep/wake and competing media apps on the user's setup.
- Instruments allocation/CPU profiling during long playback, fast scrolling and repeated metadata edits; verify cache bounds over time.
- Metadata writer interoperability on broader real-world files, additional tag-format coverage, application icon, signing/notarization and release packaging.
- Advanced edge case: renaming onto a pathname previously owned by a different indexed track can be ambiguous; ordinary rename and atomic metadata replacement tests pass.

Original user music was not modified by development or tests.

## Music rename and refresh update

Renamed the app, product, Xcode project and scheme to Music, preserving the original bundle identifier and data locations. Added a generated PNG/icon bundle and explicit standard macOS title-bar controls. The native remote view may show the system sharing badge over the window controls.

Folder events now reset a three-second quiet timer. Scans publish once at completion instead of every 512 files; events during a scan defer publication to the next settled scan. Automatic retries for persistent scan warnings were removed to avoid redundant refreshes. Visible table pages are prefetched before an atomic snapshot swap; unchanged visible rows skip reload, while selection and scroll position follow stable track IDs.

The full test run passed 29 tests, including two new quiet-period/cancellation tests; three existing audio tests were skipped for unavailable sandbox services, and the opt-in performance benchmark was not rerun. The renamed signed app was launched and existing library/playback restoration checked. Native burst testing in an isolated app could not be completed because its folder picker did not accept the test folder; debounce timing was verified by the automated tests.

## Codebase reliability and performance review — 2026-11-08

Reviewed all app/core source modules, tests, package/project configuration, and packaging. This pass keeps the current UI and playback architecture while addressing concrete repeated work and failure cases:

- SQLite statements are reused in a bounded cache; playlist listing uses two queries. Track snapshots and tag membership counts use bounded ID batches instead of per-track actor calls. The table reads pages by snapshot ID rather than repeating deep OFFSET queries.
- Scanning reserves existing identities before assigning reused paths. A rename followed by a new file at the old path keeps two distinct records and preserves the original track's tag/playlist history. Failed relocation reads defer replacements safely. Fresh post-read file attributes and final cancellation checks protect reconciliation.
- Shared artwork requests finish independently of individual cancelled consumers. Missing-artwork caching spans thumbnail sizes; persisted palette reads recheck the source version; explicit cache trimming honors the configured budget. Palette contrast checks reuse surface luminances.
- Playback reuses its decoder input buffer, suppresses unchanged publications/settings writes, and rejects invalid/overflowing seeks. Diagnostics can be cancelled when dismissed. Metadata edits check cancellation before staging.
- UI selection/query work rejects stale completions and cancels work when the table is dismantled. Folder security scope opens before playback restoration. Queue rows observe queue/index changes rather than the 200 ms playback clock. Artwork-only edits still explicitly refresh the color cache even when track metadata is unchanged.
- Packaging stages and verifies installation before replacing the existing app, restores the previous bundle on failure, and treats desktop registration as best-effort.

Validation: 51 automated tests passed; three hardware/codec tests were skipped for unavailable sandbox services, and the opt-in real-library benchmark was not enabled. Debug/test and optimized release builds passed. Property lists/project syntax and shell syntax passed. An isolated install verified the signed bundle and executable; an injected final-move failure restored the previous app and cleaned staging. These checks did not replace `/Applications/Music.app` or modify user music. Native UI/device interaction and Instruments profiling were not repeated in this review; no end-to-end speedup is claimed.

Recommended larger follow-ups, in order:

1. Extract a testable playback queue/scheduling state machine with fake decoder/output adapters before changing queue edits, gapless boundaries, or device recovery.
2. Separate scan discovery, identity planning, and transactional reconciliation. Use filesystem event paths for incremental work while retaining a full-scan recovery path. Historical-path collisions and rename cycles still need a staged relocation policy. Add versioned schema migrations before new identity/history fields or an explicit date-added column.
3. Move artwork file-stat/decode scheduling off the main actor with consumer-aware cancellation and playing-track priority. Profile before introducing content-addressed cover deduplication.

The largest remaining mixed responsibilities are PlaybackController/PCMReader/system media integration, TrackTable.Coordinator's snapshot/viewport/selection handling, and LibraryScanner.scan's discovery/planning/commit work. MetadataEditor can later stream output directly to staging to reduce redundant full-file copies while preserving attributes, audio hashing, decoder validation, and atomic replacement.

## Architecture implementation — 2026-11-08

The larger changes proposed in the previous review are now implemented:

- Playback scheduling is a pure generation/frame timeline. The controller uses separate decoder, output, queue-policy, and OS-media adapters. Hardware-free integration tests cover stale completions, seeks, repeat termination, prefetched-next edits, paused queue edits, and output recovery. Appending and Play Next preserve buffered audio when the scheduled order remains valid.
- Scanning separates discovery, identity planning, metadata extraction, and one transactional publish. FSEvents paths scope ordinary work; startup/manual/dropped/root events retain full recovery. Rename cycles and historical path reuse preserve membership. Explicit event paths honor package/symlink exclusions; hardlinks retain the existing indexed path. Root-prefix normalization accommodates `/var` and `/private/var` without resolving child symlinks. Incremental warnings retain unrelated unresolved issues.
- Schema v2 replaces implicit insertion order with explicit added_order and records added_at for new tracks. Unknown historical dates remain nil. Migrations preserve IDs, tags, playlists, exclusions and order, check relationships before commit, reject future versions, and serialize concurrent upgrades.
- Artwork has a main-actor facade over an off-main repository, disk cache, decoder, and consumer-aware priority scheduler. The scheduler bounds decode concurrency to two and shared image jobs to 48; cancellation of the final consumer removes abandoned work, while player requests outrank queued row artwork.
- Metadata writes stream source bytes directly into the final staging file, hash audio during that copy, and independently verify staged audio before decoder validation and atomic replacement. Permissions, ACLs and extended attributes are copied without another data-file copy. Format-specific ID3/MP4 writers and bounded I/O helpers have separate modules.
- Track-table assembly, coordination, and rendering now have separate app files registered in both build paths. Pure snapshot/viewport types enforce page bounds and preserve ID-based rows, selection, and scroll anchors. The coordinator separates asynchronous preparation from synchronous commit.

The remaining device-level release gates above still apply. Content-addressed artwork deduplication and an ID-only playback queue were not introduced: those were conditional scale/profiling ideas, not prerequisites for the implemented scheduling/storage changes. Selecting the same folder under a different root alias can still create separate root history; no automatic merge of potentially distinct existing libraries is performed.

Final architecture validation: 83 tests passed, two compressed-codec tests skipped because Apple's codec service is unavailable, and the opt-in real-library benchmark was not enabled. The full suite includes concurrent migration opens, migration rollback/FK preservation, incremental deletion/recovery/warnings, rename cycles, hardlink/symlink exclusions, six artwork scheduling/repository regressions, eleven pure/fake playback regressions, streaming permission/xattr/audio checks, and three table snapshot/viewport regressions. Optimized release build, bundle signature verification, isolated installation, injected installation-failure rollback, project/plist parsing, and shell syntax all passed. No user music or installed application was changed by these checks; the new signed bundle is `build/Music.app`.

## Listening history and Most played — 2026-11-08

Added best-effort listening time with a default rolling 14-day window and a Most played page directly beneath All music. The page selects the top 75% of available tracks with positive listening totals, rounding up; search filters that selected group. Remember for … days and Show top …% appear only on this page and open shared settings. Settings persist, accept 1–3,650 days and 1–100%, and explain that expired history cannot be restored by expanding the window.

Rendered-frame advancement, capped by monotonic time and scheduled audio, feeds a bounded accumulator. Pauses, seeks, startup buffering, and uncertain sleep/stall intervals are excluded. Samples flush about every 30 listened seconds and at playback transitions. One asynchronous writer buffers at most sixteen records; overflow and failed batches are discarded silently. Optional history uses its own SQLite actor/file so initialization, locking, and write errors do not disable the main library or call playback error handling. Quitting may lose the latest unsaved batch (up to about 30 listened seconds). Expired samples are deleted on startup, reads, writes, settings updates, and minute maintenance; the exact cutoff is inclusive. Cancelled settings tasks cannot apply obsolete destructive retention changes.

Ranked IDs form a consistent snapshot for counts, rows, search, and queues. Changes to ranking contents preserve selected track IDs and the scroll anchor while genuine navigation/filter/sort changes retain normal behavior.

Validation: the full suite passed after the initial integration (98 passed; two unavailable codec tests and one optional benchmark skipped). Subsequent targeted runs passed all added writer, viewport, and cancellation regressions; 21 new tests cover accounting, pause/seek/queue transitions, buffering/sleep, persistence, the exact 150→50-second retention example, permanent expiry, corrupt history isolation, ranking/search/paging, stable view state, error recovery, and bounded writes. Debug and optimized release builds passed. The build script packaged, signed, verified, and installed to an isolated test directory. A separately identified sandboxed UI preview confirmed sidebar placement, both popup entry points, saved labels, invalid-value rejection, and controls hidden outside Most played. The final deliverable is `build/Music.app`; `/Applications/Music.app` and user music were not changed.

## Final listening-history and sidebar review — 2026-11-08

- Unified search, navigation, and folder-action layout: 34-point rows, 8-point padding, 13-point regular text, 16-point icon columns with a 6-point text gap, and a 7-point radius. Removed the search-only spacing and native Label layout discrepancy. Native UI verification confirmed aligned text and matching selected/search geometry, and selecting Most played through its empty trailing padding worked.
- History updates now recalculate only ranked IDs/counts when necessary. They preserve the last successful ranking on statistics failures and do not invalidate metadata/artwork revisions or reload unrelated library sections. Startup, settings changes, and maintenance share one cancellable retention synchronization path, so a stale queued maintenance request cannot overwrite a newer preference.
- Retention changes and writes now roll back expiry deletions on failure/cancellation, including cancellation during a SQLite lock wait. Failed retention changes preserve the previous in-memory policy and retry during maintenance. Future-dated persisted samples are excluded after a wall-clock rollback; invalid timestamps cannot mutate policy.
- Listening accounting carries at most 50 ms of unused monotonic time between progressing samples to avoid systematic undercount from render-clock jitter. Stopped output is excluded while genuine final played-back callbacks still count EOF. A blocked storage writer no longer retains its recorder and UI callback after release.
- Cleared a Swift concurrency warning in actor initialization by capturing the local database connection rather than actor-isolated state in its initialization transaction.

Validation: 114 tests passed across XCTest and Swift Testing; two codec tests were skipped because the execution environment cannot access Apple's codec service, and the optional real-library benchmark was disabled. Focused storage/ranking (13 tests) and recorder (4 tests) checks passed again after the final compiler-warning cleanup. This pass adds ten regressions covering clock rollback, failed/cancelled transactions, invalid totals/availability, render jitter, marker pruning, stopped output/EOF, and recorder lifetime.

The final `scripts/build-app.sh` run completed an optimized release build without compiler warnings, signed the bundle, and replaced `/Applications/Music.app`. The installed signature and byte-for-byte executable match were verified, along with project and shell syntax. LaunchServices/Spotlight registration refresh reported -10822; installation succeeded and the script refreshed Dock as usual. User music was not modified.

Remaining optional work: coordinated orderly termination if saving the last unsaved listening interval becomes necessary; installer invocation serialization if concurrent builds are supported. AppModel and ContentView remain the main candidates for a future responsibility-based split; TrackTableCoordinator should gain native integration coverage before further separation. No new module reorganization was necessary for this pass. Hardware route-loss, underrun recovery, and codec-specific gapless behavior still require native-device validation.

## Player and first-column alignment — 2026-11-08

Table artwork and coverless title text now share the player's 16-point leading inset. Headless AppKit geometry confirmed that full-width cells contribute half the 12-point intercell spacing; the title cell therefore adds 10 points internally. TITLE's extra offset accounts for AppKit's native header text padding. Other columns, font weights, and row heights remain unchanged.

The full player's seek control is anchored to the player frame's top edge from an overlay owned by the entire right column. The native thumb straddles that edge while both time labels retain their existing side gaps; small background masks prevent clipped last-row content showing through those gaps. A pending seek value remains latched until commit, while track changes still cancel stale gestures. Mini-player placement remains unchanged.

Validation used a separately identified sandboxed app and 24 generated silent MP3 fixtures with artwork. Native checks confirmed cover alignment, Covers-off spacing, unchanged sidebar behavior, rail-click seeking, and accessibility seek increments. Drag automation was inconclusive for both seek and the unchanged volume slider, so physical drag behavior is not claimed as verified. Debug compilation passed; no user music was used or modified.

## Search scopes, playlist icons, and final UI review — 2026-11-08

- Removed the toolbar Play button and reduced action spacing to 6 points. A nonblank search exposes a four-state button: everything, title, albums, artists. Scope is part of the query and snapshot identity, so result counts, pages, selection, and playback queues agree. Sidebar navigation preserves the current draft and scope; already-committed search drafts skip redundant debounce refreshes.
- Leading playlist emoji occupy the existing sidebar icon slot without duplication in the visible name. Extended grapheme clusters preserve flags, families, modifiers, and keycaps; ordinary digits, #, and * keep the standard icon. Stored names and accessibility labels remain intact.
- Both main-player and table covers use one 40-point size; table rows stay at 52 points and the player at 68 points. Search/navigation rows retain their common 34-point geometry. Navigation-item gaps are 4 points, with 8 points between search and All music. The current no-artwork backgrounds/alternate rows are #E5E5E5/#DEDEDE in light mode and #1A1A1A/#212121 in dark mode. Time labels sit below the top-edge seek rail, so their backgrounds no longer cover table content.
- Query-only changes avoid sidebar/playing-track metadata reads and artwork revision changes. Full refreshes remain pending until their metadata publication completes, preventing rapid search changes from discarding scan updates. Table IDs own the row count, avoiding a duplicate refresh when the header count arrives. Cancelled queued SQL reads exit before work begins.
- Selection metadata is reused only within the same displayed library revision. Offscreen selected tracks are fetched again after renames/edits, and cancelled reads cannot advance their validity. Cover loads check cancellation before and after their await, and their task identity includes resolution, preventing obsolete requests from clearing newer artwork.

Validation: 119 tests passed; two compressed-audio codec tests were skipped because Apple's codec service is unavailable in the sandbox, and the optional real-library benchmark remained disabled. Five new search tests cover scope filtering across every query API, wildcard escaping, playlist/tag/ranking intersections, view identity, and cancellation; default-color checks now include contrast without artwork. Thirteen additional local Unicode examples passed against the actual sidebar-name helper. Native preview checks confirmed all four scope states and result counts, scope retention in Recently added/Most played, hidden controls after clearing search, emoji icons, matching cover sizes, and Covers-off spacing. Preview checks used generated silent fixtures, without editing user music.

The release build script completed and replaced `/Applications/Music.app`. Its code signature and executable match were verified. LaunchServices/Spotlight again reported a nonfatal registration-refresh error (-10822); the installed app itself passed verification.

No urgent architecture rewrite was identified. ContentView and TrackTableCoordinator remain candidates for further responsibility-based decomposition after native UI regression coverage is expanded; the sidebar itself is now organized into named navigation sections with one query-preserving navigation path.

## Current-track shortcuts and playing colors — 2026-11-08

- Command-L reveals the current track without changing playback or selection. It checks membership with a bounded database query, retains the current view when possible, and falls back to All music when necessary. Reveal requests wait for the matching table snapshot and are cancelled on navigation, newer requests, or load failure. Command-K enters the exact current album title with album-only scope in All music. Both shortcuts leave mini mode and share the search draft to avoid debounce races.
- Playing rows and played seek progress share a stronger album-derived fill. After visual refinement, saturation moves 80% toward full and HSL lightness shifts +30 points in dark mode or −30 in light mode. Lightness adjusts further when needed to meet 4.5:1 contrast with fixed white/black playing text. Grayscale stays neutral, selected rows retain the old muted fill and accent strip, and font weights stay unchanged. Text remains fixed even when the playing row is selected.
- The shared seek slider keeps native interaction while drawing a white circular thumb. An opaque played-rail overlay uses AppKit's bar and knob geometry so native tinting cannot mute the shared color. The existing top-edge alignment, timestamp placement, and unrelated volume sliders remain intact.

Validation: the full shortcut/playing-color suite passed 125 tests with three existing skips before the final color adjustment. All eight updated palette regressions then passed, covering the RGB gamut, fixed text, selected-row contrast, neutral artwork, and hue preservation. Native checks with the isolated silent-fixture app verified both shortcuts (including mini mode and filtered-out tracks), dark/light playing and selected rows, white seek thumbs in both layouts, and accessibility seeking committed across player-layout changes. User music was not modified.

A Randomize button beside Tags and Command-R now cycle No shuffle → Shuffle songs → Shuffle albums → No shuffle. Both bind directly to the existing persisted playback mode and share labels with the player's shuffle menu. The small observed button updates without refreshing the full library on playback ticks. Native checks confirmed button/shortcut cycling through all three modes while preserving the paused track and position. Ten focused palette and queue-ordering tests passed after the final UI changes; debug compilation passed without compiler warnings.

The final build script completed its optimized release build and replaced `/Applications/Music.app`. Installed signature verification and executable comparison passed. The existing nonfatal LaunchServices/Spotlight registration refresh error (-10822) recurred; installation succeeded.

## Playing highlight priority — 2026-11-08

The playing row now retains its vivid fill when selected; its selection pass draws the same playing background and omits the selection accent strip. Other selected rows keep the previous muted fill and strip. Selection state and fixed playing text colors remain intact. The HSL calculation is unchanged. Debug compilation and an isolated native check confirmed the playing row remains vivid while the header reports it selected.

## View menu and vivid-color refinement — 2026-11-08

Covers moved from both header layouts into the native View menu. System, Light, and Dark appear there under an inline Appearance heading; the separate top-level Appearance menu is removed. Existing bindings preserve cover layout behavior and saved appearance. Native checks confirmed Covers toggles artwork and its spacing, appearance choices change the window, and the header checkbox is gone.

Vivid saturation now moves 72% toward full and HSL lightness shifts +26 points in dark mode / −26 in light mode. Hue and contrast safeguards are unchanged. Without current-track artwork, the neutral playing/seek fills are #5C5C5C dark and #A3A3A3 light (rounded sRGB). Track rows have no distinct hover state; nonplaying selection remains #1A1A1A dark / #E6E6E6 light. All eight palette tests passed, including RGB-gamut contrast, hue preservation, and exact no-art defaults.

## Track-change palette timing and light-mode refinement — 2026-11-09

A new playing track used to inherit the previous album color until asynchronous artwork lookup finished. AppModel now clears that color synchronously when track ID or path changes, using the neutral palette until the current lookup completes. Same-track refreshes and seeks retain their color while revalidating artwork; generation and cancellation guards still reject late results. The table no longer listens independently for playing IDs: its palette update commits both identity and colors, avoiding a new playing row styled with an old palette. Nil-to-nil color publication is intentional so consecutive coverless tracks still move the playing highlight.

Vivid lightness is now +26 points in dark mode and −10 in light mode. Saturation remains 72% toward full, with unchanged hue and fixed-text contrast safeguards. The no-art light-mode playing/seek fill is now #CCCCCC; dark stays #5C5C5C.

Validation: all 14 focused artwork scheduler and palette tests passed. Native isolated fixtures verified red-to-blue changes, cover-to-coverless fallback, and consecutive coverless tracks moving the highlight, with the light-mode adjustment visible. Checks used generated silent music, not user files. The supplied recording was inspected as sampled frames to correlate the old behavior with the explicit theme-retention code.

## Unplayed seek-line contrast — 2026-11-09

The native unplayed seek rail receives a 4% black overlay in light mode and a 4% white overlay in dark mode. The overlay is clipped to AppKit's rounded rail geometry before the exact opaque played color is drawn, so the vivid progress portion and white thumb are unchanged. It also applies at zero progress. Main and mini players share the implementation. Debug compilation and native light/dark preview checks passed, including seeking to the midpoint and switching player layouts.

## Neutral selection colors — 2026-11-09

Without current-track artwork, selected nonplaying rows now use exact #D6D6D6 in light mode and #292929 in dark mode. They are RGB inverses. Vivid generation retains its original muted source independently of this override, preserving #CCCCCC/#5C5C5C playing and seek colors. Album-derived selections and the left accent strip remain as before. All eight palette tests passed, including exact defaults, text contrast, and vivid-color regression checks.

## Player border, search, and tag entry — 2026-11-09

The full-width one-pixel player border and seek rail now share the player's top edge with no vertical gap. The right column owns the native slider overlay so its thumb retains its full hit area; timestamps stay below the rail and the player remains 68 points high. Native light/dark previews confirmed alignment, and accessibility seeking updated the paused position.

Sidebar search shows a circular clear button for any nonempty input, including whitespace. Clearing retains focus and the existing row geometry. Command-K now searches the first selected track's exact album title in All music with album-only scope, and is disabled without a usable selected album. Native checks used a selected album different from the playing track and confirmed the new query and result.

Tag creation and renaming share one core normalizer: whitespace and ASCII hyphens become underscores; Unicode letters, numbers, and attached accents remain; punctuation, symbols, emoji, and keycaps are discarded. Existing stored tags are unchanged. A native partial-string formatter filters typing/paste immediately, preserves the caret, and rejects wholly forbidden insertions without deleting selected text. Return submits the normalized value; marked-text editing is left to the native editor. Five new core tests passed for normalization, Unicode, empty rejection, persistence, and case-insensitive deduplication, alongside eight palette regressions. Native fixture checks confirmed conversion, invalid-input rejection over a selection, Unicode paste, creation, and clearing the field afterward.

The release build script completed and replaced `/Applications/Music.app`; installed signature and executable equality checks passed. The existing nonfatal LaunchServices/Spotlight refresh warning (-10822) recurred. All UI checks used the separate preview app with generated silent fixtures.

## Multiple-track information editing and sidebar spacing — 2026-11-09

Command-I, the library action menu, and the row context menu accept any nonempty selection. Opening the editor captures an immutable list of target files so background scans cannot retarget it. Multiple tracks use the same form and dimensions as a single track: common values are filled in and differing values are blank. On a multi-track save, only nonempty fields apply; blank or whitespace-only fields preserve each file’s existing value. Single-track editing still supports clearing fields. Artwork can be replaced, removed, or kept. Saves run serially through the validated atomic writer with progress and per-file failure reporting. Successful files are rescanned even if other files fail.

Batch changes preserve omitted values from fresh file metadata inside the writer's fingerprint protection, including after an earlier partial save. Some artwork-bearing MP3s expose no full metadata array through AVFoundation. A bounded ID3 reader now recovers editable values using the same frame traversal as the writer, handles Latin1/UTF16/UTF16BE/UTF8, and rejects ambiguous or unsupported frames instead of treating unread values as empty. Normal scanning retains its permissive behavior and uses this reader as a fallback. Missing titles stay absent during edits rather than becoming filenames.

Sidebar Library, Playlists, and Tags item stacks now use zero spacing. Search spacing, row dimensions, and section headings remain unchanged.

Normal clicking an already-selected row now collapses a group to that row on mouse release. This path handles the click-versus-drag decision before a queued keyboard command can read the selection; a drag is returned to native tracking with the group intact. Modifier clicks and context-menu handling remain native. Native checks confirmed multiple selection followed immediately by a normal click and Command-I opens the single-track editor.

Validation: all 21 metadata tests passed, including both file formats, audio/artwork preservation, stale retries, absent titles, per-file failures, cancellation, text encodings, and malformed-number rejection. Native preview checks confirmed the final checkbox-free form, blank mixed fields, prefilled common values, and the exact album-only example: Album ABC with every other field empty changed both selected albums while retaining their separate titles, original artists, and number values. Unselected fixtures kept their albums. Audio hashes for all four isolated fixtures remained unchanged. Single-track editing and the zero-gap sidebar were also checked. No user music was used.

The final release build script replaced `/Applications/Music.app`. Installed signature verification and executable equality checks passed. The known nonfatal LaunchServices/Spotlight registration refresh warning (-10822) recurred.

Unset track/disc numbers and totals now display as blank instead of zero in both editor modes. Existing numbers remain visible. Single-track blank fields still clear the value; multi-track blank fields preserve it. The release build and installed signature/executable verification passed.

## Empty tags and player targets — source changes pending build

Removing a tag's last membership deletes that tag in the same transaction and reconciles playlist rules while preserving manual playlist entries. Creation now assigns its initial tracks atomically, preventing failed assignments from leaving empty tags. Opening the library removes legacy orphan tags. Unavailable files retain their tag assignments, so an offline file or search filter does not erase membership. If the active tag disappears, refresh clears that tag filter and its selection. Six lifecycle regressions were added for removal, rollback, deduplication, playlist behavior, unavailable tracks, and startup cleanup.

Player button labels gain 4-point hit padding. Adjacent gaps shrink by 8 points with outer compensation, preserving icon spacing and the full player's height. Mini-player spacing accounts for the taller transport targets. Track-list and player covers share an 8-point radius through MusicLayout.

The user requested holding the rebuild before any build or test command was run for these changes. Source review is complete; compilation, lifecycle tests, native hit-area verification, and installation remain pending. The installed app is unchanged.

## Independent mini player — source changes pending build

The mini player now has its own singleton window alongside the library window. Both observe the same AppModel and PlaybackController, so playback, seeking, volume, shuffle, repeat, and track changes remain shared. Option-Command-M opens/closes the mini window. Native close notifications keep its menu state synchronized, including Command-W. Mini-only window configuration hides title-bar controls, supports pinning and resizing, and never changes the library frame or window level. Command-L/Command-K bring the library forward while keeping the mini window open. Editors and queue sheets remain hosted in the library window.

The mini layout uses square edge-to-edge artwork, current/total time above the shared native white-thumb seek control, and a fixed-height footer. Title and artist/album text switch to transport, pin, volume, options, and queue controls on hover or keyboard/accessibility focus. The expand button is removed. A custom close button appears over the artwork on hover or window focus, and the artwork supports native window dragging. Artwork requests use a fixed bounded resolution during resizing. Both player covers retain the displayed image until the next request finishes; a track without artwork switches to the placeholder only after that result is known. Mini-player view identity remains stable across track changes, and cancelled loads cannot replace the latest cover.

Both windows display the view that started playback, including its search and sorting. AppModel keeps a separate mini query so browsing or selecting in the library never moves the mini list; starting a song in either window, resuming playback, or advancing the shared queue brings both to the playback source. Native selections remain local. Both layouts use TrackTable and its same bounded page cache, coherent snapshots, async cancellation, and current-track restyling. The mini table has one compact title/artist/time column with no number or cover slot. The obsolete album-only table and album query were removed.

MiniPlayer.swift is registered with both SwiftPM discovery and the Xcode app target. Source review, Swift syntax parsing, and Xcode project-file validation are the only checks performed for this work. Compilation, automated test execution, native window/hover/resize checks, and installation remain pending because the rebuild is on hold.

The compact track list now reuses MusicTableView and AlbumTrackRow in a native table. Alternating colors, selected fills, and playing-over-selected priority match the full table exactly. Single-click selects without playing; double-click and unmodified Return/keypad Enter play the clicked/first selected track. Space uses the existing shared playback shortcut. Selection is local to the mini window, including native arrow and Command/Shift behavior, and survives metadata refreshes of the same view alongside the scroll anchor. The window keeps AppKit's titled frame for native corner rounding while hiding the title, separator, and traffic-light controls; full-size content and ignored safe areas keep the artwork at the top edge.

## Retained palette during track changes — source changes pending build

The supplied 60 fps recording showed four temporary #111111 background resets lasting one to four frames between resolved album palettes. AppModel no longer clears albumColor when a new track starts. Both windows retain the previous complete palette until the current request resolves, then publish one color update (including the neutral fallback for a track without usable artwork). Cancellation and generation checks reject older requests. No current track still clears the palette normally.

The full table now subscribes independently to current-track identity, rejecting delayed identities from superseded transitions and restyling existing rows without reloading them. The playing indicator therefore advances immediately even when the next palette is pending or identical to the previous one. This replaces the prior dependency on publishing a temporary neutral palette to invalidate the table. Source review and recording analysis are complete; compilation, tests, native verification, and installation remain on hold.


## Position column and shared text colors — source changes pending build

The full table's final column is always #; users can move other columns ahead of it but cannot move it away from the right edge. Its width fits four monospaced characters. A single SQL read numbers the complete unsearched membership before applying search/display sorting, and TrackListSnapshot commits these positions alongside track IDs. Saved playlists use their saved order with contiguous one-based ordinals; library/tag views use default title order, Recently added uses newest-first insertion order, and Most played uses ranking. Recently added now has independent navigation identity so header sorting does not switch it to All music. Full numbers drive ascending/descending sorting, tooltips, and accessibility. Values through 9999 remain unchanged; 10000 and above use first digit + dot + final two digits. Drag reorder remains limited to ascending saved order without a search filter.

Normal song titles have their own shared palette value: #FAFAFA in dark mode and #151515 in light mode, used by both list layouts and both player title areas. Artist and duration text in compact rows use the full table's secondary color. Playing rows retain fixed white/black text and unchanged font weights. Nine position regressions cover formatting, canonical ordering, filters, missing files, ranking, numeric sorting, Recently added identity, and cancellation. They have been added but not executed. Swift syntax parsing, project-file validation, source registration checks, and isolated in-memory SQLite checks of the actual position query passed (saved gaps, search, descending order, ranking, and Recently added). The app has not been compiled, run, rebuilt, or installed for these changes.

## Rebuild and installation — 2026-11-09

The user lifted the rebuild hold. `scripts/build-app.sh` successfully compiled the release app and replaced `/Applications/Music.app`. Installed code-signature verification and executable comparison with the build output passed. All 41 focused regressions passed: 9 position, 6 tag lifecycle, 13 library-store, 5 track-list snapshot, and 8 palette tests. Native visual/window interaction checks have not been performed for this build. The existing nonfatal LaunchServices/Spotlight registration refresh warning (-10822) recurred; installation and signing succeeded.


## Retained cover during track changes — 2026-11-09

Removed the eager image clear in CoverArt and the mini player's per-track view-identity reset. Both player layouts now retain the last loaded image during the next asynchronous request, then publish the new image or the confirmed missing-cover placeholder. Nil current track still clears immediately; cancelled requests remain unable to publish. The release build script succeeded and replaced `/Applications/Music.app`; installed signature and executable equality checks passed. No additional tests were added for this narrow presentation change.

## Position column removed — 2026-11-09

The position-column UI described above has been removed from all track lists. The full table now has Title, Artist, Album, and Time; the mini player keeps its compact layout. Removed position-specific cell rendering and column locking, and both table presentations now read track IDs directly instead of calculating unused position snapshots. Custom order still restores the saved playlist sequence and supports persistent row dragging with no search filter. The release build and isolated Music History Preview signature verification passed; `/Applications/Music.app` was not replaced for this preview update.

## Playlist order label and default — 2026-11-09

Renamed Custom order to Sort by tracks, referring to ascending playlist position. LibraryQuery now defaults to saved position order when a playlist ID is supplied; explicit column sorts remain supported, and other library views retain their existing defaults. Sidebar navigation uses this centralized default. Updated the playlist-editor guidance and existing playlist-order regressions to exercise the implicit default. All 35 focused library, ordering, membership, search, and snapshot checks passed, as did the release build and isolated Preview signature verification. The header ellipsis menu remains the last button after all conditional controls, including in the compact layout.

## Track drops and persistent sidebar ordering — 2026-11-09

Both native tables provide immutable track IDs for single/multiple drags independently of metadata paging, search, or sorting. Sidebar playlists accept these as copies through typed SwiftUI drop targets and the existing atomic addToPlaylist operation; duplicate entries stay in place and rule playlists retain manual additions. Same-table song reordering keeps its separate destination checks and commits the displayed sequence only after validating complete membership. Unsupported external destinations remain disabled.

Playlist and tag rows also expose separate drag types for rearranging within their own sections, with before/after insertion indicators. Schema 3 migrates the previous alphabetical collection order into persistent sidebar positions; new items append, renames preserve position, and stale/invalid reorders roll back atomically. Tag Your Music and playlist-rule editing already use model.tags directly, so they share the saved tag order. No-op sidebar drops skip refresh.

The release build, project/plist validation, and all 43 focused storage, migration, lifecycle, ordering, and snapshot regressions passed. Eight additional in-memory checks using the actual drag payload decoder passed for native UTF-8 bytes, single/multiple ordered IDs, deduplication, malformed payloads, sidebar item providers, and provider-error propagation; these do not substitute for native gesture checks. The signed isolated Preview bundle was staged and replaced without overwriting the executable of any running preview; the previous bundle is retained under build/.Music-preview-previous-*. Native gesture verification and automatic relaunch were blocked by repeated Computer Use service startup failures, including after resetting its session. Quit and reopen the Preview to load this update. `/Applications/Music.app` was not replaced.

The subsequent user-requested `scripts/build-app.sh` run installed these changes into `/Applications/Music.app`. Strict signature verification and executable/Info.plist comparisons against the built bundle passed. The existing nonfatal Spotlight registration warning (-10822) recurred; installation succeeded. Native gesture verification remains pending.

## Clean data and MP3 edit investigation — 2026-11-09

TrackEditor now prepares per-file title cleanup with a Clean data button, leaving file writes to Save. Cleanup strips a leading ASCII number and whitespace, plus one optional hyphen, only when a nonempty title remains. Numeric-only names remain unchanged. Automatic common-value previews are excluded from shared batch overrides; manual edits supersede them, and clearing a batch preview cancels that field's cleanup. Repeated Clean clicks preserve an already prepared title. MetadataChanges supports inferred numbering that only fills a freshly read missing number, plus per-track patches merged beneath shared edits. The existing atomic metadata writer, audio verification, cancellation, and per-file failure handling remain in use. All 25 metadata tests and the release build passed.

Read-only investigation of the reported `01 - Outer Space.mp3` found ID3v2.2.0, flags 0x00, and a 10,272-byte metadata body. At that point, the ID3 writer accepted only v2.3/v2.4, so the broad unsupported-tags error was triggered specifically by major version 2. The file's metadata uses three-character IDs and six-byte frame headers; accepting version 2 without a separate parser/writer would be unsafe. No user file was changed. The follow-up below adds support.

## ID3v2.2 editing, dotted cleanup, and Escape search shortcut — 2026-11-09

ID3Editor now reads and writes ordinary v2.2 tags in their original format, using the legacy frame IDs, 24-bit sizes, text encodings, and PIC artwork layout described by the [ID3v2.2 specification](https://id3.org/id3v2-00). Unknown frames and unchanged artwork are retained. Unsupported flags, encrypted metadata, malformed frames, and oversized legacy frames fail before replacement. The scanner also recognizes legacy album-artist, track-number, and disc-number keys. Existing atomic replacement and audio verification remain in use.

All 32 metadata and 5 scanner tests passed. Seven new legacy-tag tests cover Unicode, unknown-frame/artwork preservation, absent-title fallback, cleanup precedence, invalid tags, size limits, and a temporary copy of the reported Outer Space file. The copy saved successfully with identical audio bytes; the original file's hash was unchanged. The optional real-file test uses MUSIC_METADATA_V22_SAMPLE and never writes to the source. Clean data additionally handles dotted prefixes such as `02. Title` and arbitrary integers such as `17. Title`, while preserving decimal and numeric-only titles and empty cleanup results.

The shared key monitor handles unmodified Escape before the text-editor exclusion, clearing both the sidebar text and applied library query immediately. The circular clear button reuses that path. Search scope and playlist navigation are preserved, and pending debounce work cannot restore the old text. Modal windows and attached sheets retain Escape for cancellation; Space continues to ignore text editing. Native shortcut interaction verification remains pending.

The release build script successfully rebuilt and replaced `/Applications/Music.app` with all these changes. Strict installed signature verification and executable/Info.plist comparisons with the build output passed. The existing nonfatal Spotlight registration warning (-10822) recurred; installation succeeded.

## Rename tags — 2026-11-09

Sidebar tags offer Rename Tag in their context menu. Following the user’s refinement, the row now changes into a single-line editor instead of opening a sheet. It reuses the native tag-name formatter, including whitespace/hyphen conversion, forbidden-character filtering, and composition handling. Enter saves; Escape or moving focus away cancels unsaved edits. The row keeps its size and icon, and drag reordering is disabled for the row while editing. Duplicate-name and persistence errors appear beneath it. The library refresh updates names throughout both player views and tag/playlist forms.

The store checks tag existence and case-insensitive normalized name conflicts within the same transaction as the rename. Case-only changes remain allowed; the tag ID, song assignments, playlist rules, and sidebar position stay intact. All 16 tag-name, lifecycle, and sidebar-order regressions passed, including two new failure-handling tests, and the debug app compiled successfully. Native inline editing interaction has not been verified.

The subsequent user-requested build script compiled the release app and replaced `/Applications/Music.app`. Strict signature verification and executable/Info.plist comparisons with the build output passed. The existing nonfatal Spotlight registration warning (-10822) recurred; installation succeeded.

## Sidebar drag repair and current-track selection — 2026-11-09

The previous SwiftUI button/drag/drop composition did not reliably initiate or receive sidebar drags in the running app. Playlist and tag rows now use a transparent AppKit interaction view for primary clicks, drag initiation, and drop handling. The SwiftUI button retains keyboard/accessibility actions and context menus; inline tag editing excludes the drag view. Native targets draw before/after indicators using the actual row midpoint, decode immutable pasteboard IDs, and reuse the existing persistent reorder/add operations. The obsolete item-provider bridge was removed. Detached source views stop tracking, and asynchronous drops check the active store before mutation and before publishing results.

Native verification in a separate Music Drag Preview with sample audio confirmed tag and playlist reordering, normal sidebar navigation, right-click menus and opening inline rename, song drops into a playlist, and matching tag order in Tag your music. No user-library contents were modified. Cmd+L now replaces the table selection with the playing track before scrolling, using the existing selection metadata loader after the correct view snapshot is ready. Native verification confirmed that a different selected row becomes unselected and the playing row becomes selected. Mini-player automatic scrolling remains unchanged.

All 16 tag-name, tag-lifecycle, and sidebar-order regressions passed. The build script compiled the release app and replaced /Applications/Music.app; strict signature verification and installed executable/Info.plist comparisons passed. The existing nonfatal Spotlight registration warning (-10822) recurred. The running user app was left open to preserve playback; reopen it to load the update.

## Delete from computer — 2026-11-09

Both native track lists now offer Delete from computer for one or multiple selected rows. The action snapshots native IDs rather than potentially stale shared selection metadata, including the mini player's independent selection. A confirmation sheet names the song or batch count and explains recovery from Trash. Remove from Playlist retains its original non-file behavior.

TrackFileDeletion performs filesystem work off the main actor using FileManager.trashItem, with no permanent-delete fallback. It validates the selected root, supported regular-file type, path containment and indexed device/inode identity. Missing files can have their stale entries removed; an unavailable root, changed identity, symlink, or failed Trash operation preserves the corresponding library entry and reports the failure. Identity snapshots are captured only after in-flight scans are cancelled and awaited; new scans stay deferred through confirmation and deletion. Pending folder events reconcile afterward. Metadata editing and folder switching cannot overlap the operation.

LibraryStore.removeTracks atomically removes successful IDs and their foreign-key relationships, prunes empty tags, and reconciles affected tag rules without changing remaining playlist positions. PlaybackController removes every occurrence from both active and source queues. Deleting the current track stops and clears playback; surviving buffer indices are remapped without stopping unaffected PCM, while removed prefetched audio is discarded through a new playback generation. Delayed reads/completions cannot restore deleted audio. Last-track restoration and selection also discard removed IDs.

The final 30 focused deletion, store, schedule and playback-adapter tests passed. Related tag lifecycle, sidebar order, scanner and playback checks also passed; two existing hardware-dependent playback checks were skipped. Native verification in Music Drag Preview confirmed the single-track menu/confirmation, cancellation retaining files, and a two-track Trash operation removing both disposable test copies and their visible rows. The actual user music library was not modified. The release build script installed /Applications/Music.app, and strict code-signature verification plus installed executable/Info.plist comparisons passed. The existing nonfatal Spotlight registration warning (-10822) recurred. The running installed app was left open; reopen Music to load this build.

## Metadata-update row indicator — 2026-11-09

TrackEditor now publishes the IDs with actual pending edits before writing. Their cell contents use 45% opacity in both track lists; row backgrounds, selection/playing fills, colors and font weights remain unchanged. Successful writes keep the indicator through the existing targeted rescan and each table's updated metadata snapshot. Failed, cancelled and untouched files stop indicating promptly. Per-batch tokens prevent an older scan from clearing a newer edit of the same song; stale scans leave indicators for their follow-up, terminal failures release them, and switching folders discards old batches. Native cells explicitly reset opacity when reused. Only visible cells are restyled, with no extra timer, filesystem work or change to the metadata writer.

The visible delay has two sources: validated staging-file rewriting/audio verification, and the existing three-second FSEvents quiet period when folder events supersede a scan. Direct editor rescan requests still start immediately when possible. Debug and release compilation passed. The build script replaced /Applications/Music.app; strict signature verification and installed executable/Info.plist comparisons passed. The existing nonfatal Spotlight registration warning (-10822) recurred. This narrow presentation change was source-reviewed; native timing/visual verification has not been performed.

## MP3 false duration-validation failure — 2026-11-09

Reproduced the reported Cyber Bird failure on a temporary copy, without modifying the source. Its ID3v2.3 tag has substantial padding and its MP3 stream has no Xing/Info/VBRI duration header. After a metadata rewrite, AVFoundation's default duration estimate changed from 358.2955102041 to 358.2432653061 seconds, crossing the existing 50 ms comparison threshold. Precise durations were identical at 358.2171428571 seconds, AVAudioFile reported identical frame counts, and the entire post-ID3 payload hash matched.

MetadataWriter now requests precise timing for both source and staged assets, while retaining playability checks, finite positive duration, the same 50 ms tolerance, exact audio-payload hashing, fingerprint protection and atomic replacement. A deterministic regression uses bundled MPEG frames without their Xing header and a large padded ID3 tag, so the test does not depend on user music. The optional MUSIC_METADATA_MP3_SAMPLE regression always edits a temporary copy and verifies that the original hash stays unchanged.

The reported-file copy saved successfully. Across the metadata suite and two new regressions, 33 checks passed; one pre-existing optional legacy-file test was skipped. The source SHA-256 remained unchanged. The build script rebuilt and installed /Applications/Music.app; strict signature verification and executable/Info.plist comparisons passed. The existing nonfatal Spotlight registration warning (-10822) recurred. Reopen Music before retrying the edit.
