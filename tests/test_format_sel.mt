// test_format_sel.mt — checks for the -f expression engine (offline).
import "src/info_dict" as idm;
import "src/format_sel" as fs;
import "src/errors" as errs;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

/// Fixture: 3 video formats (heights 1080/720/360, plus tbrs) and 2
/// audio-only formats, built via the shared data-model contract.
fn fixture() -> list {
    let v1080 = idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_new("137", "https://a.com/137", "mp4", "https"), "vcodec", "avc1"), "height", 1080), "width", 1920), "tbr", 4000.0);
    let v720 = idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_new("136", "https://a.com/136", "mp4", "https"), "vcodec", "avc1"), "height", 720), "width", 1280), "tbr", 2000.0);
    let v360 = idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_new("135", "https://a.com/135", "mp4", "https"), "vcodec", "avc1"), "height", 360), "width", 640), "tbr", 800.0);
    let a128 = idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_new("140", "https://a.com/140", "m4a", "https"), "acodec", "mp4a"), "abr", 128.0), "vcodec", "none"), "tbr", 128.0);
    let a64 = idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_new("139", "https://a.com/139", "m4a", "https"), "acodec", "mp4a"), "abr", 64.0), "vcodec", "none"), "tbr", 64.0);
    return [v1080, v720, v360, a128, a64];
}

fn video_only() -> list {
    let v = idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_set(idm.fmt_new("22", "https://a.com/22", "mp4", "https"), "vcodec", "vp8"), "height", 720), "width", 1280), "tbr", 1000.0);
    return [v];
}

fn main() {
    let formats = fixture();

    // "b" picks the highest-tbr format (4000 kbps video 137)
    let rb = fs.select_format(formats, "b");
    check(rb.is_ok(), "select b ok");
    check(rb.unwrap()["merge"] == false, "select b not a merge");
    check(string(rb.unwrap()["format"]["format_id"]) == "137", "select b picks 137");

    // "best" alias
    check(string(fs.select_format(formats, "best").unwrap()["format"]["format_id"]) == "137", "select best alias");

    // "bv" picks best height (1080)
    let rv = fs.select_format(formats, "bv");
    check(rv.is_ok() and string(rv.unwrap()["format"]["format_id"]) == "137", "select bv picks 1080p");

    // "ba" picks best abr (128)
    let ra = fs.select_format(formats, "ba");
    check(ra.is_ok() and string(ra.unwrap()["format"]["format_id"]) == "140", "select ba picks 128k");

    // "bv+ba" returns a merge with the correct picks
    let rm = fs.select_format(formats, "bv+ba");
    check(rm.is_ok(), "select bv+ba ok");
    check(rm.unwrap()["merge"] == true, "bv+ba is a merge");
    check(string(rm.unwrap()["video"]["format_id"]) == "137", "merge video is 137");
    check(string(rm.unwrap()["audio"]["format_id"]) == "140", "merge audio is 140");

    // "worst" picks the min positive tbr (64 kbps audio 139)
    let rw = fs.select_format(formats, "worst");
    check(rw.is_ok() and string(rw.unwrap()["format"]["format_id"]) == "139", "select worst picks 64k");

    // fallback: unknown token errs, then "b" is used
    let rf = fs.select_format(formats, "nope/b");
    check(rf.is_ok() and string(rf.unwrap()["format"]["format_id"]) == "137", "fallback nope/b uses b");

    // plain unknown token with no fallback errs
    check(fs.select_format(formats, "nope").is_err(), "unknown token errs");
    check(errs.reason(fs.select_format(formats, "nope")).contains("not found"), "unknown token message");

    // bv when only video formats exist
    let rvv = fs.select_format(video_only(), "bv");
    check(rvv.is_ok() and string(rvv.unwrap()["format"]["format_id"]) == "22", "bv on video-only fixture");
    // ba on video-only fixture yields nothing -> not found error
    check(fs.select_format(video_only(), "ba").is_err(), "ba on video-only errs");

    // bv+ba on video-only fixture errs (no audio stream)
    let rmb = fs.select_format(video_only(), "bv+ba");
    check(rmb.is_err(), "bv+ba on video-only errs");
    check(errs.reason(rmb).contains("needs an audio stream"), "bv+ba missing audio message");

    // unsupported square-bracket filter errs with an actionable message
    let ru = fs.select_format(formats, "[height<=720]");
    check(ru.is_err(), "unsupported filter errs");
    check(errs.reason(ru).contains("not supported in grabit v0.1.0"), "unsupported message mentions v0.1.0");
    check(errs.reason(ru).contains("supported: b, bv, ba, bv+ba, worst"), "unsupported message lists grammar");

    // unsupported grouping stops fallback
    check(fs.select_format(formats, "nope/(bv+ba)").is_err(), "unsupported grouping errs");

    // empty formats errs
    check(fs.select_format([], "b").is_err(), "empty formats errs");
    check(errs.reason(fs.select_format([], "b")).contains("no formats"), "empty formats message");

    // empty expression errs
    check(fs.select_format(formats, "").is_err(), "empty expression errs");

    // ------------------------------------------------------------------
    // fmt helpers: no float artifacts
    // ------------------------------------------------------------------
    check(fs.fmt_num(1152.0) == "1152", "fmt_num whole");
    check(fs.fmt_num(233.5) == "233.5", "fmt_num one decimal");
    check(fs.fmt_num(29.97) == "29.97", "fmt_num two decimals");
    check(fs.fmt_num(0.0) == "0", "fmt_num zero");
    check(fs.fmt_num(12.345) == "12.345", "fmt_num three decimals");

    check(fs.human_size(0) == "", "human_size unknown");
    check(fs.human_size(512) == "512B", "human_size bytes");
    check(fs.human_size(2048) == "2.00KiB", "human_size KiB");
    check(fs.human_size(2621440) == "2.50MiB", "human_size MiB");

    // ------------------------------------------------------------------
    // list_formats: -F style table
    // ------------------------------------------------------------------
    let f2 = idm.fmt_set(fixture()[0], "filesize", 2621440);
    let table = fs.list_formats([f2, fixture()[3]]);
    check(table.contains("format code"), "table has header");
    check(table.contains("137"), "table row id");
    check(table.contains("2.50MiB"), "table human filesize");
    check(table.contains("audio only"), "table audio-only resolution");
    // sorted tbr desc: 137's row appears before 140's
    check(table.index_of("137") < table.index_of("140"), "table sorted tbr desc");

    println("test_format_sel: ok");
}
