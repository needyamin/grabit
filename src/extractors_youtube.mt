// extractors_youtube.mt — YouTube extractor (grabit).
//
// Strategy: fetch the watch page with a browser User-Agent and read the
// player response YouTube embeds in it (`ytInitialPlayerResponse`). That
// single blob carries everything the engine needs: videoDetails (title,
// author, length, live flag) and streamingData (formats with itag,
// mimeType, bitrate, size, width/height/fps, and — depending on the
// response variant — either a plain `url` or a `signatureCipher`).
//
// Format resolution: the watch page often carries format metadata but
// withholds the URLs (server-side ABR), so the URLs come from InnerTube
// /player. Verified 2026-12-06: the ANDROID (3) and IOS (5) clients return
// plain `url` fields with no signatureCipher at all — no JS decipher is
// needed for them. Some videos still answer HTTP 403 from googlevideo
// because they require a PO token, which is a separate (unbuilt) step.
//
// playabilityStatus is checked first: when YouTube refuses the request
// (bot wall, age gate, geo block) the reason is surfaced verbatim with a
// hint, because the cause is almost always the network or the session,
// not the code.

import "netstack/lib" as ns;
import "info_dict" as idm;
import "dl_http" as dhttp;

const BROWSER_UA: string = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const CONSENT_COOKIE: string = "CONSENT=YES+1; SOCS=CAI";
const PLAYER_MARKER: string = "ytInitialPlayerResponse";

// ---------------------------------------------------------------------------
// URL matching
// ---------------------------------------------------------------------------

/// Host of a URL, lowercased, without "www." ("" when unparseable).
fn host_of(u: string) -> string {
    let s = u.trim().lower();
    let p = s.index_of("://");
    if p >= 0 {
        s = s.slice(p + 3, len(s));
    }
    let slash = s.index_of("/");
    if slash >= 0 {
        s = s.slice(0, slash);
    }
    let colon = s.index_of(":");
    if colon >= 0 {
        s = s.slice(0, colon);
    }
    if s.starts_with("www.") {
        s = s.slice(4, len(s));
    }
    return s;
}

/// True when this extractor handles the URL.
public fn matches(url: string) -> bool {
    let h = host_of(url);
    if h == "youtube.com" or h == "m.youtube.com" or h == "music.youtube.com" or h == "youtube-nocookie.com" {
        return true;
    }
    if h == "youtu.be" {
        return true;
    }
    return false;
}

/// First value of `key=` in a query string ("" when absent).
fn query_value(q: string, key: string) -> string {
    let needle = key + "=";
    let i = q.index_of(needle);
    if i < 0 {
        return "";
    }
    let rest = q.slice(i + len(needle), len(q));
    let amp = rest.index_of("&");
    if amp >= 0 {
        return rest.slice(0, amp);
    }
    return rest;
}

/// 11-char YouTube video id from any supported URL shape, "" when none.
/// Handles watch?v=, youtu.be/<id>, /shorts/<id>, /embed/<id>, /live/<id>,
/// /v/<id>.
public fn video_id(url: string) -> string {
    let u = url.trim();
    let h = host_of(u);

    // youtu.be/<id>
    if h == "youtu.be" {
        let p = u.index_of("://");
        let rest = u.slice(p + 3, len(u));
        let slash = rest.index_of("/");
        if slash < 0 {
            return "";
        }
        let seg = rest.slice(slash + 1, len(rest));
        let cut = seg.index_of("?");
        if cut >= 0 {
            seg = seg.slice(0, cut);
        }
        if len(seg) == 11 {
            return seg;
        }
        return "";
    }

    // watch?v=<id>
    let q = u.index_of("?");
    if q >= 0 {
        let v = query_value(u.slice(q + 1, len(u)), "v");
        if len(v) == 11 {
            return v;
        }
    }

    // path forms: /shorts/<id>, /embed/<id>, /live/<id>, /v/<id>
    for prefix in ["/shorts/", "/embed/", "/live/", "/v/"] {
        let i = u.index_of(prefix);
        if i >= 0 {
            let start = i + len(prefix);
            let rest = u.slice(start, len(u));
            let cut = rest.index_of("?");
            if cut >= 0 {
                rest = rest.slice(0, cut);
            }
            let slash = rest.index_of("/");
            if slash >= 0 {
                rest = rest.slice(0, slash);
            }
            if len(rest) == 11 {
                return rest;
            }
        }
    }
    return "";
}

// ---------------------------------------------------------------------------
// page + JSON extraction
// ---------------------------------------------------------------------------

