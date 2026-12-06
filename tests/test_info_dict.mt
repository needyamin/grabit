// test_info_dict.mt — hardware-independent checks for the data model.
import "src/info_dict" as idm;
import "src/errors" as errs;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn main() {
    // fmt_new: contract defaults
    let f = idm.fmt_new("137", "https://a.com/v.mp4", "mp4", "https");
    check(string(f["format_id"]) == "137", "fmt_new format_id");
    check(string(f["url"]) == "https://a.com/v.mp4", "fmt_new url");
    check(string(f["ext"]) == "mp4", "fmt_new ext");
    check(string(f["protocol"]) == "https", "fmt_new protocol");
    check(string(f["vcodec"]) == "" and string(f["acodec"]) == "", "fmt_new codecs default empty");
    check(int(f["width"]) == 0 and int(f["height"]) == 0, "fmt_new dims default 0");
    check(float(f["fps"]) == 0.0 and float(f["tbr"]) == 0.0, "fmt_new fps/tbr default 0");
    check(float(f["vbr"]) == 0.0 and float(f["abr"]) == 0.0, "fmt_new vbr/abr default 0");
    check(int(f["filesize"]) == 0, "fmt_new filesize default 0");
    check(string(f["manifest_url"]) == "" and string(f["lang"]) == "", "fmt_new manifest/lang default empty");

    // fmt_set: returns the same map, mutated
    let f2 = idm.fmt_set(idm.fmt_new("140", "https://a.com/a.m4a", "m4a", "https"), "abr", 128.0);
    check(string(f2["format_id"]) == "140" and float(f2["abr"]) == 128.0, "fmt_set sets and returns");

    // info_new: contract defaults
    let info = idm.info_new("abc123", "My Video", "https://a.com/watch?v=abc123");
    check(string(info["id"]) == "abc123", "info_new id");
    check(string(info["title"]) == "My Video", "info_new title");
    check(string(info["webpage_url"]) == "https://a.com/watch?v=abc123", "info_new webpage_url");
    check(string(info["extractor"]) == "generic", "info_new extractor default generic");
    check(string(info["ext"]) == "mp4", "info_new ext default mp4");
    check(len(info["formats"]) == 0, "info_new formats default empty list");
    check(info["is_live"] == false, "info_new is_live default false");
    check(int(info["n_entries"]) == 1, "info_new n_entries default 1");

    // num_of: numeric coercion, non-numeric -> 0.0
    check(idm.num_of(5) == 5.0, "num_of int");
    check(idm.num_of(2.5) == 2.5, "num_of float");
    check(idm.num_of("x") == 0.0, "num_of string is 0");
    check(idm.num_of(null) == 0.0, "num_of null is 0");

    // best_of: max numeric key, zeros eligible, empty -> null
    check(idm.best_of([], "tbr") == null, "best_of empty is null");
    let fa = idm.fmt_set(idm.fmt_new("a", "u", "mp4", "https"), "tbr", 500.0);
    let fb = idm.fmt_set(idm.fmt_new("b", "u", "mp4", "https"), "tbr", 1500.0);
    let fc = idm.fmt_set(idm.fmt_new("c", "u", "mp4", "https"), "tbr", 1000.0);
    check(string(idm.best_of([fa, fb, fc], "tbr")["format_id"]) == "b", "best_of max tbr");
    let fz = idm.fmt_new("z", "u", "mp4", "https"); // tbr 0
    check(string(idm.best_of([fz], "tbr")["format_id"]) == "z", "best_of zero still eligible");
    check(string(idm.best_of([fz, fa], "tbr")["format_id"]) == "a", "best_of zero loses to nonzero");

    // validate: happy path
    let good = idm.info_new("id1", "Title", "https://a.com/");
    good["formats"] = [idm.fmt_new("f1", "https://a.com/media", "mp4", "https")];
    check(idm.validate(good).is_ok(), "validate good info ok");
    check(string(idm.validate(good).unwrap()["id"]) == "id1", "validate returns the info dict");

    // validate: empty title errs
    let bad_title = idm.info_new("id2", "", "https://a.com/");
    bad_title["formats"] = [idm.fmt_new("f1", "https://a.com/media", "mp4", "https")];
    check(idm.validate(bad_title).is_err(), "validate empty title errs");
    check(errs.reason(idm.validate(bad_title)).contains("title"), "validate empty title message");

    // validate: no formats errs
    let no_fmts = idm.info_new("id3", "T", "https://a.com/");
    check(idm.validate(no_fmts).is_err(), "validate no formats errs");

    // validate: format with empty url errs
    let bad_url = idm.info_new("id4", "T", "https://a.com/");
    bad_url["formats"] = [idm.fmt_new("f1", "", "mp4", "https")];
    check(idm.validate(bad_url).is_err(), "validate empty format url errs");

    // validate: empty id errs
    let bad_id = idm.info_new("", "T", "https://a.com/");
    bad_id["formats"] = [idm.fmt_new("f1", "https://a.com/m", "mp4", "https")];
    check(idm.validate(bad_id).is_err(), "validate empty id errs");

    println("test_info_dict: ok");
}
