// dl_hls.mt — native HLS downloader (m3u8) for grabit.
//
// Architecture note: Spid3r has no append IO (only whole-file
// read_bytes/write_bytes) and bytes cannot be concatenated, so TS segments
// are NEVER binary-joined in memory. Instead segments download to a temp
// directory and ffmpeg's concat demuxer joins them from an ffconcat list
// file. fMP4 playlists (EXT-X-MAP) and byterange playlists go straight to
// ffmpeg, which reads the manifest URL itself.
//
// Public surface (grabit v0.1.0):
//   url_join(base, rel)                    -> string
//   parse_m3u8(text, base_url)             -> Result(map)      [pure]
//   parse_master_url(url, opts)            -> Result(list of Format)
//   fetch_hls(manifest_url, out_path, opts)-> Result(map{"path","segments","duration"})
//
// AES-128 / SAMPLE-AES streams are detected and rejected with an
// actionable error; decryption arrives in grabit v0.2.0.

import "netstack/lib" as ns;
import "ffmpeg/lib" as ff;
import "dl_http" as dhttp;
import "dl_ffmpeg" as dff;

// ---------------------------------------------------------------------------
// URL joining (no regex, no netstack dependency — pure string surgery)
// ---------------------------------------------------------------------------

fn is_digit(ch: string) -> bool {
    return "0123456789".contains(ch);
}

/// Collapse "." and ".." segments in an absolute URL path.
fn collapse_dots(path: string) -> string {
    let parts = path.split("/");
    let stack = list();
    let i = 0;
    while i < len(parts) {
        let p = string(parts[i]);
        if p == "." {
            // skip
        } elif p == ".." {
            if len(stack) > 0 {
                let last = stack[len(stack) - 1];
                if last != "" and last != ".." {
                    stack.pop();
                }
                // last == "" marks the leading "/" (never popped);
                // ".." above the root is dropped (RFC 3986).
            }
        } else {
            stack.push(p);
        }
        i += 1;
    }
    let out = "";
    let j = 0;
    while j < len(stack) {
        if j > 0 {
            out = out + "/";
        }
        out = out + string(stack[j]);
        j += 1;
    }
    return out;
}

/// Strip query (?…) and fragment (#…) from a URL.
fn strip_query(u: string) -> string {
    let out = u;
    let q = out.index_of("?");
    if q >= 0 {
        out = out.slice(0, q);
    }
    let f = out.index_of("#");
    if f >= 0 {
        out = out.slice(0, f);
    }
    return out;
}

/// Resolve a (possibly relative) URI against a base URL.
///
/// Absolute http(s) URIs pass through; "//host/…" inherits the scheme;
/// "/path" joins the origin; everything else joins the base directory with
/// "." / ".." segments collapsed. Returns `rel` unchanged when the base is
/// not a usable http(s) URL.
public fn url_join(base: string, rel: string) -> string {
    let r = string(rel).trim();
    if len(r) == 0 {
        return string(base).trim();
    }
    if r.starts_with("http://") or r.starts_with("https://") {
        return r;
    }
    let b = strip_query(string(base).trim());
    if len(b) == 0 {
        return r;
    }
    let scheme_end = b.index_of("://");
    if scheme_end < 0 {
        return r;
    }
    let scheme = b.slice(0, scheme_end);
    let host_start = scheme_end + 3;
    let slash = dhttp.find_from(b, "/", host_start);
    let origin = b;
    if slash > host_start {
        origin = b.slice(0, slash);
    }
    if r.starts_with("//") {
        return scheme + ":" + r;
    }
    if r.starts_with("/") {
        return origin + collapse_dots(r);
    }
    // Relative: base directory + rel, dots collapsed.
    let dir = "";
    if slash > host_start {
        let path = b.slice(slash);
        let last = len(path) - 1;
        while last >= 0 and path.slice(last, last + 1) != "/" {
            last -= 1;
        }
        dir = path.slice(0, last + 1);
    }
    let tail = r;
    if tail.starts_with("./") {
        tail = tail.slice(2);
    }
    let joined = dir + tail;
    if not joined.starts_with("/") {
        joined = "/" + joined;
    }
    return origin + collapse_dots(joined);
}

// ---------------------------------------------------------------------------
// Attribute parsing (quoted values may contain commas)
// ---------------------------------------------------------------------------

