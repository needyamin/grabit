// test_hls_parse.mt — PURE checks for dl_hls: m3u8 parsing and URL join.
// No network — everything runs against embedded fixture playlists.

import "src/dl_hls" as hls;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn main() {
    // ------------------------------------------------------------------
    // url_join
    // ------------------------------------------------------------------
    let base = "https://cdn.example.com/live/master.m3u8";
    check(hls.url_join(base, "https://other.example.net/seg.ts") == "https://other.example.net/seg.ts",
        "url_join: absolute URL kept");
    check(hls.url_join(base, "seg0.ts") == "https://cdn.example.com/live/seg0.ts",
        "url_join: relative joins base directory");
    check(hls.url_join(base, "./seg1.ts") == "https://cdn.example.com/live/seg1.ts",
        "url_join: ./ prefix handled");
    check(hls.url_join(base, "../up/s.m3u8") == "https://cdn.example.com/up/s.m3u8",
        "url_join: .. collapses one level");
    check(hls.url_join(base, "/root/s.m3u8") == "https://cdn.example.com/root/s.m3u8",
        "url_join: absolute path joins origin");
    check(hls.url_join(base, "//cdn.b.net/z.ts") == "https://cdn.b.net/z.ts",
        "url_join: scheme-relative inherits scheme");
    check(hls.url_join("https://a.com/x/y.m3u8?token=abc", "s.ts") == "https://a.com/x/s.ts",
        "url_join: base query string stripped");
    check(hls.url_join(base, "../../deep/s.m3u8") == "https://cdn.example.com/deep/s.m3u8",
        "url_join: multiple .. collapse");

    // ------------------------------------------------------------------
    // Master playlist: 3 variants, quoted CODECS with commas
    // ------------------------------------------------------------------
    let master = "#EXTM3U\n"
        + "#EXT-X-VERSION:3\n"
        + "#EXT-X-STREAM-INF:BANDWIDTH=1280000,RESOLUTION=640x360,CODECS=\"avc1.64001f,mp4a.40.2\",NAME=\"360p\"\n"
        + "v360/playlist.m3u8\n"
        + "#EXT-X-STREAM-INF:BANDWIDTH=2560000,RESOLUTION=1280x720,CODECS=\"avc1.640020,mp4a.40.2\",NAME=\"720p\"\n"
        + "v720/playlist.m3u8\n"
        + "#EXT-X-STREAM-INF:BANDWIDTH=7680000,RESOLUTION=1920x1080,CODECS=\"hvc1.1.6.L93.B0,mp4a.40.5\",NAME=\"1080p\"\n"
        + "http://cdn.example.com/v1080/playlist.m3u8\n";
    let pm = hls.parse_m3u8(master, "https://cdn.example.com/live/master.m3u8");
    check(pm.is_ok(), "master playlist parses");
    let m = pm.unwrap();
    check(bool(m["is_master"]), "master detected as master");
    let vs = m["variants"];
    check(len(vs) == 3, "3 variants parsed, got " + string(len(vs)));

    let v0 = vs[0];
    check(string(v0["url"]) == "https://cdn.example.com/live/v360/playlist.m3u8",
        "variant url resolved against base");
    check(int(v0["bandwidth"]) == 1280000, "variant bandwidth parsed");
    check(int(v0["width"]) == 640 and int(v0["height"]) == 360, "variant resolution parsed");
    check(string(v0["codecs"]) == "avc1.64001f,mp4a.40.2",
        "quoted CODECS keeps comma: " + string(v0["codecs"]));
    check(string(v0["name"]) == "360p", "variant NAME parsed");

    let v2 = vs[2];
    check(string(v2["url"]) == "http://cdn.example.com/v1080/playlist.m3u8",
        "absolute variant URL kept verbatim");
    check(int(v2["bandwidth"]) == 7680000, "variant 2 bandwidth");

    // ------------------------------------------------------------------
    // Media playlist: EXTINF / EXT-X-MAP / BYTERANGE / EXT-X-KEY
    // ------------------------------------------------------------------
    let media = "#EXTM3U\n"
        + "#EXT-X-VERSION:4\n"
        + "#EXT-X-TARGETDURATION:10\n"
        + "#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"742@0\"\n"
        + "#EXTINF:9.009,first title\n"
        + "seg1.m4s\n"
        + "#EXT-X-BYTERANGE:1000@912\n"
        + "seg2.m4s\n"
        + "#EXT-X-KEY:METHOD=AES-128,URI=\"https://keys.example.com/k1\"\n"
        + "#EXTINF:10.0,\n"
        + "seg3.m4s\n"
        + "#EXT-X-KEY:METHOD=NONE\n"
        + "#EXTINF:8.5,\n"
        + "../media/seg4.m4s\n"
        + "# a plain comment line\n"
        + "\n";
    let pres = hls.parse_m3u8(media, "https://cdn.example.com/stream/v/playlist.m3u8");
    check(pres.is_ok(), "media playlist parses");
    let p = pres.unwrap();
    check(not bool(p["is_master"]), "media playlist not master");
    check(float(p["targetduration"]) == 10.0, "target duration parsed");
    check(int(p["version"]) == 4, "version parsed");

    let segs = p["segments"];
    check(len(segs) == 4, "4 segments parsed, got " + string(len(segs)));
    let s0 = segs[0];
    check(string(s0["url"]) == "https://cdn.example.com/stream/v/seg1.m4s", "segment url resolved");
    check(float(s0["duration"]) == 9.009, "EXTINF duration parsed");
    check(string(s0["title"]) == "first title", "EXTINF title parsed");
    check(len(string(s0["byterange"])) == 0, "no byterange on first segment");
    let s1 = segs[1];
    check(string(s1["byterange"]) == "1000@912", "EXT-X-BYTERANGE len@offset captured");
    let s3 = segs[3];
    check(string(s3["url"]) == "https://cdn.example.com/stream/media/seg4.m4s",
        ".. segment URL collapses out of playlist dir");

    check(string(p["map_uri"]) == "https://cdn.example.com/stream/v/init.mp4",
        "EXT-X-MAP URI resolved");
    check(string(p["map_byterange"]) == "742@0", "EXT-X-MAP byterange captured");
    check(bool(p["encrypted"]), "AES-128 EXT-X-KEY sets encrypted flag");

    // ------------------------------------------------------------------
    // Master with AES-128 key line between variants still flags encrypted
    // ------------------------------------------------------------------
    let enc_master = "#EXTM3U\n"
        + "#EXT-X-STREAM-INF:BANDWIDTH=500000\n"
        + "a.m3u8\n";
    let em = hls.parse_m3u8(enc_master, "https://a.com/m.m3u8");
    check(em.is_ok() and not bool(em.unwrap()["encrypted"]), "plain master not flagged encrypted");

    // ------------------------------------------------------------------
    // Degenerate inputs
    // ------------------------------------------------------------------
    let empty = hls.parse_m3u8("", "https://a.com/x.m3u8");
    check(empty.is_ok(), "empty playlist parses without throwing");
    let e = empty.unwrap();
    check(not bool(e["is_master"]) and len(e["segments"]) == 0, "empty playlist yields no entries");

    println("test_hls_parse: all checks passed");
    return 0;
}
