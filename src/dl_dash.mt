// dl_dash.mt — DASH (mpd) downloader for grabit.
//
// v0.1.0 scope: static MPDs with SegmentTemplate ($RepresentationID$/
// $Bandwidth$/$Number$/$Time$, $$ escapes, %0Nd padding) and SegmentList
// (Initialization + SegmentURL). SegmentBase (@indexRange) and
// SegmentTimeline are skipped with a note.
//
// Fetch strategy: ffmpeg reads the MPD URL directly first (dashdec); the
// native fallback expands templates, downloads init + segments to temp
// files and joins them with ffmpeg (concat demuxer for TS segments, concat
// protocol for fMP4 init+fragment sequences).
//
// Public surface (grabit v0.1.0):
//   expand_template(tmpl, rep_id, bandwidth, number, time) -> string
//   parse_mpd(text, base_url)                -> Result(map)   [pure]
//   parse_mpd_formats(url, opts)             -> Result(list of Format)
//   fetch_dash(manifest_url, out_path, opts) -> Result(map{"path","segments","duration"})

import "netstack/lib" as ns;
import "ffmpeg/lib" as ff;
import "dl_http" as dhttp;
import "dl_hls" as hls;
import "dl_ffmpeg" as dff;

// ---------------------------------------------------------------------------
// String/XML helpers
// ---------------------------------------------------------------------------

fn is_digit(ch: string) -> bool {
    return "0123456789".contains(ch);
}

