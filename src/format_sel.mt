// format_sel.mt — the `-f` expression engine (yt-dlp subset for v0.1.0).
//
// Grammar supported in v0.1.0:
//
//   alternatives   alt ("/" alt)*        first alternative that yields wins
//   alt            "b" | "best"          best tbr overall
//                  | "worst"             min positive tbr
//                  | "bv" | "bestvideo"  best height-then-tbr, video only
//                  | "ba" | "bestaudio"  best abr-then-tbr, audio only
//                  | "bv+ba"             merge best video + best audio
//
// Square-bracket filters, groupings and merge combinators beyond "bv+ba"
// are NOT supported yet and produce an actionable error. A plain unknown
// token fails its alternative (so "nope/b" falls back to "b").
//
// Results:
//   single token  -> ok(map{"merge": false, "format": <Format>})
//   "bv+ba"       -> ok(map{"merge": true,  "video": <Format>, "audio": <Format>})

import "info_dict" as idm;

const UNSUPPORTED_SUFFIX: string = "not supported in grabit v0.1.0 (supported: b, bv, ba, bv+ba, worst, with / fallbacks)";

// ---------------------------------------------------------------------------
// Numeric display helpers (no float artifacts)
// ---------------------------------------------------------------------------

/// Render a float without artifacts: whole numbers as ints, otherwise up
/// to 3 decimals with trailing zeros trimmed. Negative values keep the sign.
public fn fmt_num(v: float) -> string {
    let neg = v < 0.0;
    let av = v;
    if neg {
        av = -v;
    }
    let n = int(av * 1000.0 + 0.5);
    let whole = n / 1000;
    let frac = n % 1000;
    let out = "";
    if frac == 0 {
        out = string(whole);
    } else {
        let digs = string(frac + 1000);
        // 4 chars like "1500" -> drop the leading 1, then trim zeros
        digs = digs.slice(1, 4);
        while digs.len() > 0 and digs.slice(digs.len() - 1, digs.len()) == "0" {
            digs = digs.slice(0, digs.len() - 1);
        }
        out = string(whole) + "." + digs;
    }
    if neg {
        return "-" + out;
    }
    return out;
}

/// Human-readable filesize, yt-dlp style. 0 (unknown) renders "".
public fn human_size(n: int) -> string {
    if n <= 0 {
        return "";
    }
    if n < 1024 {
        return string(n) + "B";
    }
    let div = 1024;
    if n >= 1048576 {
        div = 1048576;
    }
    let scaled = int(n * 100 / div);
    let whole = scaled / 100;
    let frac = scaled % 100;
    let frac2 = string(frac + 100);
    frac2 = frac2.slice(1, 3);
    if div == 1024 {
        return string(whole) + "." + frac2 + "KiB";
    }
    return string(whole) + "." + frac2 + "MiB";
}

fn pad_right(s: string, width: int) -> string {
    let out = s;
    while out.len() < width {
        out = out + " ";
    }
    return out;
}

// ---------------------------------------------------------------------------
// Selection internals
// ---------------------------------------------------------------------------

/// True when the format carries a video stream (codec known and not "none").
fn has_video(f: map) -> bool {
    let vc = string(f["vcodec"]);
    return vc != "" and vc != "none";
}

/// True when the format carries an audio stream (codec known and not "none").
fn has_audio(f: map) -> bool {
    let ac = string(f["acodec"]);
    return ac != "" and ac != "none";
}

/// Best format by key1 (primary) then key2 (tiebreak); null-safe on empty.
fn best_two_keys(formats: list, key1: string, key2: string) -> map {
    let best = null;
    let seen = false;
    for f in formats {
        if not seen {
            best = f;
            seen = true;
        } else {
            let a1 = idm.num_of(f[key1]);
            let b1 = idm.num_of(best[key1]);
            if a1 > b1 or (a1 == b1 and idm.num_of(f[key2]) > idm.num_of(best[key2])) {
                best = f;
            }
        }
    }
    return best;
}

