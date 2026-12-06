// extractors_generic.mt — the generic URL extractor (grabit v0.1.0).
//
// v0.1.0 scope: NO HTML scraping. The URL itself must be a media resource:
//
//   1. probe it via dl_http.probe (content_type / length / final_url)
//   2. classify:
//        - content-type contains "mpegurl" or path ends ".m3u8"
//            -> HLS master: dl_hls.parse_master_url -> one Format per variant
//        - content-type contains "dash"+"xml" or path ends ".mpd"
//            -> DASH manifest: dl_dash.parse_mpd_formats -> one Format
//               per Representation
//        - content-type starts "video/" or "audio/", or the path extension
//          is a known media extension
//            -> single direct Format (protocol "https", filesize from probe)
//        - anything else -> actionable err (site extractors arrive v0.2.0)
//
// The dl_http / dl_hls / dl_dash modules are owned by the download team;
// this module only classifies and assembles the InfoDict.

import "dl_http" as dl_http;
import "dl_hls" as dl_hls;
import "dl_dash" as dl_dash;
import "info_dict" as idm;

const NO_MEDIA_MSG: string = "no media found at URL (grabit v0.1.0 supports direct media URLs, HLS m3u8 and DASH mpd; site extractors arrive in v0.2.0)";

// ---------------------------------------------------------------------------
// URL helpers (pure, fixture-testable)
// ---------------------------------------------------------------------------

/// URL with any "?query" and "#fragment" stripped.
fn strip_query(u: string) -> string {
    let out = u;
    let q = out.index_of("?");
    if q >= 0 {
        out = out.slice(0, q);
    }
    let h = out.index_of("#");
    if h >= 0 {
        out = out.slice(0, h);
    }
    return out;
}

/// Path portion of a URL ("/..." after the host, query/fragment stripped).
fn path_of_url(u: string) -> string {
    let clean = strip_query(u).lower();
    let scheme_end = clean.index_of("://");
    let start = 0;
    if scheme_end >= 0 {
        start = scheme_end + 3;
    }
    // index_of takes no start offset — search in the post-scheme slice
    let rest = clean.slice(start, clean.len());
    let slash = rest.index_of("/");
    if slash < 0 {
        return "/";
    }
    return clean.slice(start + slash, clean.len());
}

/// Last path segment of a URL, "" when the path ends in "/".
fn last_segment(u: string) -> string {
    let path = strip_query(u);
    if path.len() == 0 {
        return "";
    }
    // find last "/"
    let seg = "";
    let i = path.len() - 1;
    while i >= 0 {
        let c = path.slice(i, i + 1);
        if c == "/" {
            break;
        }
        seg = c + seg;
        i = i - 1;
    }
    return seg;
}

/// Lowercased file extension of the URL path (without the dot), "" if none.
fn ext_from_url(u: string) -> string {
    let seg = last_segment(u).lower();
    let dot = seg.index_of(".");
    if dot < 0 {
        return "";
    }
    return seg.slice(dot + 1, seg.len());
}

/// True when the lowercased path ends with `suffix` (e.g. ".m3u8", ".mpd").
fn path_ends(u: string, suffix: string) -> bool {
    let path = path_of_url(u);
    let sl = suffix.len();
    if path.len() < sl {
        return false;
    }
    return path.slice(path.len() - sl, path.len()) == suffix;
}

/// True when `e` is a media extension grabit v0.1.0 recognizes.
fn is_media_ext(e: string) -> bool {
    let known = ["mp4", "mkv", "webm", "ts", "m4a", "mp3", "aac", "flac", "ogg", "wav", "mov", "avi", "m4v"];
    for k in known {
        if e == k {
            return true;
        }
    }
    return false;
}

/// Map a lowercased content-type to a file extension, "" when unmapped.
fn ext_from_content_type(ct: string) -> string {
    let needles = ["video/webm", "video/quicktime", "video/x-msvideo", "video/mp2t", "video/x-m4v", "video/mp4", "audio/mpeg", "audio/mp4", "audio/aac", "audio/x-aac", "audio/flac", "audio/ogg", "audio/x-wav", "audio/wav", "audio/webm"];
    let exts = ["webm", "mov", "avi", "ts", "m4v", "mp4", "mp3", "m4a", "aac", "aac", "flac", "ogg", "wav", "wav", "webm"];
    let i = 0;
    for nd in needles {
        if ct.contains(nd) {
            return exts[i];
        }
        i = i + 1;
    }
    return "";
}

