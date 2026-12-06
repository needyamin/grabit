// registry.mt — extractor registry (ordered matchers -> extractor).
//
// Order matters: the first extractor whose matcher accepts the URL wins,
// and `generic` is the last-resort fallback that classifies the resource
// itself by probing it (direct media, HLS m3u8, DASH mpd).
//
//   youtube  extractors_youtube.mt   watch / youtu.be / shorts / embed / live
//   generic  extractors_generic.mt   anything else (probe the URL)
//
// Adding a site extractor means: write the module, add its matcher here
// above `generic`, and keep it fixture-tested offline.

import "extractors_generic" as generic;
import "extractors_youtube" as youtube;
import "info_dict" as idm;

/// Ordered registry of extractor names (first matcher that accepts wins).
public const REGISTRY: list = ["youtube", "generic"];

/// Normalize every Format of every InfoDict to the InfoDict contract.
/// Extractors may emit partial maps (dl_hls/dl_dash use `id` and omit
/// fps/vbr/abr/filesize); format_sel and outtmpl read keys directly, so
/// the boundary completes them once here.
fn normalize_infos(infos: list) -> list {
    for info in infos {
        if info == null or not info.has("formats") {
            continue;
        }
        let fs = info["formats"];
        if fs == null or len(fs) == 0 {
            continue;
        }
        let fixed = list();
        for f in fs {
            fixed.push(idm.fmt_normalize(f));
        }
        info["formats"] = fixed;
    }
    return infos;
}

/// Match the URL against registered extractors and extract InfoDicts.
/// Returns ok(list of InfoDict) or err(actionable message).
public fn match_and_extract(url: string, opts: map) {
    let r = null;
    if youtube.matches(url) {
        r = youtube.extract(url, opts);
    } else {
        r = generic.extract(url, opts);
    }
    if r.is_err() {
        return r;
    }
    let infos = r.unwrap();
    if infos == null {
        return r;
    }
    return ok(normalize_infos(infos));
}
