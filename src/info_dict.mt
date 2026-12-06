// info_dict.mt — Format and InfoDict constructors plus selection helpers.
//
// The shared data-model contract for grabit (other builders code against
// this shape — do NOT change it):
//
//   Format (map):
//     "format_id"     string
//     "url"           string
//     "ext"           string   ("mp4" / "ts" / "m4a" ...)
//     "protocol"      string   ("https" | "hls" | "dash")
//     "vcodec"        string   ("" unknown, "none" = video-less)
//     "acodec"        string   ("" unknown, "none" = audio-less)
//     "width"         int
//     "height"        int
//     "fps"           float
//     "tbr"           float    (total bitrate, kbps)
//     "vbr"           float    (video bitrate, kbps)
//     "abr"           float    (audio bitrate, kbps)
//     "filesize"      int      (0 = unknown)
//     "manifest_url"  string
//     "lang"          string
//
//   InfoDict (map):
//     "id"           string
//     "title"        string
//     "webpage_url"  string
//     "extractor"    string
//     "ext"          string
//     "formats"      list of Format
//     "is_live"      bool
//     "n_entries"    int

// ---------------------------------------------------------------------------
// Constructors
// ---------------------------------------------------------------------------

/// New Format with the contract defaults for every optional field.
public fn fmt_new(format_id: string, url: string, ext: string, protocol: string) -> map {
    return map(
        "format_id", format_id,
        "url", url,
        "ext", ext,
        "protocol", protocol,
        "vcodec", "",
        "acodec", "",
        "width", 0,
        "height", 0,
        "fps", 0.0,
        "tbr", 0.0,
        "vbr", 0.0,
        "abr", 0.0,
        "filesize", 0,
        "manifest_url", "",
        "lang", "",
    );
}

/// New InfoDict with the contract defaults for every optional field.
public fn info_new(id: string, title: string, webpage_url: string) -> map {
    return map(
        "id", id,
        "title", title,
        "webpage_url", webpage_url,
        "extractor", "generic",
        "ext", "mp4",
        "formats", [],
        "is_live", false,
        "n_entries", 1,
    );
}

/// Set one field on a Format/InfoDict and return the map (single-call setter).
public fn fmt_set(m: map, key: string, v) -> map {
    m[key] = v;
    return m;
}

// ---------------------------------------------------------------------------
// Contract normalization
// ---------------------------------------------------------------------------

/// Read a key without throwing when it is absent or null.
fn get_or(m: map, key: string, fallback) {
    if m.has(key) {
        let v = m[key];
        if v != null {
            return v;
        }
    }
    return fallback;
}

/// Coerce to int, tolerating floats/numeric strings (bad values -> fallback).
fn int_or(v, fallback: int) -> int {
    let t = type_of(v);
    if t == "int" or t == "float" {
        return int(v);
    }
    try {
        let s = string(v).trim();
        if len(s) > 0 {
            return int(s);
        }
    } catch (_e) {
        return fallback;
    }
    return fallback;
}

/// Coerce to float, tolerating ints/numeric strings (bad values -> fallback).
fn as_float(v, fallback: float) -> float {
    let t = type_of(v);
    if t == "int" or t == "float" {
        return float(v);
    }
    try {
        let s = string(v).trim();
        if len(s) > 0 {
            return float(s);
        }
    } catch (_e) {
        return fallback;
    }
    return fallback;
}

/// Normalize a Format map to the contract above: every documented key
/// exists with a type-correct default.
///
/// Extractor-produced maps are not required to be complete — dl_hls and
/// dl_dash emit a subset (`id` instead of `format_id`, no fps/vbr/abr/
/// filesize/lang). Consumers (format_sel, outtmpl) read keys directly,
/// so the boundary normalizes once instead of guarding every read.
/// `format_id` falls back to `id`; unknown extra keys are preserved.
public fn fmt_normalize(f: map) -> map {
    let fid = string(get_or(f, "format_id", ""));
    if len(fid) == 0 {
        fid = string(get_or(f, "id", ""));
    }
    let out = fmt_new(
        fid,
        string(get_or(f, "url", "")),
        string(get_or(f, "ext", "")),
        string(get_or(f, "protocol", "")),
    );
    out["vcodec"] = string(get_or(f, "vcodec", ""));
    out["acodec"] = string(get_or(f, "acodec", ""));
    out["width"] = int_or(get_or(f, "width", 0), 0);
    out["height"] = int_or(get_or(f, "height", 0), 0);
    out["fps"] = as_float(get_or(f, "fps", 0.0), 0.0);
    out["tbr"] = as_float(get_or(f, "tbr", 0.0), 0.0);
    out["vbr"] = as_float(get_or(f, "vbr", 0.0), 0.0);
    out["abr"] = as_float(get_or(f, "abr", 0.0), 0.0);
    out["filesize"] = int_or(get_or(f, "filesize", 0), 0);
    out["manifest_url"] = string(get_or(f, "manifest_url", ""));
    out["lang"] = string(get_or(f, "lang", ""));
    // keep extractor-specific extras (bandwidth, format_note, duration, id, ...)
    for k in f.keys() {
        if not out.has(k) {
            out[k] = f[k];
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Numeric helpers
// ---------------------------------------------------------------------------

/// Coerce a stored value to float for comparisons; non-numeric/missing -> 0.0.
public fn num_of(v) -> float {
    let t = type_of(v);
    if t == "int" or t == "float" {
        return float(v);
    }
    return 0.0;
}

// ---------------------------------------------------------------------------
// Selection helper
// ---------------------------------------------------------------------------

/// The format with the maximum numeric value of `key`.
/// Zero values stay eligible as fallback; an empty list returns null.
public fn best_of(formats: list, key: string) -> map {
    let best = null;
    let best_val = 0.0;
    let seen = false;
    for f in formats {
        let val = num_of(f[key]);
        if not seen or val > best_val {
            best = f;
            best_val = val;
            seen = true;
        }
    }
    return best;
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

/// Validate an InfoDict: non-empty id and title, at least one format
/// with a non-empty url. Returns ok(info) on success.
public fn validate(info: map) {
    if string(info["id"]) == "" {
        return err("info dict has empty id");
    }
    if string(info["title"]) == "" {
        return err("info dict has empty title");
    }
    let formats = info["formats"];
    if formats == null or len(formats) == 0 {
        return err("info dict has no formats");
    }
    for f in formats {
        if string(f["url"]) == "" {
            return err("format '" + string(f["format_id"]) + "' has empty url");
        }
    }
    return ok(info);
}
