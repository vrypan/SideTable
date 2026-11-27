# Testing and protocol verification

[Documentation](README.md) · [SideTable](../README.md)

```sh
make test-core   # Swift Testing: upstream replay fixtures and session/recovery tests
make test-app    # Storage, Markdown, HTTP, and upload lifecycle tests
make test-ui     # XCUITest preview navigation; requires a usable GUI automation session
make test-tools # Release/version and distribution tests; no credentials or uploads
make check      # Release/version tests, core tests, and application build
```

Run commands from the repository root after completing the [development setup](development.md).

For a repeatable transcript-derivation microbenchmark (5,000 messages, 10,000 reaction records, including initial cache construction):

```sh
mkdir -p build
swiftc -O Packages/ApronCore/Sources/ApronCore/Wire.swift Packages/ApronCore/Sources/ApronCore/Store.swift scripts/benchmark-transcript.swift -o build/benchmark-transcript
build/benchmark-transcript
```

It compares the previous repeated scans with cached derivation and checks equivalent results. Timings measure model lookups, not complete SwiftUI rendering.

For a history-cache export benchmark (100 rooms, 20,000 messages, ten exports), run:

```sh
SIDETABLE_HISTORY_BENCHMARK=1 swift test --package-path Packages/ApronCore --filter benchmarkManyRoomHistoryExport
```

The benchmark is skipped by default. Compare the same build configuration on an idle machine; fixture creation is outside the measured interval.

For a transcript rendering benchmark, which scrolls 150 real message rows (text, embeds, and mixed) through a lazy stack offscreen and reports per-step timings and text views created:

```sh
TEST_RUNNER_SIDETABLE_BENCHMARK=1 xcodebuild -project Sidetable.xcodeproj -scheme Sidetable -derivedDataPath build/bench \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- SWIFT_OPTIMIZATION_LEVEL=-O \
  '-only-testing:SidetableTests/renderBenchmarkRebuildsLoadedRows(corpus:)' test | grep BENCH
```

To measure main-thread time per live snapshot update with a populated conversation open (300 rooms, 2,000 users), run the same command with `'-only-testing:SidetableTests/renderBenchmarkLiveSnapshotUpdates()'`; `TEST_RUNNER_SIDETABLE_BENCHMARK_STEPS` sets the number of updates.

