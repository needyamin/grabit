# grabit — yt-dlp-style media download engine for Spid3r — MASTER PLAN

Version of plan: 2026-12-06 · Status: approved direction · Package: `grabit`

## 1. Mission

**grabit downloads any video or audio from the internet, the way yt-dlp does.**
Same-to-same is the destination, reached in stages: first the *engine* reaches
parity (formats, manifests, muxing, CLI), then *extractor breadth* grows release
by release until grabit covers the sites people actually use. "Whatever it takes"
is the operating mode: this is a multi-release program, not a one-shot package.

Two truths shape the plan:

1. **The engine is buildable now.** Direct URLs, HLS (m3u8), DASH (mpd), format
   selection, ffmpeg post-processing — every building block already exists in the
   Spid3r ecosystem (netstack HTTP client, ffmpeg package, exec pattern).
2. **The breadth is a program, not a sprint.** yt-dlp carries ~1800 extractors
   maintained by a community against sites that change weekly. grabit reaches
   that power by porting yt-dlp's *architecture* (pluggable extractors with
   fixture-based tests) so the count can grow — including contributions — without
   each addition destabilizing the core.

**Hard limits (permanent, stated in README):** no DRM circumvention (Widevine,
FairPlay, PlayReady — never). Platform anti-bot systems (YouTube signatures/PO
tokens) are supported only through yt-dlp's own public techniques as they are
re-implemented over time — this is an arms race and grabit says so honestly.
Users are responsible for complying with site Terms of Service and copyright.

## 2. Architecture (yt-dlp's design, ported)

```
grabit/
  core/
    info_dict.mt      # InfoDict: id, title, formats[], subtitles, thumbnails...
    extractor.mt      # InfoExtractor base: url matchers, _extract() contract
    registry.mt       # extractor registry: ordered matchers -> extractor
    format_sel.mt     # format selection: -f "bv*+ba/b" expression engine
    outtmpl.mt        # output template: %(title)s.%(ext)s engine
    manager.mt        # DownloadManager: orchestrate extract -> select -> fetch
    queue.mt          # batch/playlist queue, retry + politeness policy
  downloaders/
    http.mt           # ranged HTTP download (netstack), resume, headers
    hls.mt            # NATIVE HLS: master/media playlists, EXT-X-MAP,
                      # AES-128 (fetch key, decrypt segments), byterange
    dash.mt           # mpd: Period/Representation/SegmentTemplate/SegmentList
    ffmpeg_dl.mt      # ffmpeg-as-downloader fallback for exotic streams
    hlsnative.mt      # shared segment fetch loop (spawn workers, cap N)
  postprocessor/
    ffmpeg_pp.mt      # mux audio+video, remux container, extract-audio (-x)
    embed_pp.mt       # embed thumbnail/metadata/chapters (ffmpeg)
  extractors/         # one file per site + generic.mt (Tier-2 HTML scraper)
    generic.mt        # og:video, <video>/<source>, JSON-LD VideoObject, embeds
    ...               # site extractors, each with tests/fixtures snapshot
  cli/
    grabit.mt         # CLI: flags mirroring yt-dlp (subset that grows)
  lib.mt              # facade: import "grabit/lib" as dl
```

Dependencies: `netstack` (HTTP(S), cookies, proxy), `ffmpeg` (muxing/PP).
Everything else pure Spid3r. CLI ships via `[bin] grabit`.

### yt-dlp behaviors ported by milestone