/// In-place insertion sort by tbr descending (stable enough for display).
fn sort_by_tbr_desc(formats: list) -> list {
    let n = len(formats);
    let i = 1;
    while i < n {
        let cur = formats[i];
        let j = i - 1;
        while j >= 0 and idm.num_of(formats[j]["tbr"]) < idm.num_of(cur["tbr"]) {
            formats[j + 1] = formats[j];
            j = j - 1;
        }
        formats[j + 1] = cur;
        i = i + 1;
    }
    return formats;
}

/// Best video format: max height, tiebreak on tbr.
fn best_video(formats: list) -> map {
    let vids = [];
    for f in formats {
        if has_video(f) {
            vids.push(f);
        }
    }
    if len(vids) == 0 {
        return null;
    }
    return best_two_keys(vids, "height", "tbr");
}

/// Best audio-only format: max abr, tiebreak on tbr.
fn best_audio(formats: list) -> map {
    let auds = [];
    for f in formats {
        if has_audio(f) {
            auds.push(f);
        }
    }
    if len(auds) == 0 {
        return null;
    }
    return best_two_keys(auds, "abr", "tbr");
}

/// Resolve ONE alternative token; null means the token yielded nothing
/// (caller falls through to the next alternative). A Result is returned
/// only for hard errors (unsupported syntax).
fn resolve_alt(tok: string, formats: list) {
    if tok == "b" or tok == "best" {
        let best = idm.best_of(formats, "tbr");
        if best == null {
            return null;
        }
        return ok(map("merge", false, "format", best));
    }
    if tok == "worst" {
        let worst = null;
        for f in formats {
            if idm.num_of(f["tbr"]) > 0.0 {
                if worst == null or idm.num_of(f["tbr"]) < idm.num_of(worst["tbr"]) {
                    worst = f;
                }
            }
        }
        if worst == null {
            // no positive tbr anywhere: degrade to overall best, never fail
            let best = idm.best_of(formats, "tbr");
            if best == null {
                return null;
            }
            return ok(map("merge", false, "format", best));
        }
        return ok(map("merge", false, "format", worst));
    }
    if tok == "bv" or tok == "bestvideo" {
        let best = best_video(formats);
        if best == null {
            return null;
        }
        return ok(map("merge", false, "format", best));
    }
    if tok == "ba" or tok == "bestaudio" {
        let best = best_audio(formats);
        if best == null {
            return null;
        }
        return ok(map("merge", false, "format", best));
    }
    if tok == "bv+ba" {
        let bv = best_video(formats);
        let ba = best_audio(formats);
        if bv == null {
            return err("format 'bv+ba' needs a video stream and none of the formats has one (use -F to list available formats)");
        }
        if ba == null {
            return err("format 'bv+ba' needs an audio stream and none of the formats has one (use -F to list available formats)");
        }
        return ok(map("merge", true, "video", bv, "audio", ba));
    }
    // unknown token: decide between "unsupported syntax" and "not found"
    if tok.contains("[") or tok.contains("]") or tok.contains("(") or tok.contains(")")
        or tok.contains("*") or tok.contains("<") or tok.contains(">") or tok.contains("=")
        or tok.contains(",") or tok.contains(":") or tok.contains("&") {
        return err("format expression '" + tok + "' " + UNSUPPORTED_SUFFIX);
    }
    return null;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Select a format from `formats` per the `-f` expression `expr`.
/// Returns ok(map{"merge": bool, ...}) per the module header contract.
public fn select_format(formats: list, expr: string) {
    if formats == null or len(formats) == 0 {
        return err("no formats available to select from");
    }
    // Extractor maps may be partial (dl_hls/dl_dash omit fps/vbr/abr);
    // complete them once so every read below is safe.
    let complete = [];
    for f in formats {
        complete.push(idm.fmt_normalize(f));
    }
    formats = complete;
    let expr_l = expr.lower().trim();
    if expr_l == "" {
        return err("format expression is empty (supported: b, bv, ba, bv+ba, worst, with / fallbacks)");
    }
    // split on "/" into alternatives
    let alts = [];
    let rest = expr_l;
    while true {
        let pos = rest.index_of("/");
        if pos < 0 {
            alts.push(rest);
            break;
        }
        alts.push(rest.slice(0, pos));
        rest = rest.slice(pos + 1, rest.len());
    }
    let last_err = "";
    for tok in alts {
        let t = tok.trim();
        if t == "" {
            return err("format expression '" + expr + "' has an empty alternative " + UNSUPPORTED_SUFFIX);
        }
        let r = resolve_alt(t, formats);
        if r == null {
            last_err = "format '" + t + "' not found (use -F to list available formats)";
        } else if r.is_ok() {
            return r;
        } else {
            // hard errors (unsupported syntax / impossible merge) stop fallback
            let msg = string(r.unwrap_err());
            if msg.contains(UNSUPPORTED_SUFFIX) or msg.contains("needs a video stream") or msg.contains("needs an audio stream") {
                return r;
            }
            last_err = msg;
        }
    }
    if last_err != "" {
        return err(last_err);
    }
    return err("format expression '" + expr + "' matched nothing (use -F to list available formats)");
}

/// Render the yt-dlp `-F` style format table (rows sorted by tbr desc).
public fn list_formats(formats: list) -> string {
    let rows = [];
    // column cells per row: id, ext, resolution, fps, vbr, abr, tbr, filesize, protocol
    let hdr = ["format code", "ext", "resolution", "fps", "vbr", "abr", "tbr", "filesize", "protocol"];
    let sorted = [];
    for f in formats {
        // complete partial extractor maps before rendering any cell
        sorted.push(idm.fmt_normalize(f));
    }
    sort_by_tbr_desc(sorted);
    for f in sorted {
        let vc = string(f["vcodec"]);
        let res = "";
        if vc == "none" {
            res = "audio only";
        } else if int(f["height"]) > 0 {
            res = string(int(f["width"])) + "x" + string(int(f["height"]));
        } else {
            res = "unknown";
        }
        let fps_s = "";
        if idm.num_of(f["fps"]) > 0.0 {
            fps_s = fmt_num(idm.num_of(f["fps"]));
        }
        rows.push([
            string(f["format_id"]),
            string(f["ext"]),
            res,
            fps_s,
            fmt_num(idm.num_of(f["vbr"])),
            fmt_num(idm.num_of(f["abr"])),
            fmt_num(idm.num_of(f["tbr"])),
            human_size(int(f["filesize"])),
            string(f["protocol"]),
        ]);
    }
    // dynamic column widths
    let widths = [];
    for name in hdr {
        widths.push(name.len());
    }
    for row in rows {
        let i = 0;
        for cell in row {
            if cell.len() > widths[i] {
                widths[i] = cell.len();
            }
            i = i + 1;
        }
    }
    // render header + separator
    let out = "";
    let i = 0;
    for name in hdr {
        if i > 0 {
            out = out + "  ";
        }
        if i == len(hdr) - 1 {
            out = out + name;
        } else {
            out = out + pad_right(name, widths[i]);
        }
        i = i + 1;
    }
    out = out + "\n";
    i = 0;
    for w in widths {
        if i > 0 {
            out = out + "  ";
        }
        let dashes = "";
        while dashes.len() < w {
            dashes = dashes + "-";
        }
        if i == len(widths) - 1 {
            out = out + dashes;
        } else {
            out = out + pad_right(dashes, w);
        }
        i = i + 1;
    }
    out = out + "\n";
    for row in rows {
        i = 0;
        for cell in row {
            if i > 0 {
                out = out + "  ";
            }
            if i == len(row) - 1 {
                out = out + cell;
            } else {
                out = out + pad_right(cell, widths[i]);
            }
            i = i + 1;
        }
        out = out + "\n";
    }
    return out;
}
