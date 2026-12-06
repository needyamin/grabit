# grabit for Spid3r

**A yt-dlp-style media download engine, built in pure Spid3r.**
`grabit` takes a media URL — a direct file, an HLS `m3u8`, a DASH `mpd` — lists
its formats, picks one with `-f` expressions, downloads it (native segment
engine or ffmpeg), and post-processes it with ffmpeg: mux video+audio, remux
containers, extract audio.

```bash
# run the CLI straight from a checkout (no install)
spid3r run src/cli.mt -F <url>

# install the [bin] entry as a global `grabit` command
spid3r tool install grabit --path .     # from this directory
spid3r tool install grabit              # once published to a registry

# or use it as a library dependency in a project
spkg add grabit --path /path/to/grabit
```

Tool install compiles the package (`grabit.matrixc`), so re-run it after
editing the source — an installed tool does not track your working copy.

> **Scope, stated plainly.** v0.1.0 is the *engine* plus the first site
> extractor. It downloads what a URL actually points at. **YouTube works**
> (30 formats, verified downloads) with a known gap: some videos need a PO
> token and return 403. A generic **webpage** link still will not work — that
> needs HTML scraping (v0.2.0).

---

## Quickstart (CLI)

```bash
# what can this URL give me?
grabit -F "https://example.com/master.m3u8"

# best quality, default name template
grabit "https://example.com/master.m3u8"

# pick video + audio separately and mux them
grabit -f bv+ba "https://example.com/manifest.mpd"

# audio only, as mp3
grabit -x --audio-format mp3 "https://example.com/master.m3u8"

# choose the container and the filename
grabit --merge-output-format mkv -o "downloads/%(title)s [%(format_id)s].%(ext)s" URL
```

One URL per invocation. Exit code `0` on success, `1` on any error (the reason
is printed as `[error] ...`).

## Quickstart (library)

```spid3r
import "grabit/lib" as dl;

fn main() {
    let r = dl.download("https://example.com/master.m3u8", map(
        "format", "bv+ba",
        "output", "downloads/%(title)s.%(ext)s",
        "merge_format", "mp4",
    ));
    if r.is_err() {
        println("failed: " + dl.reason(r));
        return 1;
    }
    let out = r.unwrap();
    println("wrote " + string(out["path"]));
    for line in out["log"] {
        println(string(line));
    }
    return 0;
}
```

`download` returns `ok(map{"path", "info", "log"})` — `path` is the finished
file, `info` the InfoDict it acted on, `log` the progress lines (always filled,
even with `quiet`, so the caller decides what to print).

---

## What it can download (v0.1.0)

| Source | Engine | Notes |
|---|---|---|
| Direct `https` file (mp4/mkv/webm/mp3/…) | buffered (netstack) or ffmpeg stream | `probe` sniffs content-type/length; over `max_buffer_mb` it streams to disk through ffmpeg instead of buffering |
| HLS `.m3u8` — plain TS | **native** | master → best variant, segments fetched with N workers, joined by the ffmpeg concat demuxer |
| HLS `.m3u8` — fMP4 (`EXT-X-MAP`) / byterange | ffmpeg | ffmpeg reads the playlist URL directly |
| DASH `.mpd` | ffmpeg (`dashdec`), native fallback | native path expands `SegmentTemplate`/`SegmentList`, downloads init + segments, concatenates |
| AES-128 encrypted HLS | ❌ not yet | rejected with an actionable error (v0.2.0) |
| Any webpage / site player | ❌ not yet | no HTML scraping yet — pass the manifest or file URL |
| **YouTube** (watch / `youtu.be` / shorts / embed / live) | ✅ works (partial) | real extractor: 30 formats, 4K → 144p, audio-only; downloads verified end-to-end. Some videos return 403 — see below |

### YouTube status

`src/extractors_youtube.mt` — fixture-tested against a captured player response
and verified live on 2026-12-06:

```
grabit -F <youtube url>          → 30 formats, 4K VP9 → 144p, m4a/opus audio
grabit -f ba <url>               → 3.28 MiB m4a   ✅
grabit -f bv+ba <url>            → h264 320x240 + aac, 19.06s mp4   ✅
grabit -f ba -x --audio-format mp3 <url> → 448 KiB mp3   ✅
```

How it works: the watch page supplies metadata and the live `visitorData`; the
**ANDROID (client 3) and IOS (client 5) InnerTube clients** then return
`streamingData` with **plain `url` fields and zero `signatureCipher`** — so no
JavaScript decipher is needed. WEB and ANDROID_VR are dead ends for now
(`UNPLAYABLE` / `LOGIN_REQUIRED`). Client versions live in one place
(`client_specs()`); when YouTube retires one it answers HTTP 400 and a new
version is a one-line change.

