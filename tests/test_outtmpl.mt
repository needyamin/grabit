// test_outtmpl.mt — checks for the -o output template engine (offline).
import "src/info_dict" as idm;
import "src/outtmpl" as ot;
import "src/errors" as errs;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn fixture_info() -> map {
    let info = idm.info_new("abc123", "My Cool Video", "https://a.com/watch?v=abc123");
    let f = idm.fmt_set(idm.fmt_new("137", "https://a.com/137", "mp4", "https"), "height", 1080);
    info["formats"] = [f];
    return info;
}

fn main() {
    let info = fixture_info();
    let chosen = map("merge", false, "format", info["formats"][0]);

    // default template (tmpl "" -> "%(title)s [%(id)s].%(ext)s")
    let rd = ot.render("", info, chosen, "");
    check(rd.is_ok(), "default render ok");
    check(string(rd.unwrap()) == "My Cool Video [abc123].mp4", "default template render");
    check(ot.DEFAULT_TMPL == "%(title)s [%(id)s].%(ext)s", "DEFAULT_TMPL constant");

    // explicit fields
    let r1 = ot.render("%(extractor)s-%(format_id)s.%(ext)s", info, chosen, "");
    check(string(r1.unwrap()) == "generic-137.mp4", "extractor/format_id/ext fields");

    // ext resolution: override wins over chosen format ext
    let r2 = ot.render("%(title)s.%(ext)s", info, chosen, "mkv");
    check(string(r2.unwrap()) == "My Cool Video.mkv", "ext override wins");
    // ext from chosen format when no override
    let alt_info = fixture_info();
    let alt_fmt = idm.fmt_set(idm.fmt_new("140", "https://a.com/140", "m4a", "https"), "vcodec", "none");
    let alt_chosen = map("merge", false, "format", alt_fmt);
    let r3 = ot.render("%(id)s.%(ext)s", alt_info, alt_chosen, "");
    check(string(r3.unwrap()) == "abc123.m4a", "ext from chosen format");
    // ext from info when chosen is null
    let r4 = ot.render("%(id)s.%(ext)s", info, null, "");
    check(string(r4.unwrap()) == "abc123.mp4", "ext from info when chosen null");

    // format_id from a merge selection ("video+audio")
    let merge_chosen = map("merge", true, "video", info["formats"][0], "audio", alt_fmt);
    let r5 = ot.render("%(format_id)s", info, merge_chosen, "");
    check(string(r5.unwrap()) == "137+140", "merge format_id joined");

    // sanitize: forbidden chars become underscores
    let bad = idm.info_new("x", "a<b>:c?.d", "https://a.com/");
    let r6 = ot.render("%(title)s", bad, null, "");
    check(string(r6.unwrap()) == "a_b__c_.d", "sanitize forbidden chars");

    // sanitize: trailing dots and spaces trimmed
    let trail = idm.info_new("x", "name. ", "https://a.com/");
    let r7 = ot.render("%(title)s", trail, null, "");
    check(string(r7.unwrap()) == "name", "trailing dots/spaces trimmed");

    // unknown field errs with the supported list
    let ru = ot.render("%(duration)s", info, null, "");
    check(ru.is_err(), "unknown field errs");
    check(errs.reason(ru).contains("duration"), "unknown field message names the field");
    check(errs.reason(ru).contains("title, id, ext, extractor, format_id"), "unknown field lists supported fields");

    // unsupported conversion character errs
    let rc = ot.render("%(title)d", info, null, "");
    check(rc.is_err(), "non-s conversion errs");

    // unclosed paren errs
    check(ot.render("%(title", info, null, "").is_err(), "unclosed paren errs");

    // %% escape renders a literal percent
    let rp = ot.render("100%% %(title)s.%(ext)s", info, chosen, "");
    check(string(rp.unwrap()) == "100% My Cool Video.mp4", "%% escape");

    // length cap at 180
    let long_title = "";
    let i = 0;
    while i < 200 {
        long_title = long_title + "x";
        i = i + 1;
    }
    let big = idm.info_new("x", long_title, "https://a.com/");
    let rl = ot.render("%(title)s", big, null, "");
    check(string(rl.unwrap()).len() == 180, "length capped at 180");

    // ------------------------------------------------------------------
    // directory support: literal separators split dir (unsanitized) from
    // filename (sanitized); field values can never introduce separators
    // ------------------------------------------------------------------
    let rd1 = ot.render("C:/Temp/dir/grabit-smoke.%(ext)s", info, chosen, "");
    check(string(rd1.unwrap()) == "C:/Temp/dir/grabit-smoke.mp4", "dir prefix preserved");
    let rd2 = ot.render("C:\\Temp\\dir\\grabit-smoke.%(ext)s", info, chosen, "");
    check(string(rd2.unwrap()) == "C:\\Temp\\dir\\grabit-smoke.mp4", "backslash dir prefix preserved");
    let slashy = idm.info_new("y", "AC/DC Live", "https://a.com/");
    let rd3 = ot.render("%(title)s.%(ext)s", slashy, null, "");
    check(string(rd3.unwrap()) == "AC_DC Live.mp4", "field slash cannot create a directory");
    let rd4 = ot.render("%(extractor)s/%(title)s.%(ext)s", slashy, null, "");
    check(string(rd4.unwrap()) == "generic/AC_DC Live.mp4", "field-based directory from literal template");
    check(ot.render("C:/Temp/", info, null, "").is_err(), "template ending in separator errs");

    println("test_outtmpl: ok");
}
