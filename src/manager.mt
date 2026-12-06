// manager.mt — DownloadManager: orchestrate extract -> select -> render
// -> fetch -> post-process for grabit.
//
// Public surface (grabit v0.1.0):
//   download(url, opts)               -> Result(map{"path","info","log"})
//   fetch_format(fmt, out_path, opts) -> Result(string)
//
// opts keys (all optional):
//   format         -f expression (default "b")
//   output         -o template ("" = outtmpl default)
//   audio_only     -x: extract audio after fetching
//   audio_format   target audio ext for audio_only (default "mp3")
//   merge_format   container for merged/fetched output ("" = keep)
//   cookies/referer/headers/proxy/concurrency  -> downloader passthrough
//   max_buffer_mb  https small-vs-large threshold (default 512)
//   quiet          suppress downloader-side progress printing
//
// The result's "log" is always filled even when quiet is set — printing
// is the CLI's job, not the manager's.

import "pp_ffmpeg" as pp;
import "ffmpeg_locator" as ff_loc;
import "format_sel" as fsel;
import "outtmpl" as ot;
import "registry" as reg;
import "dl_http" as dlhttp;
import "dl_hls" as dlhls;
import "dl_dash" as dldash;
import "dl_ffmpeg" as dlff;

// ---------------------------------------------------------------------------
// option + path helpers
// ---------------------------------------------------------------------------

fn has_real(opts: map, key: string) -> bool {
    if not opts.has(key) {
        return false;
    }
    return opts[key] != null;
}

fn s_opt(opts: map, key: string, fallback: string) -> string {
    if has_real(opts, key) {
        let s = string(opts[key]).trim();
        if len(s) > 0 {
            return s;
        }
    }
    return fallback;
}

fn b_opt(opts: map, key: string, fallback: bool) -> bool {
    if has_real(opts, key) {
        return bool(opts[key]);
    }
    return fallback;
}

fn i_opt(opts: map, key: string, fallback: int) -> int {
    if has_real(opts, key) {
        return int(opts[key]);
    }
    return fallback;
}

/// Deterministic short token from a string (FNV-style rolling hash).
fn short_hash(s: string) -> string {
    let h = 216613;
    let i = 0;
    while i < len(s) {
        h = (h * 131 + ord(s[i])) % 1000000007;
        if h < 0 {
            h = h + 1000000007;
        }
        i += 1;
    }
    return string(h);
}

/// Temp directory for in-flight downloads (TEMP / TMPDIR / /tmp).
fn temp_dir() -> string {
    let t = env("TEMP");
    if t.is_some() {
        let p = string(t.unwrap()).trim();
        if len(p) > 0 {
            return p;
        }
    }
    t = env("TMPDIR");
    if t.is_some() {
        let p = string(t.unwrap()).trim();
        if len(p) > 0 {
            return p;
        }
    }
    return "/tmp";
}

/// Temp file path: grabit-<hash>-<tag>.<ext>
fn temp_path(url: string, tag: string, ext: string) -> string {
    return temp_dir() + "/grabit-" + short_hash(url) + "-" + tag + "." + ext;
}

/// Extension of a path, lowercased ("" when none).
fn ext_of(p: string) -> string {
    return path_ext(p).lower();
}

/// Null-safe string read from a format map (missing key -> fallback).
/// Formats come from teammate modules, so boundary reads stay defensive.
fn fmt_str(fmt: map, key: string, fallback: string) -> string {
    if fmt.has(key) and fmt[key] != null {
        return string(fmt[key]);
    }
    return fallback;
}

/// Null-safe int read from a format map (missing/blank -> fallback).
fn fmt_int(fmt: map, key: string, fallback: int) -> int {
    if fmt.has(key) and fmt[key] != null {
        try {
            let s = string(fmt[key]).trim();
            if len(s) > 0 {
                return int(s);
            }
        } catch (_e) {
            return fallback;
        }
    }
    return fallback;
}

/// Extension to fetch a format into: the format's declared ext, with a
/// protocol fallback when the extractor left it blank.
fn ext_for_format(fmt: map) -> string {
    let e = fmt_str(fmt, "ext", "").trim().lower();
    if len(e) > 0 {
        return e;
    }
    let proto = fmt_str(fmt, "protocol", "").lower();
    if proto == "hls" {
        return "ts";
    }
    if proto == "dash" {
        return "mp4";
    }
    return "mp4";
}