The same command also runs `'-only-testing:SidetableTests/renderBenchmarkLaunchRestoresSavedConversations()'` (main-thread time to restore one server's saved conversations, 20 rooms of 500 messages) and `'-only-testing:SidetableTests/renderBenchmarkConcurrentThumbnails()'` (wall time for twelve photo thumbnails requested together, on first view and after a relaunch).

It is skipped in normal test runs. Run one instance at a time on an otherwise idle machine; compare builds by alternating runs.

To measure room switching through the actual conversation and sidebar views with 30 or 150 mixed messages and twelve thread summaries per room:

```sh
TEST_RUNNER_SIDETABLE_BENCHMARK=1 xcodebuild -project Sidetable.xcodeproj -scheme Sidetable -derivedDataPath build \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- \
  '-only-testing:SidetableTests/renderBenchmarkRoomSwitches(messageCount:)' test
```

The fixture uses local records and blocked remote images, without a server session. Each case alternates rooms five times; treat the first switch as warm-up. Output includes main-thread CPU time, elapsed navigation milestones, and the first timeline/thread-summary operation durations. Keep the build configuration fixed when comparing results; the command above matches a normal Debug build.

A local Debug run on 2026-10-30 measured the following ranges for switches 2–5 (synthetic mixed-message corpus, not a prediction for every real room):

| Messages per room | First layout after selection | Main-thread CPU through position report | First thread-summary operation |
| --- | --- | --- | --- |
| 30 | 333–344 ms | 355–369 ms | 0.41–0.46 ms |
| 150 | 1,951–2,131 ms | 2,063–2,271 ms | 0.42–0.47 ms |

The first timeline lookup took at most 0.22 ms. These measurements point to message-dependent view construction/layout work; they do not isolate individual row renderers or count every repeated summary evaluation.

Reducing the initial displayed suffix from 150 to 30 messages, with the same benchmark and Debug configuration, produced 334–343 ms to first layout and 366–378 ms of main-thread CPU for rooms containing 150 messages (switches 2–5). That is about an 84% reduction in first-layout latency. The 30-message control remained in the same range, at 325–371 ms. Earlier messages remain available through “Show earlier messages”; restoring an older saved position still expands the suffix, so these gains apply to opening near the latest messages, not arbitrary positions deep in history.

A subsequent cache/control/cache comparison reused native attributed text and width measurements while retaining the 30-message initial batch. For rooms containing 150 messages, median first-layout times for switches 2–5 were 331 ms / 351 ms / 330 ms respectively; median main-thread CPU was 363 ms / 386 ms / 362 ms. This suggests a modest additional improvement of about 6%, with normal run-to-run variation. It does not eliminate view construction or AppKit's actual drawing/layout work.

The room-switch benchmark additionally prints opt-in `PROFILE` counters for native view creation/reuse, text updates and measurements, native frame/layout calls, SwiftUI row/Markdown/attachment body evaluations, and scroll requests. Counters are disabled during normal app use. Durations are inclusive wall time on the main actor, not exclusive CPU time; nested totals must not be added together. Body counters report counts only, with a zero duration. Set `TEST_RUNNER_SIDETABLE_SWITCH_SAVED=1` to restore a saved position twenty messages from the end; `TEST_RUNNER_SIDETABLE_SWITCH_ITERATIONS` controls the number of switches.

Profiling the 30 visible mixed-message rows found 102 native text blocks. Warm switches reused all 102 views, evaluated each of the 30 row bodies once, and evaluated 18 Markdown and 15 attachment bodies. Text measurement took under 1 ms, text updates about 8 ms, and 588 frame calls about 27–28 ms. Of those frame calls, 384 had unchanged sizes. Avoiding unchanged frame/container assignments did not meaningfully improve timings, so that experiment was removed. Latest-message positioning issued one request taking about 1 ms; warm saved-position requests took about 3 ms. These synchronous request durations do not include all subsequent layout work.

A macOS `sample` capture of the isolated benchmark process showed substantial work in SwiftUI graph construction and nested layout. External sampling perturbed execution enough to trip two benchmark deadlines; that run is useful only for stack evidence, not latency comparisons. Ordinary benchmark runs and the hosted suite are run without the sampler. The next investigation should reduce or retain the recreated view hierarchy, rather than adding more text-measurement caching.

A follow-up hierarchy experiment removed empty Markdown block HStacks/padding, then also tried bypassing the emoji TimelineView for text with no custom emoji. Median first-layout / main-thread CPU times for the 150-message fixture were 349 / 381 ms (Markdown wrappers only), 387 / 428 ms (both changes), and 354 / 386 ms (restored control). The roughly 1% Markdown-only difference is too small to distinguish confidently from run-to-run variation, and both variants still materialized 102 native text blocks. Both wrapper-removal experiments were reverted; those experiments did not merge blocks.

Merging consecutive unquoted paragraphs and list items reduced native text blocks from 102 to 66 in the same fixture. After correcting native paragraph spacing to match the existing stack gap, median first-layout / main-thread CPU times were 322 / 349 ms with merging and 351 / 384 ms in an unmerged control using the same parser and instrumentation: approximately 8% lower first-layout time and 9% less main-thread CPU. Headings, quotes, rules, and fenced code remain separate. These are local Debug measurements, not a guarantee for every message mix.

For before/after visual comparisons at 280- and 480-point column widths, run the opt-in test `'-only-testing:SidetableTests/renderBenchmarkMergedMarkdownComparison(width:)'`. It prints `MARKDOWN_COMPARISON` paths for PNGs in the hosted app's permitted temporary directory. The comparison covers wrapping, nested lists, wide numbered markers, links, emphasis, inline code, quotes, and fenced code. Grouped paragraph tests also verify soft breaks, mention destinations, emoji attachments, and selection across list items.

The diagnostic journal also records these milestones under `category: navigation`, correlated by a fresh `navigation` UUID per selection. `milliseconds` is monotonic elapsed time from selection; `durationMilliseconds` is the measured operation itself, where present. Each phase is logged at most once per selection. `firstLayout` means the scroll observer has nonempty document and viewport geometry; `scrollRequested` means a positioning request was issued. Neither is a compositor/first-paint measurement. `positionReported` means visible message anchors were found by the existing debounced observer, which waits 150 ms. The first timeline and thread-summary measurements do not include subsequent SwiftUI body evaluations. Room and server identifiers remain anonymous.

App tests use an in-memory credential store, never macOS Keychain. The test scheme sets `SIDETABLE_TESTING=1`, and the hosted app starts with preview data instead of loading real accounts. Tests may inject their own `CredentialStore`; normal app launches continue to use Keychain.

## Protocol probe

Without `--local-mutations` or `--local-history`, the probe only signs in as a guest and loads rooms/history. Mutation tests are restricted to loopback hosts. They create test rooms/messages in the local server, so use a disposable database or `--store memory`.

The command-line probe exercises the same protocol core as the app:

```sh
swift run --package-path Packages/ApronCore apron-probe wss://server.apron.chat/
swift run --package-path Packages/ApronCore apron-probe wss://server.apron.chat/ --inspect-threads
swift run --package-path Packages/ApronCore apron-probe ws://127.0.0.1:8080/ws --local-mutations
```

## Upload integration

The opt-in native upload test requires a disposable reference server listening on port 18080:

```sh
# From the reference-server checkout:
go run ./cmd/aprond --addr 127.0.0.1:18080 --store memory --upload.dir /tmp/sidetable-test-uploads
# From this repository:
TEST_RUNNER_SIDETABLE_UPLOAD_INTEGRATION=1 make test-app
```

This test posts only to loopback. It simulates a lost acknowledgement, verifies original-operation retry, uploads and downloads the file, and checks that the consumed write URL cannot be reused. The normal test suite skips it.

## History integration

The loopback-only `--local-history` probe additionally seeds 240 messages in a disposable public room and verifies that a fresh reader loads a recent page, then fetches the rest without duplicates:

```sh
swift run --package-path Packages/ApronCore apron-probe ws://127.0.0.1:8080/ws --local-history
```

## Preview fixtures

Use `--preview --preview-links --preview-composer` to inspect outgoing link cards with deterministic local image fixtures, without fetching metadata or sending messages. Composer UI regression tests verify image display and removal/restoration, preservation of the URL, and persistence of exclusions across conversation changes. To additionally verify the native website fetcher and submitted original OpenGraph image URL/dimensions against the public statusbar site, run `TEST_RUNNER_SIDETABLE_LIVE_LINK_PREVIEW=1 make test-app`; the live test is skipped by default. Use `TEST_RUNNER_SIDETABLE_LIVE_YOUTUBE_OG=1 make test-app` to verify that a public YouTube page supplies image and HTML-player metadata through both an immediate Send and a completed composer preview. The test inspects the actual outgoing message frame using an in-memory transport; it never posts to a public server.

Use `--preview --preview-sign-in` to inspect the v9 browser-code sign-in screen without connecting. Preview fixtures include Markdown in Development and sample upload states in Design. Launch with `--preview --preview-development` or `--preview --preview-uploads` to open either directly. `--preview --preview-history` displays the older-history control without making network requests. `--preview --preview-latest` opens a long conversation to verify that its latest message is visible by default. `--preview --preview-arrivals` adds three live messages after opening; add `--preview-reading` to check the badge while positioned in older history.

For isolated room layout screenshots, run the built app with `--preview --render-preview /tmp/room.png --preview-room-details --preview-private-room`. Replace `--preview-room-details` with `--preview-room-editor` to inspect the editor. Use `--preview-unread-divider` with the main conversation renderer to inspect the unread-message boundary. Use `--preview-mute-timers` to inspect timed and indefinite sidebar indicators alongside an unread badge. Use `--preview-members` for the rooms → members → conversation layout; add `--preview-narrow` to check a narrow window. The renderer prints the actual output path inside the app's temporary directory.

## Reference-server compatibility

The reviewed protocol is saved verbatim in [PROTOCOL.md](../PROTOCOL.md), at revision [`74f999d6`](https://github.com/shazow/apron/blob/74f999d60d85e6610b1ad4690f4ee056d8707773/PROTOCOL.md) (v10, reviewed 2026-11-28), alongside [the extension index](../EXTENSIONS.md) and [definitions](../extensions/). The extension snapshot uses the current revision; all 19 replay fixtures remain pinned to `24b36eab`, including live-text completion. See [the compatibility record](protocol.md) for implemented changes and unsupported optional features. Previously recorded v9 integration used reference server `cfcd12a4cf60e072fe71feea244ef95b929b5f11`; earlier v8 checks used `067083815be6b113e7d35f6569fa35dee0052fd5`. From its checkout:

```sh
go run ./cmd/aprond --addr 127.0.0.1:8080 --store memory
```

Room/history handling also incorporates the later v9 delivery-field clarifications: omitted live delivery fields retain their values, delivery fields inside historical room records are ignored, and history response bounds still update pagination. Regression tests cover these rules; the replay-fixture pin above remains unchanged.

Unread panel regression: launch with `--preview --preview-restored --preview-unread-clear` to open an older position with 49 unread messages. Clicking **Latest** must clear the sidebar unread count and the New divider. Launch with `--preview --preview-restored-short` to reopen a short conversation at a saved position; **Latest** must not appear. Launch with `--preview --preview-latest --preview-unread-recent` to open at the latest message with two unread: the unread count clears but the New divider stays until you scroll away and return. Native clipping tests verify partially visible and offscreen panels do not qualify as readers.

Use `--preview --preview-members` to inspect the members sidebar between room navigation and the conversation. The members UI test verifies room switching, search reset, column order, resizing, and collapsing to the count-and-avatar strip. Single-conversation navigation tests verify one composer, saved drafts, and removal of multi-panel actions. Legacy layout migration tests verify that only the last active valid conversation is restored.

Message context-menu UI coverage right-clicks plain text and Markdown directly, checks selected-text Copy and the Message Actions submenu, and verifies reply dispatch. Native text tests cover wrapping, selection preservation, Markdown styling, links, and menu availability.

Use `--preview --preview-threads` for eight threads with summaries and descending activity times. The sidebar UI test covers recent-thread ordering, summary display, older-thread disclosure, and keeping the selected thread visible.

Use `--preview --preview-apron-cards` for same-server room and profile cards. The UI test checks local details and direct profile navigation; app tests cover message excerpts, deleted and unloaded messages, account isolation, duplicate embeds, code blocks, and local-only preview removal.

## Custom emoji

Use `--preview --preview-custom-emoji --render-preview /tmp/sidetable-emoji.png` for local animated and static emoji in messages and reactions. The fixture includes adjacent keys, overlapping colons, links, code, hidden entries, and unknown-key fallbacks. Use `--preview --preview-emoji-picker --render-preview /tmp/sidetable-emoji-picker.png` to inspect categories and the combined picker. All fixture catalogs and images use data URLs; they make no network requests. Toggle macOS Reduce Motion to verify the static-image path.

Hosted tests cover catalog validation and URL policy, bounded raster decoding, cache isolation and stale-load cancellation, request concurrency, memory limits, text matching, copy/selection behavior, and completion.

Use `--preview --preview-server-details --render-preview /tmp/server-details.png` to inspect server information and sharing, `--preview --preview-custom-emoji --preview-server-management --render-preview /tmp/server-management.png` for management forms, and `--preview --preview-upload-guidance --render-preview /tmp/upload-guidance.png` for attachment guidance. Management actions are disabled in preview mode. Add `--preview-cooldown` to the normal preview to inspect the composer countdown.

Add `--preview-server-emojis` to the server-management renderer to inspect the slide-out emoji grid. Use it with `--preview-custom-emoji` for a local catalog, including hidden emoji. Save is disabled in preview mode.

Use `--preview --preview-room-references --render-preview /tmp/room-references.png` to inspect room and numeric thread references alongside unknown-ID and code fallbacks.

Use `--preview --preview-composer --preview-rich-composer --render-preview /tmp/rich-composer.png` to inspect reference tokens and Markdown styling in a draft. Use `--preview --preview-rich-editor --render-preview /tmp/rich-editor.png` for Edit Message. Hosted tests cover raw-text round trips, clipboard serialization, atomic deletion, undo/redo, input-method composition, and Unicode/CRLF source positions.

Use `--preview --preview-inline-edit --render-preview /tmp/inline-edit.png` to inspect message editing in the compose area. The UI test `testEditingUsesComposerAndCancelRestoresTheUnsentDraft` verifies that editing opens no sheet/window and Cancel restores the draft.

Diagnostic journal tests cover rotation limits, anonymous room correlation, persistence across logger instances, and fallback after a disk failure. Scripted session tests verify read-request start/completion pairing, timing, triggers, and cooldown skips; authentication payloads never enter diagnostic events. Hosted tests disable the shared journal's disk output and use temporary directories for persistence checks.

Transcript positioning tests also host real message rows in a lazy stack, open and reopen short and long histories, resize the viewport, and verify that the latest row is actually materialized and visible. Native observer tests verify that positioning is delegated to SwiftUI without directly changing clip bounds, and that unchanged geometry does not cause repeated requests.

Full conversation-panel tests restore a saved latest-message position and switch between rooms repeatedly with 13 and 150 mixed-content messages. They verify that every row in the displayed batch is materialized and that the latest message remains visible. The separate lazy-stack fixture exercises the scroll observer; it is not the production transcript renderer.

The main preview renderer includes native window chrome. Hosted title tests verify that room/thread selection and membership changes update the title, and that the navigation title reaches an actual NSWindow. Conversation search and room details are available through sidebar context menus; Command-F remains available.

Use `--render-preview /tmp/external-thumbnail.png --preview-external-thumbnail` to inspect the external-thumbnail consent controls inside a link card. Add `-trustedMediaDomains i.ytimg.com` to load the example YouTube thumbnail for that process only, without changing saved preferences.


## Streaming display verification

Core tests cover split/malformed UTF-8, append corrections, ANSI cursor/erase/color handling, bounded screens, and discarded OSC/DCS controls. Hosted tests use a local URLProtocol fixture with the protocol-required `nosniff` header to exercise incremental HTTP delivery, interrupted responses, replay replacement, cancellation, origin restrictions, final snapshots, account isolation, and terminal window lifecycle.

To render a saved ANSI output file without connecting, set `TEST_RUNNER_SIDETABLE_TERMINAL_PREVIEW=/absolute/path/to/output.txt` and run the hosted `renderTerminalPreview()` test. It prints `TERMINAL_PREVIEW` followed by the PNG path. The linked public terminal example (message `1793551647074`) was retrieved using read-only guest history and used for visual verification; no public messages or stream uploads were created.

## Production scrolling profile (2026-11-09)

The opt-in `renderBenchmarkProductionScrolling(count:corpus:)` test hosts the actual `ConversationView`, rather than the older lazy-stack control. It restores the first message to materialize all 30 or 150 rows, checks that every expected row exists, and sweeps the transcript down and back in 60 normalized steps. Each step moves the native clip view, settles layout, yields for 1 ms, and settles again. A second sweep inserts one message in another room per step. Fixtures use isolated storage and no session; remote embed images remain blocked.

```sh
TEST_RUNNER_SIDETABLE_BENCHMARK=1 xcodebuild -project Sidetable.xcodeproj -scheme Sidetable \
  -derivedDataPath build -destination 'platform=macOS' CODE_SIGN_IDENTITY=- SWIFT_OPTIMIZATION_LEVEL=-O \
  '-only-testing:SidetableTests/renderBenchmarkProductionScrolling(count:corpus:)' test
```

Optional `TEST_RUNNER_SIDETABLE_SCROLL_CORPUS` selects `plain`, `mixed`, or `gfm`; `TEST_RUNNER_SIDETABLE_SCROLL_ROWS` selects 30 or 150; `TEST_RUNNER_SIDETABLE_SCROLL_PHASE` selects `scroll` or `unrelatedUpdates`; `TEST_RUNNER_SIDETABLE_SCROLL_STEPS` changes the default 60 steps. `SCROLL` output reports wall and main-thread CPU distributions, text-view counts, and existing render counters. Setup elapsed time includes explicit settling sleeps and is not a first-layout latency metric.

Baseline: commit `6d24a6e`, arm64, macOS 27.0.1, Debug configuration with Swift `-O`, main-thread checker enabled. Median wall milliseconds per step:

| Corpus | Materialized messages | Native text views | Scroll only | Scroll + unrelated arrival |
| --- | ---: | ---: | ---: | ---: |
| Plain text | 30 | 30 | 3.91 | 25.81 |
| Mixed Markdown/embeds | 30 | 66 | 6.01 | 51.83 |
| Tasks + table in every message | 30 | 390 | 12.57 | 70.64 |
| Plain text | 150 | 150 | 15.27 | 131.18 |
| Mixed Markdown/embeds | 150 | 330 | 30.20 | 263.22 |
| Tasks + table in every message | 150 | 1950 | 63.40 | 375.71 |

These are synthetic work-per-step measurements, not measured display FPS or trackpad latency. Steps span a different distance for each document height. The 1 ms yield, explicit layout settling, hosted-test instrumentation, and current machine load affect timings. The update phase is a stress test, with one unrelated arrival per step, not an estimate of ordinary server traffic. No browser comparison, video/animated media, or network latency was measured. GFM is deliberately table-heavy. A regular unoptimized Debug comparison showed the same scaling: 7.60/53.80 ms for 30 mixed rows and 30.61/276.38 ms for 150 mixed rows (scroll/updates).

Evidence and recommended order:

1. **Isolate row observations from the whole server snapshot.** Sixty unrelated arrivals triggered 1,800 row-body evaluations with 30 rows and 9,000 with 150 rows. `ServerModel.snapshot` is one observed value; rows and their derived properties read it directly. Introduce stable room/row presentation state and publish only changed values. Preserve changes to author profiles, mentions, reactions, capabilities, read receipts, media policy, and editing permissions. Add a deterministic regression that an unrelated-room arrival does not reevaluate unchanged row bodies; keep timing comparisons opt-in.
2. **Bound the live transcript hierarchy.** The eager stack retains all displayed rows. Plain scrolling had almost no row-body reevaluation but still scaled steeply with row/view count. A separate five-second `sample` capture of 150 mixed rows showed substantial AppKit layout and SwiftUI AttributeGraph update/dirty-propagation work, including focus-preference reduction. Sampled-run timings were excluded from the table. Prototype reusable viewport rows with measured heights and stable message anchors; an AppKit table/collection view is a candidate, not yet a proven fix. Saved-position restoration, latest-message following, history prepends, resizing, selection, and accessibility must remain correct.
3. **Reduce task/table view counts after the above.** This GFM fixture creates 13 native text views per message (heading, three tasks, nine table cells). Preserve accessible checkbox interaction, column alignment, links, images, and selection while investigating grouping or a specialized renderer. This is a multiplier of the hierarchy problem, not evidence that Markdown parsing is the main bottleneck.

Do not prioritize more text-measurement caching on this evidence. Across all 60 mixed/150 unrelated-update steps, instrumented text measurement totaled about 66 ms and text updates about 5 ms; median CPU per individual step was about 263 ms. Those counters are inclusive and should not be added to estimate exclusive CPU usage. Existing text caches are effective; most cost lies elsewhere in view update/layout.

A reversible experiment removed only the transcript's `.scrollTargetLayout()` registration. With 150 mixed rows, the optimized baseline / experiment / restored-control medians were 30.20 / 26.53 / 29.45 ms for scrolling, and 263.22 / 234.85 / 289.74 ms with unrelated updates. The existing saved-position/room-switch regression passed all four argument combinations during the experiment. This suggests a modest improvement worth a focused change, but does not solve either large-history scrolling or snapshot fan-out. Validate linked-message jumps, latest following, history prepends, and keyboard/accessibility navigation before shipping it. Production source was restored; only the benchmark and this report remain changed. The final restored-control benchmark passed.

### Implemented follow-up

The scroll-target removal is now retained, and message rows have an equatable presentation boundary. Unrelated records are excluded from each row’s history dependencies. Profile-button labels use the same presentation data instead of independently observing the entire server snapshot; opened profile sheets still read live state.

With the same optimized mixed-message benchmark, the combined changes produced:

| Materialized rows | Baseline scroll | Updated scroll | Baseline with unrelated updates | Updated with unrelated updates |
| --- | ---: | ---: | ---: | ---: |
| 30 | 6.01 ms | 4.45 ms | 51.83 ms | 22.70 ms |
| 150 | 30.20 ms | 26.15 ms | 263.22 ms | 117.52 ms |

For 60 unrelated updates, row-body evaluations fell from 1,800/9,000 to zero for 30/150 rows, respectively. The conversation and lightweight dependency checks still run, and the eager hierarchy still participates in layout; these changes do not provide frame-budget guarantees or virtualization. The baseline limitations above still apply.

The hosted suite passed 323 tests after the changes. New deterministic regressions verify zero row-body/text-content updates for unrelated arrivals, exactly one row-body evaluation for a visible edit, reaction, or same-room arrival, and continued font-size observation. Presentation tests cover aliases, user/room data, reply and link targets, account/connection/capability/media-policy changes, reactions, read receipts, and exclusion of unrelated history. A production-view navigation test expands beyond the initial batch for linked messages and verifies targets after resizing. Existing saved-position, latest-following, native scrolling, editing, and selection checks also pass. Editing/read-receipt and GFM previews were rendered and visually checked.
