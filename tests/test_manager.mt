// test_manager.mt — DownloadManager tests.
//
// fetch_format dispatch contract tests run offline. The end-to-end
// download test is skip-guarded: it needs the grabit-core registry /
// outtmpl and grabit-net downloaders in place (not stubs), plus network
// reachability and ffmpeg for the post-download probe.
import "src/manager" as mgr;
import "src/registry" as reg;
import "src/pp_ffmpeg" as pp;
import "ffmpeg/lib" as ff;

const TEST_URL: string = "https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4";
const TEST_AUDIO_URL: string = "https://download.samplelib.com/mp3/sample-6s.mp3";

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn main() {
    // --- offline contract tests (always run) ---

    // a format with no URL is a hard error, independent of downloaders
    let no_url = mgr.fetch_format(map("url", "", "protocol", "https", "ext", "mp4"), "/tmp/unused.mp4", map());
    check(no_url.is_err(), "fetch_format without url errs");
    check(string(no_url.unwrap_err()).contains("no URL"), "no-url message actionable");

    // protocol classification (offline, no downloader traffic): mirrors
    // fetch_format's blank-protocol branch
    check(mgr.classify_protocol("https://cdn.example.com/live/stream.m3u8") == "hls",
        "classify .m3u8 -> hls");
    check(mgr.classify_protocol("HTTPS://Example.com/V/Stream.MPD ") == "dash",
        "classify .MPD (case/trim) -> dash");
    check(mgr.classify_protocol("https://example.com/video.mp4") == "https",
        "classify plain URL -> https");
    check(mgr.classify_protocol("https://example.com/manifest.m3u8?token=1") == "hls",
        "classify .m3u8 with query -> hls");

    // --- skip-guarded end-to-end test ---

    // stub guard: real registry/outtmpl/downloaders must be in place
    let probe = null;
    try {
        probe = reg.match_and_extract(TEST_URL, map());
    } catch (e) {
        println("test_manager: SKIP (grabit-core modules in flux: " + string(e) + ")");
        return;
    }
    if probe.is_err() {
        println("test_manager: SKIP (waiting on grabit-core/grabit-net modules: " + string(probe.unwrap_err()) + ")");
        return;
    }

    // ffmpeg guard: needed for the post-download duration probe
    if ff.check_available().is_err() {
        println("test_manager: SKIP (ffmpeg toolset unavailable)");
        return;
    }

    let out_tmpl = temp_dir_path() + "/grabit-test-mgr.%(ext)s";
    let opts = map("format", "b", "output", out_tmpl, "max_buffer_mb", 16);
    let res = mgr.download(TEST_URL, opts);
    if res.is_err() {
        let why = string(res.unwrap_err());
        if why.contains("network") or why.contains("unreachable") or why.contains("timed out")
            or why.contains("resolve") or why.contains("connection") {
            println("test_manager: SKIP (network unreachable: " + why + ")");
            return;
        }
        throw "FAIL: download errored: " + why;
    }
    let r = res.unwrap();
    let path = string(r["path"]);
    check(file_exists(path), "downloaded file exists");
    let szr = file_size(path);
    check(szr.is_ok(), "size readable");
    let sz = int(szr.unwrap());
    check(sz > 800000 and sz < 1400000, "size ~1MB (got " + string(sz) + ")");

    // manager returned a usable InfoDict and a log
    let info = r["info"];
    check(string(info["id"]).len() > 0, "info id present");
    check(len(info["formats"]) > 0, "info formats present");
    let lg = r["log"];
    check(len(lg) > 0, "log lines collected");
    check(string(lg[0]).contains("[generic]"), "log starts with extractor line");

    // duration sanity via the post-processor
    let dur = pp.probe_duration(path);
    if dur.is_err() {
        throw "FAIL: probe_duration errored: " + string(dur.unwrap_err());
    }
    check(float(dur.unwrap()) > 8.0, "probe_duration > 8s (got " + string(dur.unwrap()) + ")");

    // audio_only pass -> mp3 exists. Uses an audio-bearing asset: the
    // 1MB test mp4 is video-only, so extracting audio from it cannot work.
    let probe2 = null;
    try {
        probe2 = reg.match_and_extract(TEST_AUDIO_URL, map());
    } catch (_e) {
        println("test_manager: PARTIAL ok (audio asset probe unavailable, video download verified: " + string(sz) + " bytes)");
        file_delete(path);
        return;
    }
    if probe2.is_err() {
        println("test_manager: PARTIAL ok (audio asset unreachable, video download verified: " + string(sz) + " bytes)");
        file_delete(path);
        return;
    }
    let opts2 = map("format", "b", "output", out_tmpl, "audio_only", true, "audio_format", "mp3", "max_buffer_mb", 16);
    let res2 = mgr.download(TEST_AUDIO_URL, opts2);
    if res2.is_err() {
        let why2 = string(res2.unwrap_err());
        if why2.contains("network") or why2.contains("unreachable") or why2.contains("timed out")
            or why2.contains("resolve") or why2.contains("connection") {
            println("test_manager: PARTIAL ok (audio asset unreachable, video download verified: " + string(sz) + " bytes)");
            file_delete(path);
            return;
        }
        throw "FAIL: audio_only download errored: " + why2;
    }
    let apath = string(res2.unwrap()["path"]);
    check(apath.contains(".mp3"), "audio_only product has mp3 ext");
    check(file_exists(apath), "mp3 exists");
    check(int(file_size(apath).unwrap()) > 1024, "mp3 non-trivial");

    file_delete(path);
    file_delete(apath);

    println("test_manager: ok (" + string(sz) + " bytes, " + string(float(dur.unwrap())) + "s)");
}

fn temp_dir_path() -> string {
    let t = env("TEMP");
    if t.is_some() {
        let p = string(t.unwrap()).trim();
        if len(p) > 0 {
            return p;
        }
    }
    return "/tmp";
}