fn split_attrs(text: string) -> map {
    let out = map();
    let t = string(text).trim();
    let n = len(t);
    let i = 0;
    while i < n {
        // attribute name up to '='
        let name = "";
        while i < n and t.slice(i, i + 1) != "=" {
            name = name + t.slice(i, i + 1);
            i += 1;
        }
        if i >= n {
            break;
        }
        i += 1; // past '='
        let val = "";
        if i < n and t.slice(i, i + 1) == "\"" {
            i += 1;
            while i < n and t.slice(i, i + 1) != "\"" {
                val = val + t.slice(i, i + 1);
                i += 1;
            }
            i += 1; // past closing quote
            // skip up to next ','
            while i < n and t.slice(i, i + 1) != "," {
                i += 1;
            }
        } else {
            while i < n and t.slice(i, i + 1) != "," {
                val = val + t.slice(i, i + 1);
                i += 1;
            }
        }
        out[name.trim().upper()] = val.trim();
        i += 1; // past ',' (or end)
    }
    return out;
}

fn attr_of(attrs: map, key: string) -> string {
    if attrs.has(key) {
        return string(attrs[key]);
    }
    return "";
}

fn to_int_safe(s: string) -> int {
    let t = string(s).trim();
    if len(t) == 0 {
        return 0;
    }
    try {
        return int(t);
    } catch (_e) {
        return 0;
    }
}

fn to_float_safe(s: string) -> float {
    let t = string(s).trim();
    if len(t) == 0 {
        return 0.0;
    }
    try {
        return float(t);
    } catch (_e) {
        return 0.0;
    }
}

/// True when a CODECS attribute suggests fMP4 media (HEVC/DV/AV1 in an
/// mp4 container); plain AVC/AAC TS keeps "ts".
fn codecs_suggest_fmp4(codecs: string) -> bool {
    let c = codecs.lower();
    return c.contains("hvc1") or c.contains("hev1") or c.contains("hvc")
        or c.contains("dvh1") or c.contains("dvhe") or c.contains("av01");
}

// ---------------------------------------------------------------------------
// Playlist parsing (pure)
// ---------------------------------------------------------------------------

/// Parse an m3u8 playlist. Pure: no network, URIs resolved against
/// `base_url`.
///
/// Payload:
///   is_master      bool
///   variants       list of {"url","bandwidth","width","height","codecs","name"}
///   segments       list of {"url","duration","byterange","title"}
///   map_uri        string ("" when absent) — EXT-X-MAP, resolved
///   map_byterange  string
///   targetduration float
///   encrypted      bool (METHOD != NONE seen: AES-128 / SAMPLE-AES)
///   version        int
public fn parse_m3u8(text: string, base_url: string) {
    let variants = list();
    let segments = list();
    let map_uri = "";
    let map_byterange = "";
    let targetduration = 0.0;
    let version = 0;
    let encrypted = false;
    let pending_stream = false;
    let pending_stream_attrs = map();
    let pending_duration = 0.0;
    let pending_title = "";
    let pending_byterange = "";

    let lines = string(text).split("\n");
    let li = 0;
    while li < len(lines) {
        let line = string(lines[li]).trim();
        li += 1;
        if len(line) == 0 {
            continue;
        }
        if not line.starts_with("#") {
            // URI line: closes either a STREAM-INF (variant) or an EXTINF
            // (segment).
            if pending_stream {
                let va = pending_stream_attrs;
                let width = 0;
                let height = 0;
                let res = attr_of(va, "RESOLUTION");
                let xpos = res.lower().index_of("x");
                if xpos > 0 {
                    width = to_int_safe(res.slice(0, xpos).trim());
                    height = to_int_safe(res.slice(xpos + 1).trim());
                }
                variants.push(map(
                    "url", url_join(base_url, line),
                    "bandwidth", to_int_safe(attr_of(va, "BANDWIDTH")),
                    "width", width,
                    "height", height,
                    "codecs", attr_of(va, "CODECS"),
                    "name", attr_of(va, "NAME")
                ));
                pending_stream = false;
                pending_stream_attrs = map();
            } else {
                segments.push(map(
                    "url", url_join(base_url, line),
                    "duration", pending_duration,
                    "byterange", pending_byterange,
                    "title", pending_title
                ));
                pending_duration = 0.0;
                pending_title = "";
                pending_byterange = "";
            }
            continue;
        }
        if line.starts_with("#EXTINF:") {
            let rest = line.slice(8);
            let comma = rest.index_of(",");
            if comma >= 0 {
                pending_duration = to_float_safe(rest.slice(0, comma).trim());
                pending_title = rest.slice(comma + 1).trim();
            } else {
                pending_duration = to_float_safe(rest.trim());
            }
            continue;
        }
        if line.starts_with("#EXT-X-BYTERANGE:") {
            pending_byterange = line.slice(17).trim();
            continue;
        }
        if line.starts_with("#EXT-X-MAP:") {
            let attrs = split_attrs(line.slice(11));
            map_uri = url_join(base_url, attr_of(attrs, "URI"));
            map_byterange = attr_of(attrs, "BYTERANGE");
            continue;
        }
        if line.starts_with("#EXT-X-KEY:") {
            let attrs = split_attrs(line.slice(11));
            let method = attr_of(attrs, "METHOD").upper();
            if len(method) > 0 and method != "NONE" {
                encrypted = true;
            }
            continue;
        }
        if line.starts_with("#EXT-X-STREAM-INF:") {
            pending_stream = true;
            pending_stream_attrs = split_attrs(line.slice(18));
            continue;
        }
        if line.starts_with("#EXT-X-TARGETDURATION:") {
            targetduration = to_float_safe(line.slice(22).trim());
            continue;
        }
        if line.starts_with("#EXT-X-VERSION:") {
            version = to_int_safe(line.slice(15).trim());
            continue;
        }
        // other #EXT tags and comments: ignored
    }
    return ok(map(
        "is_master", len(variants) > 0,
        "variants", variants,
        "segments", segments,
        "map_uri", map_uri,
        "map_byterange", map_byterange,
        "targetduration", targetduration,
        "encrypted", encrypted,
        "version", version
    ));
}

