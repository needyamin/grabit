// test_live_direct.mt — LIVE direct-URL checks (skip-guarded):
// probe (HEAD + ranged-GET fallback), small buffered download, and the
// ffmpeg streaming downloader.

import "src/dl_http" as dhttp;
import "src/dl_ffmpeg" as dff;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn temp_path(name: string) -> string {
    let root = "/tmp";
    let v = env("TEMP");
    if v.is_some() {
        root = string(v.unwrap()).trim();
    }
    return root + "/" + name;
}

fn main() {
    let url = "https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4";
    let opts = map("quiet", true, "retries", 2);

    // 1. Probe: content type + length without downloading the body.
    let pr = dhttp.probe(url, opts);
    if pr.is_err() {
        println("SKIP test_live_direct: cannot reach test host: " + string(pr.unwrap_err()));
        return 0;
    }
    let p = pr.unwrap();
    check(string(p["content_type"]).contains("video"), "probe content_type contains video, got '" + string(p["content_type"]) + "'");
    check(int(p["length"]) > 100 * 1024, "probe length > 100 KB, got " + string(int(p["length"])));
    println("  [ok] probe: " + string(p["content_type"]) + ", " + string(int(p["length"])) + " bytes");

    // 2. Small buffered download.
    let small = temp_path("grabit-test-direct-small.mp4");
    let ds = dhttp.download_small(url, small, opts);
    if ds.is_err() {
        println("SKIP test_live_direct: download_small failed: " + string(ds.unwrap_err()));
        return 0;
    }
    let sm = ds.unwrap();
    check(int(sm["size"]) == int(p["length"]), "download_small size matches probe length");
    println("  [ok] download_small: " + string(int(sm["size"])) + " bytes (" + string(sm["content_type"]) + ")");

    // 3. ffmpeg streaming download (the large-file path).
    let out = temp_path("grabit-test-direct-ffmpeg.mp4");
    let dd = dff.download_direct(url, out, opts);
    if dd.is_err() {
        println("FAIL: download_direct: " + string(dd.unwrap_err()));
        return 1;
    }
    let dm = dd.unwrap();
    check(int(dm["size"]) > 100 * 1024, "download_direct size > 100 KB");
    check(float(dm["duration"]) > 5.0, "download_direct duration > 5s, got " + string(float(dm["duration"])));
    println("  [ok] download_direct: " + string(int(dm["size"])) + " bytes, " + string(float(dm["duration"])) + "s");

    try {
        file_delete(small);
        file_delete(out);
    } catch (_e) {
        // best effort
    }

    println("test_live_direct: all checks passed");
    return 0;
}