/// The balanced JSON object starting at the first `{` at or after `from`.
/// String- and escape-aware, so braces inside strings do not miscount.
/// Index-based (no per-char slicing) so a multi-MB page stays cheap.
public fn json_object_at(text: string, from: int) -> string {
    let n = len(text);
    if from < 0 or from >= n {
        return "";
    }
    let start = -1;
    let i = from;
    while i < n {
        if text[i] == "{" {
            start = i;
            break;
        }
        i += 1;
    }
    if start < 0 {
        return "";
    }
    let depth = 0;
    let in_str = false;
    let esc = false;
    let j = start;
    while j < n {
        let c = text[j];
        if in_str {
            if esc {
                esc = false;
            } elif c == "\\" {
                esc = true;
            } elif c == "\"" {
                in_str = false;
            }
        } else {
            if c == "\"" {
                in_str = true;
            } elif c == "{" {
                depth += 1;
            } elif c == "}" {
                depth -= 1;
                if depth == 0 {
                    return text.slice(start, j + 1);
                }
            }
        }
        j += 1;
    }
    return "";
}

/// Container extension from a YouTube mimeType.
fn ext_from_mime(mime: string) -> string {
    let m = mime.lower();
    if m.starts_with("video/mp4") {
        return "mp4";
    }
    if m.starts_with("video/webm") {
        return "webm";
    }
    if m.starts_with("video/3gpp") {
        return "3gp";
    }
    if m.starts_with("audio/mp4") {
        return "m4a";
    }
    if m.starts_with("audio/webm") {
        return "webm";
    }
    if m.starts_with("audio/mpeg") {
        return "mp3";
    }
    return "mp4";
}

/// Codec list from a mimeType's `codecs="..."` parameter ("" when absent).
fn codecs_of(mime: string) -> string {
    let i = mime.index_of("codecs=");
    if i < 0 {
        return "";
    }
    let rest = mime.slice(i + 7, len(mime));
    if rest.starts_with("\"") {
        rest = rest.slice(1, len(rest));
        let end = rest.index_of("\"");
        if end >= 0 {
            return rest.slice(0, end);
        }
        return rest;
    }
    return rest;
}

/// "a, b" -> first codec ("" when none).
fn first_codec(codecs: string) -> string {
    let c = codecs.trim();
    let comma = c.index_of(",");
    if comma >= 0 {
        return c.slice(0, comma).trim();
    }
    return c;
}

/// Second codec of "a, b" ("" when only one).
fn second_codec(codecs: string) -> string {
    let c = codecs.trim();
    let comma = c.index_of(",");
    if comma < 0 {
        return "";
    }
    return c.slice(comma + 1, len(c)).trim();
}

/// Map one YouTube format object to a grabit Format.
///
/// `url` is "" when the response carried no direct URL; the caller decides
/// whether to decipher or resolve it. Numeric fields are kept as the JSON
/// had them — fmt_normalize coerces at the boundary.
fn to_format(f: map, vid: string) -> map {
    let mime = "";
    if f.has("mimeType") {
        mime = string(f["mimeType"]);
    }
    let codecs = codecs_of(mime);
    let is_audio = mime.lower().starts_with("audio/");
    let vcodec = "";
    let acodec = "";
    if is_audio {
        vcodec = "none";
        acodec = first_codec(codecs);
    } else {
        vcodec = first_codec(codecs);
        let second = second_codec(codecs);
        if len(second) > 0 {
            acodec = second;
        }
    }

    let itag = "";
    if f.has("itag") {
        itag = string(int(f["itag"]));
    }
    let ext = ext_from_mime(mime);

    let url = "";
    if f.has("url") {
        url = string(f["url"]);
    }

    let fmt = idm.fmt_new(itag, url, ext, "https");
    fmt["vcodec"] = vcodec;
    fmt["acodec"] = acodec;
    if f.has("width") {
        fmt["width"] = int(f["width"]);
    }
    if f.has("height") {
        fmt["height"] = int(f["height"]);
    }
    if f.has("fps") {
        fmt["fps"] = float(f["fps"]);
    }
    if f.has("bitrate") {
        fmt["tbr"] = float(int(f["bitrate"])) / 1000.0;
    }
    if f.has("averageBitrate") {
        if is_audio {
            fmt["abr"] = float(int(f["averageBitrate"])) / 1000.0;
        } else {
            fmt["vbr"] = float(int(f["averageBitrate"])) / 1000.0;
        }
    }
    if f.has("contentLength") {
        fmt["filesize"] = int(string(f["contentLength"]));
    }
    if f.has("qualityLabel") {
        fmt["format_note"] = string(f["qualityLabel"]);
    }
    // cipher marker so the caller can see what still needs unwrapping
    if f.has("signatureCipher") {
        fmt["cipher"] = string(f["signatureCipher"]);
    } elif f.has("cipher") {
        fmt["cipher"] = string(f["cipher"]);
    }
    fmt["manifest_url"] = "https://www.youtube.com/watch?v=" + vid;
    return fmt;
}