// ---------------------------------------------------------------------------
// Format construction
// ---------------------------------------------------------------------------

fn variant_format(v: map, master_url: string, index: int) -> map {
    let codecs = string(v["codecs"]);
    let vcodec = "";
    let acodec = "";
    if len(codecs) > 0 {
        let parts = codecs.split(",");
        if len(parts) > 0 {
            vcodec = string(parts[0]).trim();
        }
        if len(parts) > 1 {
            acodec = string(parts[1]).trim();
        }
    }
    let ext = "ts";
    if codecs_suggest_fmp4(codecs) {
        ext = "mp4";
    }
    return map(
        "protocol", "hls",
        "id", "hls-" + string(index),
        "url", string(v["url"]),
        "manifest_url", master_url,
        "ext", ext,
        "width", int(v["width"]),
        "height", int(v["height"]),
        "tbr", int(int(v["bandwidth"]) / 1000),
        "bandwidth", int(v["bandwidth"]),
        "vcodec", vcodec,
        "acodec", acodec,
        "format_note", string(v["name"])
    );
}

// ---------------------------------------------------------------------------
// Network fetch helpers
// ---------------------------------------------------------------------------

fn fetch_text(url: string, opts: map) {
    let r = ns.request("GET", url, dhttp.opt_headers(opts), null, dhttp.net_opts(opts));
    if r.is_err() {
        return err("Failed to fetch " + url + ": " + string(r.unwrap_err()));
    }
    let resp = r.unwrap();
    if not ns.ok_status(resp) {
        return err("HTTP " + string(int(resp["status"])) + " while fetching " + url);
    }
    return ok(string(resp["body"]));
}

fn opt_int(opts, key: string, dflt: int) -> int {
    if opts != null and opts.has(key) and opts[key] != null {
        let n = 0;
        try {
            n = int(opts[key]);
        } catch (_e) {
            return dflt;
        }
        return n;
    }
    return dflt;
}