fn is_alpha(ch: string) -> bool {
    return (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z");
}

fn is_name_char(ch: string) -> bool {
    return is_alpha(ch) or is_digit(ch) or ch == "_"
        or ch == "-" or ch == "." or ch == ":";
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

fn attr_of(attrs: map, key: string) -> string {
    if attrs.has(key) {
        return string(attrs[key]);
    }
    return "";
}

/// Remove <!-- … --> comments.
fn strip_comments(text: string) -> string {
    let out = text;
    while true {
        let s = dhttp.find_from(out, "<!--", 0);
        if s < 0 {
            break;
        }
        let e = dhttp.find_from(out, "-->", s);
        if e < 0 {
            out = out.slice(0, s);
            break;
        }
        out = out.slice(0, s) + out.slice(e + 3);
    }
    return out;
}

/// Find the next "<name" open tag whose name is exactly `name`
/// (not a longer identifier like <RepresentationIndex).
fn find_open(text: string, name: string, from: int) -> int {
    let needle = "<" + name;
    let pos = from;
    while pos >= 0 and pos < len(text) {
        let hit = dhttp.find_from(text, needle, pos);
        if hit < 0 {
            return -1;
        }
        let after = hit + len(needle);
        if after >= len(text) {
            return -1;
        }
        let ch = text.slice(after, after + 1);
        if ch == ">" or ch == " " or ch == "/" or ch == "\t"
            or ch == "\r" or ch == "\n" {
            return hit;
        }
        pos = after;
    }
    return -1;
}

/// Parse NAME="value" / NAME=value / NAME='value' attributes out of an
/// open tag ("<Rep bandwidth='…' …>"). Keys are upper-cased.
fn parse_xml_attrs(t: string) -> map {
    let out = map();
    let n = len(t);
    let i = 0;
    while i < n {
        let ch = t.slice(i, i + 1);
        if not is_alpha(ch) {
            i += 1;
            continue;
        }
        let name = "";
        while i < n and is_name_char(t.slice(i, i + 1)) {
            name = name + t.slice(i, i + 1);
            i += 1;
        }
        while i < n and t.slice(i, i + 1) == " " {
            i += 1;
        }
        if i >= n or t.slice(i, i + 1) != "=" {
            continue;
        }
        i += 1;
        while i < n and t.slice(i, i + 1) == " " {
            i += 1;
        }
        let val = "";
        if i < n and (t.slice(i, i + 1) == "\"" or t.slice(i, i + 1) == "'") {
            let q = t.slice(i, i + 1);
            i += 1;
            while i < n and t.slice(i, i + 1) != q {
                val = val + t.slice(i, i + 1);
                i += 1;
            }
            i += 1;
        } else {
            while i < n {
                let c = t.slice(i, i + 1);
                if c == " " or c == ">" or c == "/" {
                    break;
                }
                val = val + c;
                i += 1;
            }
        }
        out[name.trim().upper()] = val.trim();
    }
    return out;
}

/// Locate the next <name …>…</name> (or <name …/>) block.
/// Returns map("attrs", map, "inner", string, "next", int) or null.
fn tag_block(text: string, name: string, from: int) {
    let s = find_open(text, name, from);
    if s < 0 {
        return null;
    }
    // End of the open tag: scan for '>' respecting quoted attribute values.
    let i = s + 1;
    let in_quote = false;
    while i < len(text) {
        let ch = text.slice(i, i + 1);
        if ch == "\"" or ch == "'" {
            in_quote = not in_quote;
        } elif ch == ">" and not in_quote {
            break;
        }
        i += 1;
    }
    if i >= len(text) {
        return null;
    }
    let open_tag = text.slice(s, i);
    let attrs = parse_xml_attrs(open_tag);
    let close = "</" + name + ">";
    if open_tag.ends_with("/") {
        return map(
            "attrs", attrs,
            "inner", "",
            "next", i + 1
        );
    }
    let ce = dhttp.find_from(text, close, i);
    if ce < 0 {
        return null;
    }
    return map(
        "attrs", attrs,
        "inner", text.slice(i + 1, ce),
        "next", ce + len(close)
    );
}

/// Inner text of the first <BaseURL> under `inner` ("" when absent).
fn first_base_url(inner: string) -> string {
    let b = tag_block(inner, "BaseURL", 0);
    if b == null {
        return "";
    }
    return string(b["inner"]).trim();
}

/// Resolve a manifest URI: empty stays empty; otherwise URL-join.
fn resolve_base(base: string, rel: string) -> string {
    let r = string(rel).trim();
    if len(r) == 0 {
        return "";
    }
    return hls.url_join(base, r);
}

/// Parse an ISO-8601 duration (P…T…H…M…S) into seconds.
fn read_dur_component(text: string, unit: string) -> float {
    let u = text.index_of(unit);
    if u < 0 {
        return 0.0;
    }
    let start = u;
    while start > 0 {
        let ch = text.slice(start - 1, start);
        if is_digit(ch) or ch == "." {
            start -= 1;
        } else {
            break;
        }
    }
    return to_float_safe(text.slice(start, u));
}

fn parse_iso_duration(s: string) -> float {
    let t = string(s).trim();
    if len(t) == 0 or t.slice(0, 1) != "P" {
        return 0.0;
    }
    t = t.slice(1);
    let ti = t.index_of("T");
    let date_part = t;
    let time_part = "";
    if ti >= 0 {
        date_part = t.slice(0, ti);
        time_part = t.slice(ti + 1);
    }
    let days = read_dur_component(date_part, "D");
    let hours = read_dur_component(time_part, "H");
    let mins = read_dur_component(time_part, "M");
    let secs = read_dur_component(time_part, "S");
    return days * 86400.0 + hours * 3600.0 + mins * 60.0 + secs;
}

// ---------------------------------------------------------------------------
// Template expansion (public, tested)
// ---------------------------------------------------------------------------

/// Expand a DASH $…$ URL template.
///
/// Handles $RepresentationID$, $Bandwidth$, $Number$, $Time$, the $$ escape
/// and %0Nd width forms ($Number%05d$). Unknown identifiers pass through.
public fn expand_template(tmpl: string, rep_id: string, bandwidth: int, number: int, time: int) -> string {
    let t = string(tmpl);
    let out = "";
    let i = 0;
    let n = len(t);
    while i < n {
        let ch = t.slice(i, i + 1);
        if ch != "$" {
            out = out + ch;
            i += 1;
            continue;
        }
        let j = dhttp.find_from(t, "$", i + 1);
        if j < 0 {
            out = out + t.slice(i);
            break;
        }
        let token = t.slice(i + 1, j);
        if len(token) == 0 {
            // $$ — escaped dollar sign
            out = out + "$";
            i = j + 1;
            continue;
        }
        let name = token;
        let width = 0;
        let pc = token.index_of("%");
        if pc > 0 {
            name = token.slice(0, pc);
            let spec = token.slice(pc + 1);
            let digits = "";
            let si = 0;
            while si < len(spec) {
                let sc = spec.slice(si, si + 1);
                if is_digit(sc) {
                    digits = digits + sc;
                }
                si += 1;
            }
            width = to_int_safe(digits);
        }
        if name == "RepresentationID" {
            out = out + rep_id;
        } elif name == "Bandwidth" {
            out = out + string(bandwidth).pad_left(width, "0");
        } elif name == "Number" {
            out = out + string(number).pad_left(width, "0");
        } elif name == "Time" {
            out = out + string(time).pad_left(width, "0");
        } else {
            out = out + "$" + token + "$";
        }
        i = j + 1;
    }
    return out;
}

// ---------------------------------------------------------------------------
// MPD parsing (pure)
// ---------------------------------------------------------------------------

fn codec_is_audio(codecs: string) -> bool {
    let c = codecs.lower();
    return c.contains("mp4a") or c.contains("ac-3") or c.contains("ec-3")
        or c.contains("opus") or c.contains("flac") or c.contains("aac");
}

fn codec_is_video(codecs: string) -> bool {
    let c = codecs.lower();
    return c.contains("avc") or c.contains("hvc") or c.contains("hev")
        or c.contains("dvh") or c.contains("dvhe") or c.contains("av01")
        or c.contains("vp09") or c.contains("vp9") or c.contains("vp8");
}

fn make_rep(id: string, url_template: string, init_template: string, bandwidth: int,
            width: int, height: int, codecs: string, segment_count: int,
            duration_per_seg: float, timescale: int, start_number: int,
            segment_urls: list) -> map {
    return map(
        "id", id,
        "url_template", url_template,
        "init_template", init_template,
        "bandwidth", bandwidth,
        "width", width,
        "height", height,
        "codecs", codecs,
        "segment_count", segment_count,
        "duration_per_seg", duration_per_seg,
        "timescale", timescale,
        "start_number", start_number,
        "segment_urls", segment_urls
    );
}

/// Parse an MPD manifest. Pure: no network, URIs resolved against
/// `base_url`.
///
/// Payload: duration, video_reps, audio_reps (both lists of
/// make_rep-shaped maps), is_static, base_url, notes (skips worth
/// reporting — SegmentBase/SegmentTimeline representations and the like).
public fn parse_mpd(text: string, base_url: string) {
    let clean = strip_comments(string(text));
    let notes = list();
    let video_reps = list();
    let audio_reps = list();

    let mpd = tag_block(clean, "MPD", 0);
    if mpd == null {
        return err("No <MPD> root element found");
    }
    let mpd_attrs = mpd["attrs"];
    let is_static = attr_of(mpd_attrs, "TYPE").upper() != "DYNAMIC";
    let total_dur = parse_iso_duration(attr_of(mpd_attrs, "MEDIAPRESENTATIONDURATION"));

    // MPD-level <BaseURL> (searched only before the first <Period).
    let mpd_inner = string(mpd["inner"]);
    let first_period = dhttp.find_from(mpd_inner, "<Period", 0);
    let mpd_zone = mpd_inner;
    if first_period > 0 {
        mpd_zone = mpd_inner.slice(0, first_period);
    }
    let mpd_base_src = first_base_url(mpd_zone);
    let mpd_base = base_url;
    if len(mpd_base_src) > 0 {
        mpd_base = hls.url_join(base_url, mpd_base_src);
    }

    let pos = 0;
    while true {
        let per = tag_block(clean, "Period", pos);
        if per == null {
            break;
        }
        pos = int(per["next"]);
        let per_attrs = per["attrs"];
        let per_inner = string(per["inner"]);

        let per_base = mpd_base;
        let per_base_src = first_base_url(per_inner);
        if len(per_base_src) > 0 {
            per_base = hls.url_join(mpd_base, per_base_src);
        }
        let pdur = parse_iso_duration(attr_of(per_attrs, "DURATION"));
        if pdur <= 0.0 {
            pdur = total_dur;
        }

        // Period-level SegmentTemplate (inherited by representations).
        // Searched only before the first <AdaptationSet> so one set's
        // template never leaks into another set's representations.
        let first_aset = dhttp.find_from(per_inner, "<AdaptationSet", 0);
        let period_zone = per_inner;
        if first_aset > 0 {
            period_zone = per_inner.slice(0, first_aset);
        }
        let period_tmpl = tag_block(period_zone, "SegmentTemplate", 0);

        let apos = 0;
        while true {
            let aset = tag_block(per_inner, "AdaptationSet", apos);
            if aset == null {
                break;
            }
            apos = int(aset["next"]);
            let aset_attrs = aset["attrs"];
            let aset_inner = string(aset["inner"]);

            let adapt_base = per_base;
            let adapt_base_src = first_base_url(aset_inner);
            if len(adapt_base_src) > 0 {
                adapt_base = hls.url_join(per_base, adapt_base_src);
            }
            let adapt_tmpl = tag_block(aset_inner, "SegmentTemplate", 0);

            let rpos = 0;
            while true {
                let rep = tag_block(aset_inner, "Representation", rpos);
                if rep == null {
                    break;
                }
                rpos = int(rep["next"]);
                let rep_attrs = rep["attrs"];
                let rep_inner = string(rep["inner"]);

                let rep_base = adapt_base;
                let rep_base_src = first_base_url(rep_inner);
                if len(rep_base_src) > 0 {
                    rep_base = hls.url_join(adapt_base, rep_base_src);
                }

                let mime = attr_of(rep_attrs, "MIMETYPE");
                if len(mime) == 0 {
                    mime = attr_of(aset_attrs, "MIMETYPE");
                }
                if len(mime) == 0 {
                    mime = attr_of(aset_attrs, "CONTENTTYPE");
                }
                let codecs = attr_of(rep_attrs, "CODECS");
                if len(codecs) == 0 {
                    codecs = attr_of(aset_attrs, "CODECS");
                }
                let width = to_int_safe(attr_of(rep_attrs, "WIDTH"));
                let height = to_int_safe(attr_of(rep_attrs, "HEIGHT"));
                if width == 0 {
                    width = to_int_safe(attr_of(aset_attrs, "WIDTH"));
                }
                if height == 0 {
                    height = to_int_safe(attr_of(aset_attrs, "HEIGHT"));
                }
                let bandwidth = to_int_safe(attr_of(rep_attrs, "BANDWIDTH"));
                let id = attr_of(rep_attrs, "ID");
                if len(id) == 0 {
                    id = "rep-" + string(len(video_reps) + len(audio_reps));
                }

                // Classification: explicit mime first, then codec sniff,
                // then geometry; anything unclassifiable is skipped.
                let is_audio = mime.lower().contains("audio")
                    or (len(codecs) > 0 and codec_is_audio(codecs))
                    or rep_attrs.has("AUDIOSAMPLINGRATE");
                let is_video = mime.lower().contains("video")
                    or (len(codecs) > 0 and codec_is_video(codecs))
                    or width > 0 or height > 0;
                if not is_audio and not is_video {
                    notes.push("Representation '" + id + "' skipped: not classifiable as audio or video");
                    continue;
                }
                let as_audio = is_audio and not mime.lower().contains("video");

                // Segment info: Representation template > AdaptationSet
                // template > Period template; else SegmentList; else skip.
                let tmpl = tag_block(rep_inner, "SegmentTemplate", 0);
                if tmpl == null {
                    tmpl = adapt_tmpl;
                }
                if tmpl == null {
                    tmpl = period_tmpl;
                }
                if tmpl != null {
                    let t_inner = string(tmpl["inner"]);
                    if dhttp.find_from(t_inner, "<SegmentTimeline", 0) >= 0 {
                        notes.push("Representation '" + id + "' skipped: SegmentTimeline templates are unsupported in grabit v0.1.0");
                        continue;
                    }
                    let t_attrs = tmpl["attrs"];
                    let media_t = attr_of(t_attrs, "MEDIA");
                    if len(media_t) == 0 {
                        notes.push("Representation '" + id + "' skipped: SegmentTemplate without a media attribute");
                        continue;
                    }
                    if media_t.contains("$Time") {
                        notes.push("Representation '" + id + "' skipped: $Time$ templates are unsupported in grabit v0.1.0");
                        continue;
                    }
                    let timescale = to_int_safe(attr_of(t_attrs, "TIMESCALE"));
                    if timescale <= 0 {
                        timescale = 1;
                    }
                    let start_number = to_int_safe(attr_of(t_attrs, "STARTNUMBER"));
                    if start_number <= 0 {
                        start_number = 1;
                    }
                    let seg_dur = to_int_safe(attr_of(t_attrs, "DURATION"));
                    let durs = 0.0;
                    if seg_dur > 0 {
                        durs = float(seg_dur) / float(timescale);
                    }
                    let count = 0;
                    if durs > 0.0 and pdur > 0.0 {
                        count = int(pdur / durs);
                        if float(count) * durs < pdur - 0.0001 {
                            count += 1;
                        }
                    }
                    let rep_entry = make_rep(
                        id,
                        resolve_base(rep_base, media_t),
                        resolve_base(rep_base, attr_of(t_attrs, "INITIALIZATION")),
                        bandwidth, width, height, codecs,
                        count, durs, timescale, start_number,
                        list()
                    );
                    if as_audio {
                        audio_reps.push(rep_entry);
                    } else {
                        video_reps.push(rep_entry);
                    }
                    continue;
                }

                let listtag = tag_block(rep_inner, "SegmentList", 0);
                if listtag == null {
                    listtag = tag_block(aset_inner, "SegmentList", 0);
                }
                if listtag != null {
                    let lt_inner = string(listtag["inner"]);
                    let init_src = "";
                    let init_tag = tag_block(lt_inner, "Initialization", 0);
                    if init_tag != null {
                        init_src = resolve_base(rep_base, attr_of(init_tag["attrs"], "SOURCEURL"));
                    }
                    let urls = list();
                    let upos = 0;
                    while true {
                        let su = tag_block(lt_inner, "SegmentURL", upos);
                        if su == null {
                            break;
                        }
                        upos = int(su["next"]);
                        let media = attr_of(su["attrs"], "MEDIA");
                        if len(media) > 0 {
                            urls.push(resolve_base(rep_base, media));
                        }
                    }
                    if len(urls) == 0 {
                        notes.push("Representation '" + id + "' skipped: SegmentList without SegmentURL entries");
                        continue;
                    }
                    let rep_entry = make_rep(
                        id, "", init_src,
                        bandwidth, width, height, codecs,
                        len(urls), 0.0, 1, 1,
                        urls
                    );
                    if as_audio {
                        audio_reps.push(rep_entry);
                    } else {
                        video_reps.push(rep_entry);
                    }
                    continue;
                }

                notes.push("Representation '" + id + "' skipped: no SegmentTemplate/SegmentList (SegmentBase is unsupported in grabit v0.1.0)");
            }
        }
    }

    return ok(map(
        "duration", total_dur,
        "video_reps", video_reps,
        "audio_reps", audio_reps,
        "is_static", is_static,
        "base_url", base_url,
        "notes", notes
    ));
}

// ---------------------------------------------------------------------------
// Format construction + network API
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

fn rep_format(rep: map, mpd_url: string, is_audio: bool) -> map {
    let codecs = string(rep["codecs"]);
    let vcodec = "none";
    let acodec = "";
    if is_audio {
        vcodec = "none";
        acodec = codecs;
    } else {
        vcodec = codecs;
        if len(codecs) > 0 and codecs.contains(",") {
            let parts = codecs.split(",");
            vcodec = string(parts[0]).trim();
            if len(parts) > 1 {
                acodec = string(parts[1]).trim();
            }
        }
    }
    return map(
        "protocol", "dash",
        "id", string(rep["id"]),
        "url", mpd_url,
        "manifest_url", mpd_url,
        "ext", "mp4",
        "width", int(rep["width"]),
        "height", int(rep["height"]),
        "tbr", int(int(rep["bandwidth"]) / 1000),
        "bandwidth", int(rep["bandwidth"]),
        "vcodec", vcodec,
        "acodec", acodec,
        "format_note", ""
    );
}

/// Fetch an MPD manifest and return one Format per Representation
/// (video first, then audio). protocol "dash", manifest_url set everywhere.
public fn parse_mpd_formats(url: string, opts: map) {
    let t = fetch_text(url, opts);
    if t.is_err() {
        return t;
    }
    let p = parse_mpd(t.unwrap(), url);
    if p.is_err() {
        return p;
    }
    let m = p.unwrap();
    let formats = list();
    let vr = m["video_reps"];
    let i = 0;
    while i < len(vr) {
        formats.push(rep_format(vr[i], url, false));
        i += 1;
    }
    let ar = m["audio_reps"];
    i = 0;
    while i < len(ar) {
        formats.push(rep_format(ar[i], url, true));
        i += 1;
    }
    if len(formats) == 0 {
        let why = "";
        let notes = m["notes"];
        let ni = 0;
        while ni < len(notes) and ni < 3 {
            why = why + " " + string(notes[ni]);
            ni += 1;
        }
        return err("No usable representations in " + url + why);
    }
    return ok(formats);
}

// ---------------------------------------------------------------------------
// Fetch
// ---------------------------------------------------------------------------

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

/// Download one segment with retries (shared shape with dl_hls).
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

fn start_seg_worker(chunk: list, nopts: map, hdrs: map, tries: int, delay_ms: int, quiet: bool) {
    return spawn(fn() {
        return seg_worker(chunk, nopts, hdrs, tries, delay_ms, quiet);
    });
}

fn download_all(seg_maps: list, opts: map, hdrs: map) {
    let nopts = dhttp.net_opts(opts);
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
    let quiet = is_quiet(opts);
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
        let si = 0;
        while si < len(seg_maps) {
            chunks[si % concurrency].push(seg_maps[si]);
            si += 1;
        }
        let handles = list();
        let hw = 0;
        while hw < concurrency {
            if len(chunks[hw]) > 0 {
                handles.push(start_seg_worker(chunks[hw], nopts, hdrs, tries, delay_ms, quiet));
            }
            hw += 1;
        }
        let wi = 0;
        while wi < len(handles) {
            let f = handles[wi].join();
            let fi = 0;
            while fi < len(f) {
                failed.push(f[fi]);
                fi += 1;
            }
            wi += 1;
        }
    }
    if len(failed) > 0 {
        let first = failed[0];
        return err("Failed to download " + string(len(failed)) + " DASH segment(s); first failure: " + string(first["error"]));
    }
    return ok(true);
}

fn ffmpeg_direct_fetch(mpd_url: string, out_path: string, opts: map) {
    let argv = dff.input_args(opts);
    argv.push("-i");
    argv.push(mpd_url);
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
        return err("ffmpeg DASH download failed for " + mpd_url + ": " + dff.tail_err(string(r["stderr"])));
    }
    let fs = file_size(out_path);
    if fs.is_err() or int(fs.unwrap()) == 0 {
        return err("ffmpeg reported success but produced no output for " + mpd_url + ": " + dff.tail_err(string(r["stderr"])));
    }
    return ok(map(
        "path", out_path,
        "size", int(fs.unwrap()),
        "engine", "ffmpeg-dashdec"
    ));
}