// ---------------------------------------------------------------------------
// extraction
// ---------------------------------------------------------------------------

/// Turn a playabilityStatus map into an actionable error, "" when OK.
fn playability_error(ps: map) -> string {
    if ps == null {
        return "";
    }
    let status = "";
    if ps.has("status") {
        status = string(ps["status"]);
    }
    if status == "OK" {
        return "";
    }
    let reason = "";
    if ps.has("reason") {
        reason = string(ps["reason"]);
    }
    let hint = "";
    if status == "LOGIN_REQUIRED" {
        hint = " — YouTube is refusing this network or session. VPN/proxy/datacenter IPs are commonly blocked; "
            + "disable the VPN or pass --cookies with a signed-in session.";
    } elif status == "UNPLAYABLE" {
        if reason.contains("needs to be reloaded") {
            // YouTube's answer when the request lacks a PO token: it looks
            // like a page error but it is the bot-detection path.
            hint = " — YouTube wants a PO token for this client (bot detection), which usually means "
                + "the request came from a blocked network. Disable the VPN or pass --cookies.";
        } else {
            hint = " — the player refused to serve this video (region, age gate, or a stale client).";
        }
    } elif status == "ERROR" {
        hint = " — YouTube rejected the request (private, removed, or blocked video).";
    }
    let out = "youtube: playability " + status;
    if len(reason) > 0 {
        out = out + " — " + reason;
    }
    return out + hint;
}

/// First quoted value of `"key":"..."` in a blob of text ("" when absent).
public fn quoted_value(text: string, key: string) -> string {
    let needle = "\"" + key + "\":\"";
    let i = text.index_of(needle);
    if i < 0 {
        return "";
    }
    let rest = text.slice(i + len(needle), len(text));
    let end = rest.index_of("\"");
    if end < 0 {
        return "";
    }
    return rest.slice(0, end);
}

/// Every format of a player response as grabit Format maps.
fn formats_of(pr: map, vid: string) -> list {
    let formats = list();
    if pr == null or not pr.has("streamingData") {
        return formats;
    }
    let sd = pr["streamingData"];
    if sd == null {
        return formats;
    }
    for nm in ["formats", "adaptiveFormats"] {
        if sd.has(nm) {
            let arr = sd[nm];
            if arr != null {
                for f in arr {
                    formats.push(to_format(f, vid));
                }
            }
        }
    }
    return formats;
}

/// True when at least one format carries a usable URL.
public fn has_any_url(formats: list) -> bool {
    for f in formats {
        if f.has("url") and len(string(f["url"])) > 0 {
            return true;
        }
    }
    return false;
}

/// How many formats are still wrapped in a signature cipher.
public fn count_ciphered(formats: list) -> int {
    let n = 0;
    for f in formats {
        if f.has("cipher") and len(string(f["cipher"])) > 0 {
            n += 1;
        }
    }
    return n;
}

// ---------------------------------------------------------------------------
// InnerTube clients
// ---------------------------------------------------------------------------
//
// Verified 2026-12-06 against a live video: ANDROID (client 3) and IOS
// (client 5) return streamingData with PLAIN `url` fields and zero
// signatureCipher entries, while WEB returns UNPLAYABLE ("The page needs to
// be reloaded" = missing PO token) and ANDROID_VR / TVHTML5 return
// LOGIN_REQUIRED (bot check). So the mobile clients are the reliable path
// and no JS decipher is required for them.
//
// Client versions go stale — YouTube answers HTTP 400 for retired ones.
// They are kept here in one place so a fix is a one-line change.

/// Ordered InnerTube client candidates: mobile first (no PO token, no
/// cipher), WEB last (works only with a PO token / signed-in cookies).
fn client_specs() -> list {
    return [
        map(
            "label", "ANDROID",
            "num", "3",
            "version", "20.10.38",
            "ua", "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
            "ctx", map("androidSdkVersion", 34, "osName", "Android", "osVersion", "14"),
        ),
        map(
            "label", "IOS",
            "num", "5",
            "version", "20.10.4",
            "ua", "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
            "ctx", map("deviceMake", "Apple", "deviceModel", "iPhone16,2", "osName", "iPhone", "osVersion", "18.3.2.22D82"),
        ),
    ];
}