/// True when two extensions name the same wire container, so a remux would
/// be a pure copy (and needs no ffmpeg).
///
/// The ISO-BMFF family matters in practice: an audio-only `m4a` IS an mp4
/// file, and googlevideo serves both as `video/mp4`. Without this, asking
/// for `-f ba` on a YouTube video triggered a pointless m4a->mp4 remux and
/// therefore required ffmpeg just to save an audio file.
fn container_compatible(wire: string, want: string) -> bool {
    if wire == want {
        return true;
    }
    let w = false;
    let t = false;
    for e in ["mp4", "m4a", "m4v", "mov", "3gp"] {
        if wire == e {
            w = true;
        }
        if want == e {
            t = true;
        }
    }
    return w and t;
}

/// Container ext for the intermediate merged file in the -x merge path:
/// honor --merge-output-format, but never mux through a raw TS container.
fn merge_container_ext(merge_ext: string, vfmt: map) -> string {
    if len(merge_ext) > 0 {
        return merge_ext;
    }
    let ve = ext_for_format(vfmt);
    if ve == "ts" {
        return "mp4";
    }
    return ve;
}

/// Best-effort temp cleanup (never fails the download because of it).
fn cleanup(path: string) {
    if len(path) > 0 and file_exists(path) {
        file_delete(path);
    }
}

/// Directory prefix of a path ("" when the path is bare).
fn dir_prefix(p: string) -> string {
    let i = len(p) - 1;
    while i >= 0 {
        let c = p.slice(i, i + 1);
        if c == "/" or c == "\\" {
            return p.slice(0, i);
        }
        i -= 1;
    }
    return "";
}

/// Create the directory prefix of an output path when missing.
/// yt-dlp creates `-o` directories; outtmpl only renders the path.
fn ensure_out_dir(p: string) {
    let d = dir_prefix(p);
    if len(d) == 0 or file_exists(d) {
        return ok(true);
    }
    let r = dir_create(d);
    if r.is_err() {
        return err("cannot create output directory '" + d + "': " + string(r.unwrap_err()));
    }
    return ok(true);
}

// ---------------------------------------------------------------------------
// protocol dispatch
// ---------------------------------------------------------------------------

/// Classify a URL for fetch dispatch: "hls" (.m3u8), "dash" (.mpd),
/// else "https" (PUBLIC — tests assert on this directly, without
/// touching downloaders). Mirrors the blank-protocol branch of
/// fetch_format.
public fn classify_protocol(url: string) -> string {
    let u = url.trim().lower();
    if u.contains(".m3u8") {
        return "hls";
    }
    if u.contains(".mpd") {
        return "dash";
    }
    return "https";
}