**Known limitation — PO token.** Some videos return `HTTP 403` from
`googlevideo.com` even with a fresh URL and the right client: those streams
require a PO token (`pot=`), which YouTube generates with obfuscated JS
(BotGuard). In a sample of six videos, two downloaded and four returned 403 —
licensed music was the most common failure. Closing that gap means running
BotGuard in a JS runtime (Node is already supported by the harness design).

Also note: YouTube refuses VPN/proxy/datacenter IPs outright
(`LOGIN_REQUIRED` — "Sign in to confirm you're not a bot"). Cloudflare WARP is
blocked. Use a clean connection, or `--cookies` with a signed-in session.

Formats, resolution, bitrates and filesize are read from the manifest. For a
plain direct file the codecs are unknown, so `-F` shows one row and `-f b`
(the default) is what you want — `bv` / `ba` need real manifest metadata.

---

## Requirements

- **Spid3r** >= 1.5.6
- **netstack** and **ffmpeg** Spid3r packages (declared dependencies)
- **An ffmpeg binary** — `ffmpeg` and `ffprobe` must be resolvable:

```bash
# either on PATH
export PATH="/path/to/ffmpeg/bin:$PATH"
# or pointed at explicitly
export FFMPEG_PATH="/path/to/ffmpeg"
export FFPROBE_PATH="/path/to/ffprobe"
```

ffmpeg is required for `-x`, muxing, remuxing, HLS assembly, DASH and large
direct downloads. Only small direct downloads work without it. When it is
missing the error names the three ways to fix it.

---

## CLI reference

| Flag | Meaning |
|---|---|
| `-f FMT` | Format expression (see below). Default `b`. |
| `-o TMPL` | Output template. Default `%(title)s [%(id)s].%(ext)s`. Directories are created. |
| `--merge-output-format FMT` | Container for merged/remuxed output (`mp4`, `mkv`, …) |
| `-x` | Extract audio after downloading |
| `--audio-format FMT` | `mp3` (default), `m4a`, `flac`, `ogg`, `opus`, `wav` |
| `--cookies FILE` | Netscape cookies file (the format browsers export) |
| `--referer URL` | `Referer` header |
| `--header "K: V"` | Extra request header, repeatable |
| `--proxy URL` | Proxy URL (routed through netstack) |
| `-N, --concurrency N` | Parallel segment downloads for HLS/DASH (1–8, default 4) |
| `--max-buffer-mb M` | Above this size, direct downloads stream via ffmpeg (default 512) |
| `-q, --quiet` | Suppress progress output |
| `-F, --list-formats` | Print the format table and exit, no download |
| `-h, --help` / `--version` | Usage / version |

### Format selection (`-f`)

| Expression | Picks |
|---|---|
| `b`, `best` | highest total bitrate |
| `bv`, `bestvideo` | best video-only stream (height, then tbr) |
| `ba`, `bestaudio` | best audio-only stream (abr, then tbr) |
| `bv+ba` | best video **and** best audio, downloaded separately then muxed |
| `worst` | lowest positive bitrate |
| `a/b` | first alternative that resolves wins (`nope/b` → `b`) |

Not supported in v0.1.0: `bv*+ba`, `[height<=720]` filters, groupings, and
merge combinators other than `bv+ba`. These produce an explicit
"not supported in grabit v0.1.0" error rather than silently picking something
else.

### Output templates (`-o`)

Fields: `%(title)s` `%(id)s` `%(ext)s` `%(extractor)s` `%(format_id)s`.
`%%` is a literal percent.

- Path separators in the template split directory prefix from filename, and
  **the directory is created for you**.
- Field *values* are sanitized (`<>:"/\|?*` and control chars → `_`), so a
  title containing `/` can never escape the target directory. Filenames are
  trimmed and capped at 180 characters.
- `%(format_id)s` renders `137+140` for a merged selection.

---

## Library API

Facade: `import "grabit/lib" as dl;`

### Download

| Function | Does |
|---|---|
| `download(url, opts)` | extract → select → render → fetch → post-process |
| `grab(url)` | same, all defaults |
| `fetch_format(fmt, out_path, opts)` | fetch one Format map to an exact path |
| `extract(url, opts)` | formats for a URL → `ok(list of InfoDict)` |
| `select_format(formats, expr)` | run a `-f` expression |
| `list_formats(formats)` | `-F` table as text |
| `render_outtmpl(tmpl, info, chosen, ext_override)` | render a template |

### Downloaders (advanced)

`parse_m3u8(text, base)` · `parse_master_url(url, opts)` · `fetch_hls(url, out, opts)` ·
`parse_mpd(text, base)` · `expand_template(...)` · `parse_mpd_formats(url, opts)` ·
`fetch_dash(url, out, opts)` · `download_direct(url, out, opts)` ·
`probe(url, opts)` · `download_small(url, path, opts)`