/// One InnerTube /player call for a given client spec.
/// Returns ok(player_response_map) or err(reason).
fn call_player(spec: map, vid: string, visitor: string, opts: map) {
    let label = string(spec["label"]);
    let version = string(spec["version"]);
    let client = map(
        "clientName", label,
        "clientVersion", version,
        "hl", "en",
        "gl", "US",
        "timeZone", "UTC",
        "utcOffsetMinutes", 0,
    );
    let ctx = spec["ctx"];
    if ctx != null {
        for (k, v) in ctx {
            client[k] = v;
        }
    }
    let body = map(
        "context", map(
            "client", client,
            "user", map("lockedSafetyMode", false),
        ),
        "videoId", vid,
        "contentCheckOk", true,
        "racyCheckOk", true,
        "playbackContext", map("contentPlaybackContext", map("html5Preference", "HTML5_PREF_WANTS")),
    );
    let hdrs = dhttp.opt_headers(opts);
    if not hdrs.has("Cookie") {
        hdrs["Cookie"] = CONSENT_COOKIE;
    }
    hdrs["User-Agent"] = string(spec["ua"]);
    hdrs["Content-Type"] = "application/json";
    hdrs["X-Youtube-Client-Name"] = string(spec["num"]);
    hdrs["X-Youtube-Client-Version"] = version;
    hdrs["Accept-Language"] = "en-US,en;q=0.9";
    hdrs["Origin"] = "https://www.youtube.com";
    if len(visitor) > 0 {
        hdrs["X-Goog-Visitor-Id"] = visitor;
    }

    let r = ns.post_json("https://www.youtube.com/youtubei/v1/player", body, hdrs, map("timeout_ms", 30000));
    if r.is_err() {
        return err(label + ": request failed: " + string(r.unwrap_err()));
    }
    let resp = r.unwrap();
    let st = int(resp["status"]);
    let p = json_parse(string(resp["body"]));
    if type_of(p) != "map" {
        return err(label + ": non-JSON response (HTTP " + string(st) + ")");
    }
    let pe = "";
    if p.has("playabilityStatus") {
        pe = playability_error(p["playabilityStatus"]);
    }
    if len(pe) > 0 {
        return err(label + ": " + pe);
    }
    let fs = formats_of(p, vid);
    if len(fs) == 0 {
        return err(label + ": no formats in the player response");
    }
    return ok(p);
}

/// Resolve playable formats through InnerTube, trying each client in order
/// and returning the first response that carries usable URLs.
///
/// The watch page's `visitorData` is passed along when available; the API
/// key is not needed on the /player endpoint.
fn resolve_via_innertube(page: string, vid: string, opts: map) {
    let visitor = quoted_value(page, "VISITOR_DATA");
    let reasons = list();
    for spec in client_specs() {
        let r = call_player(spec, vid, visitor, opts);
        if r.is_err() {
            reasons.push(string(r.unwrap_err()));
            continue;
        }
        let p = r.unwrap();
        let fs = formats_of(p, vid);
        if has_any_url(fs) {
            return ok(p);
        }
        let ciphered = count_ciphered(fs);
        reasons.push(string(spec["label"]) + ": " + string(len(fs)) + " formats, "
            + string(ciphered) + " ciphered, 0 plain URLs");
    }
    let joined = "";
    for line in reasons {
        if len(joined) > 0 {
            joined = joined + "; ";
        }
        joined = joined + string(line);
    }
    if len(joined) == 0 {
        return err("youtube: no InnerTube client produced formats for " + vid);
    }
    return err("youtube: could not resolve media URLs — " + joined);
}

/// Build the InfoDict from a parsed player response.
public fn info_from_player_response(pr: map, vid: string, webpage_url: string) {
    let pe = "";
    if pr.has("playabilityStatus") {
        pe = playability_error(pr["playabilityStatus"]);
    }
    if len(pe) > 0 {
        return err(pe);
    }
    return build_info(pr, vid, webpage_url, formats_of(pr, vid));
}