fn is_quiet(opts: map) -> bool {
    if opts != null and opts.has("quiet") and opts["quiet"] != null {
        return bool(opts["quiet"]);
    }
    return true;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Fetch a master (or media) m3u8 and return Formats.
///
/// Master: one Format per variant (protocol "hls", manifest_url set).
/// Media playlist: a single Format for the whole stream.
public fn parse_master_url(url: string, opts: map) {
    let t = fetch_text(url, opts);
    if t.is_err() {
        return t;
    }
    let p = parse_m3u8(t.unwrap(), url);
    if p.is_err() {
        return p;
    }
    let m = p.unwrap();
    let formats = list();
    if bool(m["is_master"]) {
        let vs = m["variants"];
        let i = 0;
        while i < len(vs) {
            formats.push(variant_format(vs[i], url, i));
            i += 1;
        }
    } else {
        let segs = m["segments"];
        let total = 0.0;
        let i = 0;
        while i < len(segs) {
            total = total + float(segs[i]["duration"]);
            i += 1;
        }
        let ext = "ts";
        if len(string(m["map_uri"])) > 0 {
            ext = "mp4";
        }
        formats.push(map(
            "protocol", "hls",
            "id", "hls-0",
            "url", url,
            "manifest_url", url,
            "ext", ext,
            "width", 0,
            "height", 0,
            "tbr", 0,
            "bandwidth", 0,
            "vcodec", "",
            "acodec", "",
            "format_note", "",
            "duration", total
        ));
    }
    return ok(formats);
}

// Segment download engine ---------------------------------------------------

/// Download one segment with retries. Returns {"index","ok","error"}.
fn dl_seg(seg: map, nopts: map, hdrs: map, tries: int) -> map {
    let last = "";
    let a = 0;
    while a < tries {
        let r = ns.download(string(seg["url"]), string(seg["path"]), hdrs, nopts);
        if r.is_ok() {
            return map("index", int(seg["index"]), "ok", true, "error", "");
        }
        last = string(r.unwrap_err());
        a += 1;
        if a < tries {
            sleep_ms(500);
        }
    }
    return map("index", int(seg["index"]), "ok", false, "error", last);
}

/// Worker body: download a chunk of segments sequentially with politeness
/// delays; returns the list of failed segment records.
fn seg_worker(chunk: list, nopts: map, hdrs: map, tries: int, delay_ms: int, quiet: bool) -> list {
    let failed = list();
    let i = 0;
    while i < len(chunk) {
        let seg = chunk[i];
        let res = dl_seg(seg, nopts, hdrs, tries);
        if not bool(res["ok"]) {
            failed.push(res);
        } elif not quiet {
            println("  [grabit] segment " + string(int(seg["index"]) + 1) + " done");
        }
        if i < len(chunk) - 1 and delay_ms > 0 {
            sleep_ms(delay_ms);
        }
        i += 1;
    }
    return failed;
}

/// Spawn one worker closure per call — parameters are captured per call,
/// which avoids the shared-loop-variable capture trap.
fn start_seg_worker(chunk: list, nopts: map, hdrs: map, tries: int, delay_ms: int, quiet: bool) {
    return spawn(fn() {
        return seg_worker(chunk, nopts, hdrs, tries, delay_ms, quiet);
    });
}

fn temp_root() -> string {
    let names = list("TEMP", "TMP", "TMPDIR");
    let i = 0;
    while i < len(names) {
        let v = env(string(names[i]));
        if v.is_some() {
            let p = string(v.unwrap()).trim();
            if len(p) > 0 {
                return p;
            }
        }
        i += 1;
    }
    return "/tmp";
}

fn write_text_file(path: string, text: string) {
    let fo = file_open(path, "w");
    if fo.is_err() {
        return err("Cannot open " + path + " for writing: " + string(fo.unwrap_err()));
    }
    let fd = fo.unwrap();
    let w = file_write(fd, text);
    file_close(fd);
    if w.is_err() {
        return err("Cannot write " + path + ": " + string(w.unwrap_err()));
    }
    return ok(true);
}

fn cleanup_files(paths: list) {
    let i = 0;
    while i < len(paths) {
        let p = string(paths[i]);
        if file_exists(p) {
            try {
                file_delete(p);
            } catch (_e) {
                // best effort
            }
        }
        i += 1;
    }
}

/// Fetch and join an HLS media playlist into `out_path`.
///
/// Strategy: fMP4 (EXT-X-MAP) and byterange playlists go to ffmpeg, which
/// reads the playlist URL itself; plain TS playlists download segments
/// (spawn workers, opts["concurrency"] default 4) and are joined by the
/// ffmpeg concat demuxer; a failing concat falls back to ffmpeg direct
/// mode on the playlist URL. Payload: path, segments, duration, size, engine.
public fn fetch_hls(manifest_url: string, out_path: string, opts: map) {
    // 1. Follow master -> variant (max bandwidth), max 3 playlist hops.
    let current = manifest_url;
    let playlist = null;
    let hops = 0;
    while hops < 3 {
        let t = fetch_text(current, opts);
        if t.is_err() {
            return t;
        }
        let p = parse_m3u8(t.unwrap(), current);
        if p.is_err() {
            return p;
        }
        let m = p.unwrap();
        if not bool(m["is_master"]) {
            playlist = m;
            break;
        }
        let vs = m["variants"];
        if len(vs) == 0 {
            return err("Master playlist has no variants: " + manifest_url);
        }
        let best = vs[0];
        let i = 1;
        while i < len(vs) {
            if int(vs[i]["bandwidth"]) > int(best["bandwidth"]) {
                best = vs[i];
            }
            i += 1;
        }
        current = string(best["url"]);
        hops += 1;
    }
    if playlist == null {
        return err("Exceeded 3 playlist hops without reaching a media playlist: " + manifest_url);
    }

    // 2. Encryption is v0.2.0 territory — reject with an actionable error.
    if bool(playlist["encrypted"]) {
        return err("HLS stream is encrypted (AES-128/SAMPLE-AES); decryption support arrives in grabit v0.2.0 — meanwhile use a stream whose EXT-X-KEY METHOD is NONE");
    }

    // 3. Segment list (optionally capped for testing).
    let segs = playlist["segments"];
    let cap = opt_int(opts, "max_segments", 0);
    if cap > 0 and cap < len(segs) {
        let capped = list();
        let ci = 0;
        while ci < cap {
            capped.push(segs[ci]);
            ci += 1;
        }
        segs = capped;
    }
    if len(segs) == 0 {
        return err("Media playlist has no segments: " + current);
    }

    // Total duration of what we are actually downloading.
    let total_dur = 0.0;
    let si = 0;
    while si < len(segs) {
        total_dur = total_dur + float(segs[si]["duration"]);
        si += 1;
    }

    // fMP4 or byterange -> ffmpeg reads the playlist itself.
    let needs_ffmpeg_direct = len(string(playlist["map_uri"])) > 0;
    if not needs_ffmpeg_direct {
        let bi = 0;
        while bi < len(segs) {
            if len(string(segs[bi]["byterange"])) > 0 {
                needs_ffmpeg_direct = true;
                bi = len(segs);
            }
            bi += 1;
        }
    }

    let quiet = is_quiet(opts);
    let hdrs = dhttp.opt_headers(opts);
    let nopts = dhttp.net_opts(opts);

    if needs_ffmpeg_direct {
        let r = ffmpeg_direct_fetch(current, out_path, opts);
        if r.is_ok() {
            let m = r.unwrap();
            m.set("segments", len(segs));
            m.set("duration", total_dur);
            return ok(m);
        }
        return r;
    }

    // 4. Native TS path: download segments to temp files, ffconcat, mux.
    let tok = "";
    let hx = ns.sha256_hex(manifest_url);
    if len(hx) >= 12 {
        tok = hx.slice(0, 12);
    } else {
        tok = string(now_ms());
    }
    let dir = temp_root() + "/grabit-" + tok;
    let made = dir_create(dir);
    if made.is_err() {
        return err("Cannot create temp directory " + dir + ": " + string(made.unwrap_err()));
    }

    let seg_paths = list();
    let seg_maps = list();
    si = 0;
    while si < len(segs) {
        let sp = dir + "/seg" + string(si) + ".ts";
        seg_paths.push(sp);
        seg_maps.push(map(
            "index", si,
            "url", string(segs[si]["url"]),
            "path", sp
        ));
        si += 1;
    }

    let tries = opt_int(opts, "segment_retries", 3);
    if tries < 1 {
        tries = 1;
    }
    let delay_ms = opt_int(opts, "segment_delay_ms", 500);

    let concurrency = opt_int(opts, "concurrency", 4);
    if concurrency < 1 {
        concurrency = 1;
    }
    if concurrency > 8 {
        concurrency = 8;
    }
    let failed = list();
    if concurrency == 1 or len(seg_maps) < 2 {
        failed = seg_worker(seg_maps, nopts, hdrs, tries, delay_ms, quiet);
    } else {
        let chunks = list();
        let w = 0;
        while w < concurrency {
            chunks.push(list());
            w += 1;
        }
        si = 0;
        while si < len(seg_maps) {
            chunks[si % concurrency].push(seg_maps[si]);
            si += 1;
        }
        let handles = list();
        w = 0;
        while w < concurrency {
            if len(chunks[w]) > 0 {
                handles.push(start_seg_worker(chunks[w], nopts, hdrs, tries, delay_ms, quiet));
            }
            w += 1;
        }
        w = 0;
        while w < len(handles) {
            let f = handles[w].join();
            let fi = 0;
            while fi < len(f) {
                failed.push(f[fi]);
                fi += 1;
            }
            w += 1;
        }
    }
    if len(failed) > 0 {
        let first = failed[0];
        return err("Failed to download " + string(len(failed)) + " HLS segment(s) after " + string(tries) + " attempt(s); first failure at segment " + string(int(first["index"]) + 1) + ": " + string(first["error"]));
    }

    // 5. ffconcat list + ffmpeg concat demuxer (-c copy).
    let list_path = dir + "/concat.ffconcat";
    let list_text = "ffconcat version 1.0" + chr(10);
    si = 0;
    while si < len(seg_paths) {
        list_text = list_text + "file '" + string(seg_paths[si]).replace("\\", "/") + "'" + chr(10);
        si += 1;
    }
    let wl = write_text_file(list_path, list_text);
    if wl.is_err() {
        cleanup_files(seg_paths);
        return wl;
    }

    let argv = list("-f", "concat", "-safe", "0", "-i", list_path, "-c", "copy");
    let ext = path_ext(out_path).lower();
    if ext == "mp4" or ext == "m4v" or ext == "m4a" or ext == "mov" {
        argv.push("-bsf:a");
        argv.push("aac_adtstoasc");
    }
    argv.push(out_path);
    let run = ff.run(argv, map("loglevel", "error"));
    let concat_ok = false;
    let concat_err = "";
    if run.is_ok() {
        let r = run.unwrap();
        if bool(r["ok"]) {
            let fs = file_size(out_path);
            if fs.is_ok() and int(fs.unwrap()) > 0 {
                concat_ok = true;
            }
        }
        if not concat_ok {
            concat_err = dff.tail_err(string(r["stderr"]));
        }
    } else {
        concat_err = string(run.unwrap_err());
    }

    if not concat_ok {
        // 6. Fallback: let ffmpeg read the playlist URL itself.
        let fb = ffmpeg_direct_fetch(current, out_path, opts);
        cleanup_files(seg_paths);
        try {
            file_delete(list_path);
        } catch (_e) {
            // best effort
        }
        if fb.is_ok() {
            let m = fb.unwrap();
            m.set("segments", len(segs));
            m.set("duration", total_dur);
            return ok(m);
        }
        let fb_err = "unknown";
        if fb.is_err() {
            fb_err = string(fb.unwrap_err());
        }
        return err("HLS concat mux failed (" + concat_err + "); ffmpeg direct fallback failed too (" + fb_err + ")");
    }

    let size = 0;
    let fs = file_size(out_path);
    if fs.is_ok() {
        size = int(fs.unwrap());
    }
    cleanup_files(seg_paths);
    try {
        file_delete(list_path);
    } catch (_e) {
        // best effort
    }
    return ok(map(
        "path", out_path,
        "segments", len(seg_paths),
        "duration", total_dur,
        "size", size,
        "engine", "native-concat"
    ));
}

/// ffmpeg direct mode: ffmpeg downloads the playlist (and its segments)
/// itself. Used for fMP4 (EXT-X-MAP) playlists and as the concat fallback.
/// opts["max_duration"] (seconds) caps the recording length for testing.
fn ffmpeg_direct_fetch(playlist_url: string, out_path: string, opts: map) {
    let argv = dff.input_args(opts);
    argv.push("-i");
    argv.push(playlist_url);
    argv.push("-c");
    argv.push("copy");
    let max_dur = 0;
    if opts != null and opts.has("max_duration") and opts["max_duration"] != null {
        try {
            max_dur = int(opts["max_duration"]);
        } catch (_e) {
            max_dur = 0;
        }
    }
    if max_dur > 0 {
        argv.push("-t");
        argv.push(string(max_dur));
    }
    argv.push(out_path);
    let run = ff.run(argv, map("loglevel", "error"));
    if run.is_err() {
        return err("ffmpeg failed to start: " + string(run.unwrap_err()));
    }
    let r = run.unwrap();
    if not bool(r["ok"]) {
        return err("ffmpeg HLS download failed for " + playlist_url + ": " + dff.tail_err(string(r["stderr"])));
    }
    let fs = file_size(out_path);
    if fs.is_err() or int(fs.unwrap()) == 0 {
        return err("ffmpeg reported success but produced no output for " + playlist_url + ": " + dff.tail_err(string(r["stderr"])));
    }
    return ok(map(
        "path", out_path,
        "size", int(fs.unwrap()),
        "engine", "ffmpeg"
    ));
}
