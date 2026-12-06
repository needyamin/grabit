// test_youtube_parse.mt — YouTube extractor checks (offline).
//
// The fixture is a real `ytInitialPlayerResponse` captured from
// youtube.com/watch?v=ghajr4DFmSY (26 adaptive formats, 2160p VP9 down to
// 48k opus). No network here: this locks down URL matching, the balanced
// JSON extractor, mimeType -> codec/ext mapping and the playability error
// path, which is where the actionable messages live.

import "src/extractors_youtube" as yt;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

const FIXTURE: string = "tests/fixtures/youtube/player_response.json";

fn main() {
    // --- URL matching ---------------------------------------------------
    check(yt.matches("https://www.youtube.com/watch?v=ghajr4DFmSY"), "watch url matches");
    check(yt.matches("https://youtu.be/ghajr4DFmSY"), "youtu.be matches");
    check(yt.matches("https://m.youtube.com/watch?v=ghajr4DFmSY"), "mobile host matches");
    check(yt.matches("https://music.youtube.com/watch?v=ghajr4DFmSY"), "music host matches");
    check(not yt.matches("https://vimeo.com/12345"), "vimeo does not match");
    check(not yt.matches("https://notyoutube.com/watch?v=ghajr4DFmSY"), "lookalike host does not match");
    check(not yt.matches("https://example.com/youtube.com/watch?v=x"), "path is not a host");

    // --- video id extraction -------------------------------------------
    check(yt.video_id("https://www.youtube.com/watch?v=ghajr4DFmSY") == "ghajr4DFmSY", "watch id");
    check(yt.video_id("https://www.youtube.com/watch?v=ghajr4DFmSY&list=RDMMiCQ1MfeI2d0&index=8") == "ghajr4DFmSY", "watch id with playlist params");
    check(yt.video_id("https://youtu.be/ghajr4DFmSY") == "ghajr4DFmSY", "short id");
    check(yt.video_id("https://youtu.be/ghajr4DFmSY?t=42") == "ghajr4DFmSY", "short id with time");
    check(yt.video_id("https://www.youtube.com/shorts/ghajr4DFmSY") == "ghajr4DFmSY", "shorts id");
    check(yt.video_id("https://www.youtube.com/embed/ghajr4DFmSY") == "ghajr4DFmSY", "embed id");
    check(yt.video_id("https://www.youtube.com/live/ghajr4DFmSY") == "ghajr4DFmSY", "live id");
    check(yt.video_id("https://www.youtube.com/@somechannel") == "", "channel url has no id");
    check(yt.video_id("https://www.youtube.com/watch?v=short") == "", "short id rejected");

    // --- balanced JSON extractor ---------------------------------------
    let tricky = "var x = {\"a\":{\"b\":\"}}{escaped\\\"}\"},\"c\":[1,2]}; tail";
    let got = yt.json_object_at(tricky, 0);
    check(got == "{\"a\":{\"b\":\"}}{escaped\\\"}\"},\"c\":[1,2]}", "brace matcher survives braces in strings, got: " + got);
    check(yt.json_object_at("no json here", 0) == "", "no brace -> empty");
    check(yt.json_object_at("{}", 0) == "{}", "empty object");
    check(yt.json_object_at("", 0) == "", "empty input");

    // --- real fixture: format table ------------------------------------
    let raw = read_file(FIXTURE);
    check(raw.is_ok(), "fixture readable");
    let pr = json_parse(string(raw.unwrap()));
    check(type_of(pr) == "map", "fixture parses as a map");

    let info = yt.info_from_player_response(pr, "ghajr4DFmSY", "https://www.youtube.com/watch?v=ghajr4DFmSY");
    let why = "";
    if info.is_err() {
        why = string(info.unwrap_err());
    }
    check(info.is_ok(), "fixture extracts: " + why);
    let i = info.unwrap();

    check(string(i["id"]) == "ghajr4DFmSY", "info id");
    check(string(i["extractor"]) == "youtube", "info extractor");
    check(string(i["title"]).contains("Maheya"), "info title from videoDetails");
    check(int(i["duration"]) == 249, "info duration");
    check(i["is_live"] == false, "info is_live false");

    let formats = i["formats"];
    check(len(formats) == 26, "26 formats, got " + string(len(formats)));

    // every format must carry a format_id (itag) and a real ext
    let seen_video = 0;
    let seen_audio = 0;
    let seen_2160 = 0;
    for f in formats {
        check(len(string(f["format_id"])) > 0, "format has an itag id");
        check(len(string(f["ext"])) > 0, "format has an ext");
        if string(f["vcodec"]) == "none" {
            seen_audio += 1;
            check(len(string(f["acodec"])) > 0, "audio format has acodec");
            check(string(f["ext"]) == "m4a" or string(f["ext"]) == "webm", "audio ext is m4a/webm, got " + string(f["ext"]));
        } else {
            seen_video += 1;
            check(len(string(f["vcodec"])) > 0, "video format has vcodec");
            check(int(f["height"]) > 0, "video format has height");
            if int(f["height"]) == 2160 {
                seen_2160 += 1;
            }
        }
    }
    check(seen_video > 0, "has video formats");
    check(seen_audio > 0, "has audio formats");
    check(seen_2160 > 0, "has the 2160p video format");

    // the 4K VP9 entry: webm + vp9 + a filesize
    let found_4k = false;
    for f in formats {
        if string(f["format_id"]) == "313" {
            found_4k = true;
            check(string(f["ext"]) == "webm", "itag 313 is webm, got " + string(f["ext"]));
            check(string(f["vcodec"]) == "vp9", "itag 313 vcodec vp9, got " + string(f["vcodec"]));
            check(int(f["filesize"]) > 100000000, "itag 313 filesize from contentLength, got " + string(int(f["filesize"])));
            check(float(f["fps"]) == 25.0, "itag 313 fps 25");
        }
    }
    check(found_4k, "itag 313 present");

    // --- playability failure carries an actionable hint ------------------
    let blocked = map("playabilityStatus", map("status", "LOGIN_REQUIRED", "reason", "Sign in to confirm you're not a bot"));
    let err_info = yt.info_from_player_response(blocked, "ghajr4DFmSY", "https://www.youtube.com/watch?v=ghajr4DFmSY");
    check(err_info.is_err(), "blocked response errs");
    let msg = string(err_info.unwrap_err());
    check(msg.contains("LOGIN_REQUIRED"), "error names the status");
    check(msg.contains("not a bot"), "error keeps YouTube's reason");
    check(msg.contains("VPN"), "error suggests the VPN cause");
    check(msg.contains("--cookies"), "error suggests cookies");

    // no formats at all -> actionable error, not a crash
    let empty = map("playabilityStatus", map("status", "OK"), "streamingData", map());
    let err_empty = yt.info_from_player_response(empty, "ghajr4DFmSY", "u");
    check(err_empty.is_err(), "no formats errs");
    check(string(err_empty.unwrap_err()).contains("no formats"), "no-formats message");

    println("test_youtube_parse: ok (26 formats: " + string(seen_video) + " video, " + string(seen_audio) + " audio)");
}