| yt-dlp behavior | grabit port | When |
|---|---|---|
| `-F` / `--list-formats` | format table renderer on InfoDict | v0.1.0 |
| `-f "bv*+ba/b"` | format_sel expression engine (subset, then fuller grammar) | v0.1.0 basic → grows |
| `-o "%(title)s.%(ext)s"` | outtmpl engine (core fields first, then full field set) | v0.1.0 basic → grows |
| `-x --audio-format mp3` | ffmpeg_pp extract-audio + codec map | v0.2.0 |
| `--merge-output-format` | ffmpeg_pp mux | v0.1.0 |
| HLS native downloader | hls.mt (m3u8, EXT-X-MAP, AES-128, byterange) | v0.1.0 core, AES-128 v0.2.0 |
| DASH downloader | dash.mt (mpd, SegmentTemplate/List/BaseURL resolution) | v0.1.0 basic → grows |
| `--cookies`, `--referer`, `--headers`, `--proxy` | netstack passthrough | v0.1.0 |
| `--rate-limit`, `--retries`, `--fragment-retries` | queue.mt politeness policy | v0.2.0 |
| Generic extractor | generic.mt (og:, <video>, JSON-LD, iframes) | v0.2.0 |
| Playlist/expand support | queue.mt batch semantics | v0.3.0+ |
| Subtitles (download/embed) | InfoDict.subtitles + ffmpeg_pp embed | v0.3.0 |
| Per-site extractors w/ fixture tests | extractors/*.mt + tests/fixtures snapshots | v0.3.0+ ongoing |
| SponsorBlock, JS runtimes, auth flows | later, per demand | backlog |

## 3. Release roadmap (extractor-count targets tracked per release)

- **v0.1.0 — Engine.** Direct URLs (content-type sniffing, ranged, resume),
  native HLS (master → variant → media playlists, EXT-X-MAP fMP4 init,
  TS + fMP4 segments), basic DASH, `-f`/`-F`/`-o` basics, ffmpeg mux PP,
  cookies/referer/headers/proxy passthrough, CLI. Tested against Apple bipbop,
  Mux/Bitmovin public test streams. **Extractors: generic URL (1).**
- **v0.2.0 — Breadth begins.** Generic HTML extractor, AES-128 HLS, subtitles
  discovery, `-x` audio postprocessor, byte ranges, rate limiting, output
  template full field set. **Extractors: generic + ~5 trivial site formats**
  (sites whose pages embed direct manifest URLs).
- **v0.3.0 — Extractor framework.** Formal InfoExtractor contract, registry
  ordering, **fixture-based tests** (recorded HTML/JSON snapshots — no live
  network in tests), self-test harness (`grabit --extractor-tests`), first real
  site extractors chosen by stability (public APIs, embeds, archive.org,
  public Vimeo, direct-embed sites). Playlist/queue semantics. **Target: ~15.**
- **v0.4.0 — Hard sites, part 1.** Extractors for sites with player-response
  JSON but light anti-bot. Begin YouTube: port yt-dlp's public techniques
  (player response parsing, client variants, cipher steps) — honest arms-race
  framing, may lag upstream. **Target: ~30.**
- **v0.5.0+ — Breadth program.** Continuous extractor growth, community
  contribution guide (EXTRACTORS.md), compatibility-fix releases between
  features. Same-to-same is re-measured here: % of top-100 shared/embedded
  sites that grabit handles vs yt-dlp.

## 4. Spid3r-specific engineering notes

- **P0 — streaming download.** Verify netstack `download` streams to disk; if it
  buffers bodies in memory, fix netstack first (large files are the product).
- **Manifest parsing without regex.** m3u8 is line/tag-based — hand-rolled
  parsing is natural. mpd XML: string surgery via index_of/slice over a
  small tag-walker helper in core. Consider proposing a regex builtin upstream.
- **Parallel segments.** spawn() workers over a shared work list, concurrency
  cap 4–8, per-host politeness delay, retry with backoff, fail-policy per
  fragment (skip/retry/abort like yt-dlp's `--fragment-*`).
- **Deterministic muxing.** ffmpeg package handles concat/mux; keep ffmpeg
  fallback (`ffmpeg_dl`) for streams native parsing can't handle — same split
  yt-dlp makes (hlsnative vs ffmpeg).
- **Result conventions.** All public API returns builtin ok()/err() with
  actionable messages (house style).

## 5. Verification strategy

- Engine tests run against **stable public streams** (Apple bipbop variants,
  Mux/Bitmovin test assets, DASH-IF test vectors): assert duration/codec via
  ffprobe, file size > threshold, segment-failure policies, resume mid-stream.
- Extractor tests are **fixture-based** (recorded HTML/player JSON under
  tests/fixtures/<site>/) — extractor logic tested offline; a separate opt-in
  live suite (`--live-tests`) checks real-world drift.
- CLI golden tests; large-file test (multi-hundred-MB) on CI machine only.
- Publish flow: house pattern (spkg pack → registry → icon per rules).

## 6. Risks & mitigations

| Risk | Mitigation |
|---|---|
| netstack buffers large bodies | P0 verification; stream-to-disk fix in netstack if needed |
| No regex for scraping | Hand-rolled tag walker; upstream regex proposal |
| Site churn breaks extractors | Fixture tests catch logic breaks; live suite catches drift; fix releases |
| Anti-bot arms race (YouTube) | Port yt-dlp public techniques only; explicit "may lag upstream" stance; no DRM, ever |
| Buffer/memory on TS concat | ffmpeg concat demuxer (file list) not in-memory joins |
| Legal/ToS exposure | README disclaimer; no DRM; user responsibility statement |

## 7. Effort

v0.1.0: ~2–3 weeks-equivalent (engine + CLI + test streams). The breadth program
is ongoing by design — every later release adds extractors and formats until the
"same to same" gap is closed at whatever pace reality allows.