/// Media container extensions dropped from a URL-derived title, so the
/// default "%(title)s [%(id)s].%(ext)s" does not produce "movie.mp4.mp4".
const MEDIA_EXTS: string = "|mp4|m4v|mkv|webm|mov|avi|flv|ts|m4s|mp3|m4a|aac|flac|ogg|oga|opus|wav|mpd|m3u8|";

/// Strip a trailing media extension from a filename (unchanged otherwise).
fn strip_media_ext(name: string) -> string {
    let i = len(name) - 1;
    while i > 0 {
        if name.slice(i, i + 1) == "." {
            let e = name.slice(i + 1, len(name)).lower();
            if MEDIA_EXTS.contains("|" + e + "|") {
                let head = name.slice(0, i);
                if len(head) > 0 {
                    return head;
                }
            }
            return name;
        }
        i -= 1;
    }
    return name;
}

/// A user-facing title from the URL: the last path segment without its
/// media extension, or the full URL when the path has no segment.
fn title_from_url(u: string) -> string {
    let seg = last_segment(u);
    if seg == "" {
        return u;
    }
    return strip_media_ext(seg);
}

// ---------------------------------------------------------------------------
// Extraction
// ---------------------------------------------------------------------------

/// Build the InfoDict for a list of manifest formats (HLS or DASH).
fn info_from_manifest(url: string, formats: list) -> map {
    let info = idm.info_new(url, title_from_url(url), url);
    info["formats"] = formats;
    if len(formats) > 0 {
        info["ext"] = string(formats[0]["ext"]);
    }
    return info;
}

/// Generic extractor: classify a probed URL and extract its InfoDict.
/// Returns ok(list of InfoDict) — always exactly one entry in v0.1.0.
public fn extract(url: string, opts: map) {
    if url.trim() == "" {
        return err("URL is empty");
    }
    let p = dl_http.probe(url, opts);
    if p.is_err() {
        return p;
    }
    let probe = p.unwrap();
    let ct = string(probe["content_type"]).lower();
    let final_url = string(probe["final_url"]);
    if final_url == "" {
        final_url = url;
    }

    // --- HLS master manifest ---
    if ct.contains("mpegurl") or path_ends(final_url, ".m3u8") {
        let fr = dl_hls.parse_master_url(final_url, opts);
        if fr.is_err() {
            return fr;
        }
        let info = info_from_manifest(final_url, fr.unwrap());
        let v = idm.validate(info);
        if v.is_err() {
            return v;
        }
        return ok([v.unwrap()]);
    }

    // --- DASH manifest ---
    if (ct.contains("dash") and ct.contains("xml")) or path_ends(final_url, ".mpd") {
        let fr = dl_dash.parse_mpd_formats(final_url, opts);
        if fr.is_err() {
            return fr;
        }
        let info = info_from_manifest(final_url, fr.unwrap());
        let v = idm.validate(info);
        if v.is_err() {
            return v;
        }
        return ok([v.unwrap()]);
    }

    // --- direct media file ---
    let ct_is_media = ct.len() >= 6 and (ct.slice(0, 6) == "video/" or (ct.len() >= 6 and ct.slice(0, 6) == "audio/"));
    let path_ext = ext_from_url(final_url);
    if ct_is_media or is_media_ext(path_ext) {
        let ext = "";
        if is_media_ext(path_ext) {
            ext = path_ext;
        } else {
            ext = ext_from_content_type(ct);
        }
        if ext == "" {
            ext = "mp4";
        }
        let fmt = idm.fmt_new("direct", final_url, ext, "https");
        fmt["filesize"] = int(idm.num_of(probe["length"]));
        if ct.slice(0, 6) == "audio/" {
            fmt["acodec"] = "unknown";
            fmt["vcodec"] = "none";
        } else if ct_is_media {
            fmt["vcodec"] = "unknown";
        }
        let info = idm.info_new(final_url, title_from_url(final_url), url);
        info["ext"] = ext;
        info["formats"] = [fmt];
        let v = idm.validate(info);
        if v.is_err() {
            return v;
        }
        return ok([v.unwrap()]);
    }

    return err(NO_MEDIA_MSG);
}