`parse_m3u8` and `parse_mpd` are pure (text in, map out, no network) — use them
to test parser logic against fixtures.

### Post-processing

`mux(video, audio, out, opts)` · `extract_audio(in, out, fmt)` ·
`remux(in, out, opts)` · `probe_duration(path)`

### Options (`opts` map)

| Key | Type | Default | Meaning |
|---|---|---|---|
| `format` | string | `"b"` | `-f` expression |
| `output` | string | `%(title)s [%(id)s].%(ext)s` | template |
| `audio_only` | bool | false | extract audio (`-x`) |
| `audio_format` | string | `"mp3"` | audio target |
| `merge_format` | string | `""` | container for merged output |
| `cookies` | map or string | — | cookie jar **or** Netscape file path |
| `referer` | string | — | `Referer` header |
| `user_agent` | string | — | `User-Agent` header |
| `headers` | map | — | verbatim extra headers |
| `proxy` | string | — | proxy URL |
| `concurrency` | int | 4 | segment workers (clamped 1–8) |
| `retries` | int | 2 | per-request retries |
| `timeout_ms` | int | 0 | per-request timeout (0 = none) |
| `segment_retries` | int | — | retries per segment |
| `segment_delay_ms` | int | — | politeness delay between segments |
| `max_buffer_mb` | int | 512 | direct-download buffering cap |
| `quiet` | bool | false | suppress downloader progress |

---

## How it works

```
registry.match_and_extract   → InfoDict + normalized Format list
  └─ extractors_generic      → probe the URL, classify direct / hls / dash
format_sel.select_format     → -f expression → {format} or {video, audio}
outtmpl.render               → path from template (sanitized, dir created)
manager.fetch_format         → dispatch on protocol:
     hls   → dl_hls.fetch_hls    (native segments, or ffmpeg for fMP4)
     dash  → dl_dash.fetch_dash  (ffmpeg dashdec, native fallback)
     https → probe length: small = netstack, large = ffmpeg stream
             (container mismatch → remux into the requested one)
pp_ffmpeg                    → mux / remux / extract audio
```

Two design consequences worth knowing:

- **netstack buffers whole bodies in memory**, so large transfers never go
  through it — `dl_ffmpeg` streams them to disk instead. This mirrors yt-dlp's
  own hlsnative-vs-ffmpeg split.
- **Manifest parsing is hand-rolled** (no regex in Spid3r): m3u8 is parsed as
  line/tag directives, mpd through a small tag walker.

---

## Hard limits (permanent, not roadmap items)

- **No DRM circumvention, ever.** Widevine, FairPlay, PlayReady: out of scope
  permanently. If a stream is DRM-protected, grabit cannot and will not help.
- **Anti-bot systems are an arms race.** YouTube's signature ciphers and PO
  tokens are not implemented. When site extractors land they will port only
  publicly documented techniques, and they may lag upstream. grabit says this
  honestly instead of pretending otherwise.
- **You are responsible for what you download.** Comply with the terms of
  service of the sites you access and with the copyright law that applies to
  you. grabit is a tool; the permission is yours to have.

---

## Testing

```bash
spid3r test --filter test_hls_parse   # one offline suite
spid3r test                           # everything (live suites included)
spid3r run tests/test_live_hls.mt     # one live suite, needs network + ffmpeg
```

Offline suites cover the m3u8/mpd parsers, the `-f` engine, the output-template
engine, the InfoDict contract, header/cookie plumbing, ffmpeg post-processing
and the CLI argument parser — no network needed. Live suites run against stable
public streams (Apple bipbop, Mux, DASH-IF/Akamai) and assert duration and
size via ffprobe; they print `SKIP` instead of failing when the network or
ffmpeg is unavailable. `spid3r test` with no filter runs the live suites too,
so it is slow on a cold connection.

---

## Roadmap

| Release | Content |
|---|---|
| **v0.1.0** (this) | Engine: direct + native HLS + DASH, `-f`/`-F`/`-o`, mux/remux/`-x`, cookies/headers/proxy, CLI. 1 extractor. |
| v0.2.0 | Generic **HTML** extractor (`og:video`, `<video>`, JSON-LD, iframes), AES-128 HLS, subtitles discovery, rate limiting, byte ranges, full template field set, ~5 trivial site formats |
| v0.3.0 | Extractor framework + fixture-based tests (recorded snapshots, no live network), first ~15 site extractors, playlists/queues |
| v0.4.0 | Harder sites (player-response JSON, light anti-bot), begin YouTube via public techniques, ~30 extractors |
| v0.5.0+ | Breadth program: continuous extractor growth, compatibility fixes, contribution guide |

## License

MIT — see [LICENSE](LICENSE). `grabit` drives an externally installed ffmpeg as
a separate process; FFmpeg is licensed under its own terms and is not
distributed with this package.