/// Expand a representation's URL template into concrete segment URLs.
fn expand_rep_urls(rep: map) {
    let urls = m_urls(rep);
    if len(urls) > 0 {
        return ok(urls);
    }
    let tmpl = string(rep["url_template"]);
    if len(tmpl) == 0 {
        return err("Representation has no URL template or segment URL list");
    }
    let count = int(rep["segment_count"]);
    if count <= 0 {
        return err("Cannot determine the segment count of representation '" + string(rep["id"]) + "' (MPD carries no duration info; SegmentTimeline is unsupported in v0.1.0)");
    }
    let has_number = tmpl.contains("$Number");
    let n = count;
    if not has_number {
        n = 1;
    }
    let start = int(rep["start_number"]);
    let out = list();
    let i = 0;
    while i < n {
        out.push(expand_template(tmpl, string(rep["id"]), int(rep["bandwidth"]), start + i, 0));
        i += 1;
    }
    return ok(out);
}

fn m_urls(rep: map) -> list {
    if rep.has("segment_urls") and rep["segment_urls"] != null {
        return rep["segment_urls"];
    }
    return list();
}

/// Fetch and assemble a DASH manifest into `out_path`.
///
/// Strategy: (1) ffmpeg reads the MPD URL directly (dashdec); (2) native
/// fallback — expand templates for the best video + audio representation,
/// download init + segments, join via ffmpeg concat demuxer (TS segments)
/// or concat protocol (fMP4 init+fragments).
/// Payload: path, segments, duration, size, engine.
public fn fetch_dash(manifest_url: string, out_path: string, opts: map) {
    // Strategy 1: ffmpeg direct on the MPD URL.
    let direct = ffmpeg_direct_fetch(manifest_url, out_path, opts);
    if direct.is_ok() {
        let m = direct.unwrap();
        m.set("segments", 0);
        m.set("duration", dff.probe_duration(out_path));
        return ok(m);
    }
    let direct_err = "unknown";
    if direct.is_err() {
        direct_err = string(direct.unwrap_err());
    }

    // Strategy 2: native fallback.
    let t = fetch_text(manifest_url, opts);
    if t.is_err() {
        return err(string(t.unwrap_err()) + " (ffmpeg direct mode also failed: " + direct_err + ")");
    }
    let p = parse_mpd(t.unwrap(), manifest_url);
    if p.is_err() {
        return err(string(p.unwrap_err()) + " (ffmpeg direct mode also failed: " + direct_err + ")");
    }
    let m = p.unwrap();

    // Best video representation: tallest, then highest bandwidth.
    let vr = m["video_reps"];
    if len(vr) == 0 {
        return err("No downloadable video representation in " + manifest_url + " (ffmpeg direct mode also failed: " + direct_err + ")");
    }
    let best = vr[0];
    let i = 1;
    while i < len(vr) {
        let cand = vr[i];
        if int(cand["height"]) > int(best["height"])
            or (int(cand["height"]) == int(best["height"]) and int(cand["bandwidth"]) > int(best["bandwidth"])) {
            best = cand;
        }
        i += 1;
    }

    // Best audio representation (optional).
    let ar = m["audio_reps"];
    let best_audio = null;
    if len(ar) > 0 {
        best_audio = ar[0];
        let j = 1;
        while j < len(ar) {
            if int(ar[j]["bandwidth"]) > int(best_audio["bandwidth"]) {
                best_audio = ar[j];
            }
            j += 1;
        }
    }

    let vurls = expand_rep_urls(best);
    if vurls.is_err() {
        return err(string(vurls.unwrap_err()) + " (ffmpeg direct mode also failed: " + direct_err + ")");
    }

    let hdrs = dhttp.opt_headers(opts);
    let tok = "";
    let hx = ns.sha256_hex(manifest_url);
    if len(hx) >= 12 {
        tok = hx.slice(0, 12);
    } else {
        tok = string(now_ms());
    }
    let dir = temp_root() + "/grabit-dash-" + tok;
    let made = dir_create(dir);
    if made.is_err() {
        return err("Cannot create temp directory " + dir + ": " + string(made.unwrap_err()));
    }

    let files = list();
    let seg_maps = list();
    let idx = 0;

    // Video init + segments.
    let v_init = string(best["init_template"]);
    let v_init_path = "";
    if len(v_init) > 0 {
        v_init_path = dir + "/video-init.m4s";
        files.push(v_init_path);
        seg_maps.push(map("index", idx, "url", v_init, "path", v_init_path));
        idx += 1;
    }
    let vlist = vurls.unwrap();
    let v_paths = list();
    let si = 0;
    while si < len(vlist) {
        let sp = dir + "/video-" + string(si) + ".m4s";
        files.push(sp);
        v_paths.push(sp);
        seg_maps.push(map("index", idx, "url", string(vlist[si]), "path", sp));
        idx += 1;
        si += 1;
    }

    // Audio init + segments.
    let a_init_path = "";
    let a_paths = list();
    if best_audio != null {
        let aurls = expand_rep_urls(best_audio);
        if aurls.is_ok() {
            let a_init = string(best_audio["init_template"]);
            if len(a_init) > 0 {
                a_init_path = dir + "/audio-init.m4s";
                files.push(a_init_path);
                seg_maps.push(map("index", idx, "url", a_init, "path", a_init_path));
                idx += 1;
            }
            let alist = aurls.unwrap();
            let ai = 0;
            while ai < len(alist) {
                let ap = dir + "/audio-" + string(ai) + ".m4s";
                files.push(ap);
                a_paths.push(ap);
                seg_maps.push(map("index", idx, "url", string(alist[ai]), "path", ap));
                idx += 1;
                ai += 1;
            }
        }
    }

    let dled = download_all(seg_maps, opts, hdrs);
    if dled.is_err() {
        cleanup_files(files);
        return dled;
    }

    // Join: concat demuxer (TS segments) first, then the concat protocol
    // for fMP4 init+fragment sequences.
    let list_path = dir + "/concat.ffconcat";
    let list_text = "ffconcat version 1.0" + chr(10);
    let order = list();
    if len(v_init_path) > 0 {
        order.push(v_init_path);
    }
    let oi = 0;
    while oi < len(v_paths) {
        order.push(v_paths[oi]);
        oi += 1;
    }
    if len(a_init_path) > 0 {
        order.push(a_init_path);
    }
    oi = 0;
    while oi < len(a_paths) {
        order.push(a_paths[oi]);
        oi += 1;
    }
    oi = 0;
    while oi < len(order) {
        list_text = list_text + "file '" + string(order[oi]).replace("\\", "/") + "'" + chr(10);
        oi += 1;
    }

    let joined = false;
    let join_err = "";
    let wl = write_text_file(list_path, list_text);
    if wl.is_ok() {
        let argv = list("-f", "concat", "-safe", "0", "-i", list_path, "-c", "copy", out_path);
        let run = ff.run(argv, map("loglevel", "error"));
        if run.is_ok() {
            let r = run.unwrap();
            if bool(r["ok"]) {
                let fs = file_size(out_path);
                if fs.is_ok() and int(fs.unwrap()) > 0 {
                    joined = true;
                }
            }
            if not joined {
                join_err = dff.tail_err(string(r["stderr"]));
            }
        } else {
            join_err = string(run.unwrap_err());
        }
    } else {
        join_err = string(wl.unwrap_err());
    }

    if not joined and len(v_init_path) > 0 {
        // concat: protocol over init|seg|seg… (works when the mov demuxer
        // can stream the fragmented sequence).
        let proto = "concat:" + string(order[0]).replace("\\", "/");
        oi = 1;
        while oi < len(order) {
            proto = proto + "|" + string(order[oi]).replace("\\", "/");
            oi += 1;
        }
        let argv2 = list("-i", proto, "-c", "copy", out_path);
        let run2 = ff.run(argv2, map("loglevel", "error"));
        if run2.is_ok() {
            let r2 = run2.unwrap();
            if bool(r2["ok"]) {
                let fs2 = file_size(out_path);
                if fs2.is_ok() and int(fs2.unwrap()) > 0 {
                    joined = true;
                }
            }
            if not joined {
                join_err = join_err + " / concat-protocol: " + dff.tail_err(string(r2["stderr"]));
            }
        }
    }

    cleanup_files(files);
    try {
        file_delete(list_path);
    } catch (_e) {
        // best effort
    }

    if not joined {
        return err("Native DASH assembly failed (" + join_err + "); ffmpeg direct mode failed too (" + direct_err + "). Note: native fMP4 concat needs append IO which grabit v0.1.0 cannot do — ffmpeg direct mode is required for this manifest");
    }

    let size = 0;
    let fs = file_size(out_path);
    if fs.is_ok() {
        size = int(fs.unwrap());
    }
    return ok(map(
        "path", out_path,
        "segments", len(v_paths),
        "duration", dff.probe_duration(out_path),
        "size", size,
        "engine", "native-concat"
    ));
}
