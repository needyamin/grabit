// test_live_hls.mt — LIVE end-to-end HLS downloads (skip-guarded).
//
// If the network or the test host is unreachable, the test prints SKIP and
// exits 0 instead of failing. Assertions: output exists, size > 100 KB,
// ffprobe sees a video stream with duration > 5 s.

import "src/dl_http" as dhttp;
import "src/dl_hls" as hls;
import "src/dl_ffmpeg" as dff;
import "ffmpeg/lib" as ff;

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

fn assert_video_output(path: string, min_size: int, min_duration: float, what: string) {
    let fs = file_size(path);
    check(fs.is_ok(), what + ": output file exists (" + path + ")");
    let size = int(fs.unwrap());
    check(size > min_size, what + ": size " + string(size) + " > " + string(min_size));
    let info = ff.media_info(path);
    check(info.is_ok(), what + ": ffprobe succeeds");
    let mi = info.unwrap();
    let dur = float(mi["duration"]);
    check(dur > min_duration, what + ": duration " + ff.fstr(dur, 1) + "s > " + ff.fstr(min_duration, 1) + "s");
    let streams = mi["streams"];
    let has_video = false;
    let i = 0;
    while i < len(streams) {
        if string(streams[i]["codec_type"]) == "video" {
            has_video = true;
            i = len(streams);
        }
        i += 1;
    }
    check(has_video, what + ": ffprobe reports a video stream");
    println("  [ok] " + what + ": " + ff.fstr(float(size) / 1048576.0, 2) + " MB, " + ff.fstr(dur, 1) + "s");
}

fn main() {
    // ---------------------------------------------------------------
    // Case 1: TS master playlist (Apple bipbop) — native segment
    // download + ffmpeg concat demuxer, capped at 4 segments.
    // ---------------------------------------------------------------
    let bipbop = "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8";
    let opts = map(
        "quiet", true,
        "max_segments", 4,
        "concurrency", 4,
        "retries", 2
    );
    let pr = dhttp.probe(bipbop, opts);
    if pr.is_err() {
        println("SKIP test_live_hls (TS case): cannot reach test host: " + string(pr.unwrap_err()));
        return 0;
    }

    let mf = hls.parse_master_url(bipbop, opts);
    if mf.is_err() {
        println("SKIP test_live_hls (TS case): master fetch failed: " + string(mf.unwrap_err()));
        return 0;
    }
    let formats = mf.unwrap();
    check(len(formats) >= 3, "bipbop master exposes >= 3 variant formats");
    check(string(formats[0]["protocol"]) == "hls", "formats carry protocol hls");
    check(len(string(formats[0]["manifest_url"])) > 0, "formats carry manifest_url");
    println("  [ok] parse_master_url: " + string(len(formats)) + " variants");

    let out1 = temp_path("grabit-test-hls-ts.mp4");
    let r1 = hls.fetch_hls(bipbop, out1, opts);
    if r1.is_err() {
        println("FAIL: fetch_hls TS case: " + string(r1.unwrap_err()));
        return 1;
    }
    let m1 = r1.unwrap();
    check(int(m1["segments"]) == 4, "payload segments == 4, got " + string(int(m1["segments"])));
    assert_video_output(out1, 100 * 1024, 5.0, "HLS TS native-concat");
    println("  [ok] engine=" + string(m1["engine"]));

    // ---------------------------------------------------------------
    // Case 2: fMP4 master (EXT-X-MAP, mux tears-of-steel) — ffmpeg
    // direct mode, capped at ~12 s by -t.
    // ---------------------------------------------------------------
    let fmp4 = "https://test-streams.mux.dev/tos_ismc/main.m3u8";
    let pr2 = dhttp.probe(fmp4, opts);
    if pr2.is_err() {
        println("NOTE: fMP4 test stream unreachable, skipping fMP4 case: " + string(pr2.unwrap_err()));
    } else {
        let out2 = temp_path("grabit-test-hls-fmp4.mp4");
        let opts2 = map("quiet", true, "max_duration", 12);
        let r2 = hls.fetch_hls(fmp4, out2, opts2);
        if r2.is_err() {
            println("FAIL: fetch_hls fMP4 case: " + string(r2.unwrap_err()));
            return 1;
        }
        let m2 = r2.unwrap();
        check(string(m2["engine"]) == "ffmpeg", "fMP4 case runs ffmpeg direct mode, got " + string(m2["engine"]));
        assert_video_output(out2, 100 * 1024, 5.0, "HLS fMP4 ffmpeg-direct");
    }

    // cleanup
    try {
        file_delete(temp_path("grabit-test-hls-ts.mp4"));
        file_delete(temp_path("grabit-test-hls-fmp4.mp4"));
    } catch (_e) {
        // best effort
    }

    println("test_live_hls: all checks passed");
    return 0;
}