/// Assemble the InfoDict from metadata plus an already-resolved format list.
fn build_info(pr: map, vid: string, webpage_url: string, formats: list) {
    let title = vid;
    let author = "";
    let length = 0;
    let is_live = false;
    if pr.has("videoDetails") {
        let vd = pr["videoDetails"];
        if vd.has("title") {
            let t = string(vd["title"]).trim();
            if len(t) > 0 {
                title = t;
            }
        }
        if vd.has("author") {
            author = string(vd["author"]);
        }
        if vd.has("lengthSeconds") {
            length = int(string(vd["lengthSeconds"]));
        }
        if vd.has("isLiveContent") {
            is_live = bool(vd["isLiveContent"]);
        }
    }
    if len(formats) == 0 {
        return err("youtube: the player response carried no formats for " + vid
            + " (the video may be live-only, a premiere, or region-locked)");
    }

    let info = idm.info_new(vid, title, webpage_url);
    info["extractor"] = "youtube";
    info["formats"] = formats;
    info["is_live"] = is_live;
    if len(author) > 0 {
        info["uploader"] = author;
    }
    if length > 0 {
        info["duration"] = length;
    }
    info["ext"] = string(formats[0]["ext"]);
    return ok(info);
}

/// Extract InfoDicts for a YouTube URL.
public fn extract(url: string, opts: map) {
    let vid = video_id(url);
    if len(vid) == 0 {
        return err("youtube: could not find a video id in '" + url + "'");
    }
    let page_url = "https://www.youtube.com/watch?v=" + vid + "&bpctr=9999999999&has_verified=1";
    // caller headers/cookies first (a signed-in session is the reliable way
    // past the bot wall), then our browser defaults for anything unset
    let hdrs = dhttp.opt_headers(opts);
    if not hdrs.has("User-Agent") {
        hdrs["User-Agent"] = BROWSER_UA;
    }
    if not hdrs.has("Accept-Language") {
        hdrs["Accept-Language"] = "en-US,en;q=0.9";
    }
    if not hdrs.has("Cookie") {
        hdrs["Cookie"] = CONSENT_COOKIE;
    }
    let ropts = map("timeout_ms", 30000, "retries", 1);
    let r = ns.request("GET", page_url, hdrs, null, ropts);
    if r.is_err() {
        return err("youtube: cannot fetch the watch page: " + string(r.unwrap_err()));
    }
    let resp = r.unwrap();
    let st = 0;
    if resp.has("status") {
        st = int(resp["status"]);
    }
    if st != 200 {
        return err("youtube: watch page returned HTTP " + string(st) + " for " + vid);
    }
    let page = string(resp["body"]);
    let marker = page.index_of(PLAYER_MARKER);
    if marker < 0 {
        return err("youtube: the watch page carried no player response for " + vid
            + " (consent wall, or YouTube served a different page shape)");
    }
    let blob = json_object_at(page, marker);
    if len(blob) == 0 {
        return err("youtube: could not locate the player response JSON for " + vid);
    }
    let pr = json_parse(blob);
    if type_of(pr) != "map" {
        return err("youtube: player response JSON did not parse for " + vid);
    }
    let pe = "";
    if pr.has("playabilityStatus") {
        pe = playability_error(pr["playabilityStatus"]);
    }
    if len(pe) > 0 {
        return err(pe);
    }

    // The page response may carry formats with plain URLs, or formats whose
    // URLs are withheld (server-side ABR). Resolve through InnerTube when
    // the page gives no URL at all.
    let formats = formats_of(pr, vid);
    let innertube_err = "";
    if not has_any_url(formats) {
        let res = resolve_via_innertube(page, vid, opts);
        if res.is_ok() {
            pr = res.unwrap();
            formats = formats_of(pr, vid);
        } else {
            innertube_err = string(res.unwrap_err());
        }
    }
    if len(formats) == 0 {
        if len(innertube_err) > 0 {
            return err(innertube_err);
        }
        return err("youtube: no formats found for " + vid);
    }

    // No URL anywhere: say precisely which wall we hit.
    if not has_any_url(formats) {
        let ciphered = count_ciphered(formats);
        if ciphered > 0 {
            return err("youtube: all " + string(ciphered) + " formats are signature-ciphered; "
                + "the JS decipher harness is not wired into the engine yet");
        }
        if len(innertube_err) > 0 {
            return err(innertube_err);
        }
        return err("youtube: the response carried format metadata but no media URLs for " + vid
            + " (server-side ABR response); URL resolution needs the InnerTube player call");
    }

    let info = build_info(pr, vid, url, formats);
    if info.is_err() {
        return info;
    }
    return ok([info.unwrap()]);
}