/// Fetch one format to `out_path` (PUBLIC — tests use this too).
///
/// Dispatch by the format's protocol:
///   "hls"   -> dl_hls.fetch_hls (native segments + ffmpeg mux)
///   "dash"  -> dl_dash.fetch_dash
///   "https" -> probe the length: above the max_buffer_mb cap (declared
///              filesize or probed content-length) the body is streamed
///              to disk via dl_ffmpeg.download_direct; otherwise
///              dl_http.download_small buffers it, and when the wire
///              container differs from the requested one (ts→mp4 etc.)
///              it is remuxed into place via pp_ffmpeg.remux.
///
/// A format with an empty URL is a hard error. Errors from the
/// underlying downloader are passed through unchanged.
public fn fetch_format(fmt: map, out_path: string, opts: map) {
    let url = fmt_str(fmt, "url", "").trim();
    if len(url) == 0 {
        return err("selected format has no URL to fetch");
    }
    let proto = fmt_str(fmt, "protocol", "").trim().lower();
    if len(proto) == 0 {
        // classify from the URL when the extractor left protocol blank
        proto = classify_protocol(url);
    }
    if proto == "hls" {
        return dlhls.fetch_hls(url, out_path, opts);
    }
    if proto == "dash" {
        return dldash.fetch_dash(url, out_path, opts);
    }

    // https: small buffered download vs large streamed download
    let cap_mb = i_opt(opts, "max_buffer_mb", 512);
    let cap_bytes = cap_mb * 1024 * 1024;
    let declared = fmt_int(fmt, "filesize", 0);
    if declared > 0 and declared > cap_bytes {
        return dlff.download_direct(url, out_path, opts);
    }

    let wire_ext = "";
    let pr = dlhttp.probe(url, opts);
    if pr.is_ok() {
        let meta = pr.unwrap();
        let length = int(meta["length"]);
        if length > 0 and length > cap_bytes {
            return dlff.download_direct(url, out_path, opts);
        }
        let ct = string(meta["content_type"]).lower();
        if ct.contains("mp2t") or ct.contains("video/ts") {
            wire_ext = "ts";
        } else if ct.contains("mp4") {
            wire_ext = "mp4";
        } else if ct.contains("webm") {
            wire_ext = "webm";
        } else if ct.contains("matroska") {
            wire_ext = "mkv";
        } else if ct.contains("audio/mpeg") {
            wire_ext = "mp3";
        }
    }

    let want_ext = ext_of(out_path);
    if len(wire_ext) > 0 and len(want_ext) > 0 and not container_compatible(wire_ext, want_ext) {
        // the wire container differs from the requested one: land the
        // body in a wire-typed temp file, then remux into place
        let tmp = temp_path(url, "dl", wire_ext);
        cleanup(tmp);
        let dl = dlhttp.download_small(url, tmp, opts);
        if dl.is_err() {
            cleanup(tmp);
            return dl;
        }
        let rm = pp.remux(tmp, out_path, opts);
        cleanup(tmp);
        return rm;
    }
    return dlhttp.download_small(url, out_path, opts);
}

// ---------------------------------------------------------------------------
// orchestration
// ---------------------------------------------------------------------------

/// Download `url` end-to-end. Returns ok(map):
///   "path"  final file on disk
///   "info"  the InfoDict used
///   "log"   list of progress lines (always filled; CLI decides printing)
public fn download(url: string, opts: map) {
    let log = list();
    // Resolve ffmpeg up front (soft: audio-only and plain downloads do not
    // need it, so a failure here must not abort the run).
    ff_loc.ensure_ffmpeg();

    // 1. extract
    let ex = reg.match_and_extract(url, opts);
    if ex.is_err() {
        return ex;
    }
    let infos = ex.unwrap();
    if infos == null or len(infos) == 0 {
        return err("no media found for: " + url);
    }
    let info = infos[0];
    let title = "";
    if info.has("title") and info["title"] != null {
        title = string(info["title"]);
    }
    let extractor = "generic";
    if info.has("extractor") and info["extractor"] != null {
        let e = string(info["extractor"]).trim();
        if len(e) > 0 {
            extractor = e;
        }
    }
    log.push("[" + extractor + "] " + title + ":");

    let formats = list();
    if info.has("formats") and info["formats"] != null {
        formats = info["formats"];
    }
    if formats == null or len(formats) == 0 {
        return err("no downloadable formats found for: " + url);
    }
    log.push("[info] " + string(len(formats)) + " formats available");

    // 2. select
    let expr = s_opt(opts, "format", "b");
    let sel = fsel.select_format(formats, expr);
    if sel.is_err() {
        return sel;
    }
    let picked = sel.unwrap();
    let merge = bool(picked["merge"]);

    // 3. output path via template
    let tmpl = s_opt(opts, "output", "");
    let merge_ext = s_opt(opts, "merge_format", "");
    let audio_only = b_opt(opts, "audio_only", false);
    let audio_fmt = s_opt(opts, "audio_format", "mp3");

    let vfmt = map();
    let afmt = map();
    if merge {
        vfmt = picked["video"];
        afmt = picked["audio"];
    } else {
        vfmt = picked["format"];
        afmt = picked["format"];
    }

    // The final extension: -x wins, then --merge-output-format, then the
    // chosen format's own ext (resolved by outtmpl when override is "").
    let final_ext_override = "";
    if audio_only {
        final_ext_override = audio_fmt;
    } else if len(merge_ext) > 0 {
        final_ext_override = merge_ext;
    }
    // outtmpl resolves %(ext)s / %(format_id)s from the *selection* map
    // ({"merge":false,"format":F} or {"merge":true,"video":V,"audio":A}),
    // so pass the whole selection, not just the chosen format.
    let rendered = ot.render(tmpl, info, picked, final_ext_override);
    if rendered.is_err() {
        return rendered;
    }
    let out_path = string(rendered.unwrap());
    log.push("[download] Destination: " + out_path);
    if len(ext_of(out_path)) == 0 {
        return err("output template produced no file extension: " + out_path);
    }
    let mk = ensure_out_dir(out_path);
    if mk.is_err() {
        return mk;
    }

    // 4-6. fetch (+ merge / audio post-processing)
    if merge {
        let vtmp = temp_path(url, "video", ext_for_format(vfmt));
        let atmp = temp_path(url, "audio", ext_for_format(afmt));
        cleanup(vtmp);
        cleanup(atmp);

        let rv = fetch_format(vfmt, vtmp, opts);
        if rv.is_err() {
            cleanup(vtmp);
            cleanup(atmp);
            return err("video download failed: " + string(rv.unwrap_err()));
        }
        log.push("[download] video track fetched");

        let ra = fetch_format(afmt, atmp, opts);
        if ra.is_err() {
            cleanup(vtmp);
            cleanup(atmp);
            return err("audio download failed: " + string(ra.unwrap_err()));
        }
        log.push("[download] audio track fetched");

        if audio_only {
            // mux into an intermediate container, then pull the audio out
            let mtmp = temp_path(url, "merged", merge_container_ext(merge_ext, vfmt));
            cleanup(mtmp);
            let rm = pp.mux(vtmp, atmp, mtmp, opts);
            cleanup(vtmp);
            cleanup(atmp);
            if rm.is_err() {
                cleanup(mtmp);
                return rm;
            }
            log.push("[ffmpeg] Extracting audio (" + audio_fmt + ")...");
            let rx = pp.extract_audio(mtmp, out_path, audio_fmt);
            cleanup(mtmp);
            if rx.is_err() {
                return rx;
            }
        } else {
            log.push("[ffmpeg] Muxing video+audio...");
            let rm = pp.mux(vtmp, atmp, out_path, opts);
            cleanup(vtmp);
            cleanup(atmp);
            if rm.is_err() {
                return rm;
            }
        }
    } else {
        // single format: fetch into place, or via a temp when the source
        // must be reprocessed (audio extraction / container change) —
        // never fetch straight to out_path in those cases, because the
        // post-processor cannot transcode a file onto itself
        let fetch_target = out_path;
        let need_remux = false;
        if audio_only {
            fetch_target = temp_path(url, "src", ext_for_format(vfmt));
            cleanup(fetch_target);
        } else if len(merge_ext) > 0 and merge_ext != ext_for_format(vfmt) {
            fetch_target = temp_path(url, "single", ext_for_format(vfmt));
            cleanup(fetch_target);
            need_remux = true;
        }

        let rf = fetch_format(vfmt, fetch_target, opts);
        if rf.is_err() {
            cleanup(fetch_target);
            return rf;
        }

        if audio_only {
            log.push("[ffmpeg] Extracting audio (" + audio_fmt + ")...");
            let rx = ok(true);
            if ext_of(fetch_target) == audio_fmt.lower().trim() {
                // already the target format: stream-copy into place
                rx = pp.remux(fetch_target, out_path, opts);
            } else {
                rx = pp.extract_audio(fetch_target, out_path, audio_fmt);
            }
            cleanup(fetch_target);
            if rx.is_err() {
                return rx;
            }
        } else if need_remux {
            log.push("[ffmpeg] Remuxing to " + merge_ext + "...");
            let rr = pp.remux(fetch_target, out_path, opts);
            cleanup(fetch_target);
            if rr.is_err() {
                return rr;
            }
        }
    }

    let sz = file_size(out_path);
    if sz.is_ok() {
        log.push("[download] " + out_path + " written (" + fsel.human_size(int(sz.unwrap())) + ")");
    }
    return ok(map("path", out_path, "info", info, "log", log));
}
