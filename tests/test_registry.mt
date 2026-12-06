// test_registry.mt — offline checks for the extractor registry.
//
// Structural only: which extractors exist, their order, and that a URL
// nobody can serve still returns a Result error rather than throwing.
// Per-extractor parsing is covered by test_youtube_parse / test_hls_parse
// / test_dash_parse against fixtures — no network here.

import "src/registry" as reg;
import "src/extractors_youtube" as yt;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn main() {
    // youtube is consulted first, generic is the last-resort fallback
    check(len(reg.REGISTRY) == 2, "registry has two extractors, got " + string(len(reg.REGISTRY)));
    check(string(reg.REGISTRY[0]) == "youtube", "registry starts with youtube");
    check(string(reg.REGISTRY[1]) == "generic", "generic stays last");

    // the youtube matcher is what routes watch URLs, not the registry list
    check(yt.matches("https://www.youtube.com/watch?v=ghajr4DFmSY"), "watch URL routes to youtube");
    check(not yt.matches("https://example.com/clip.mp4"), "plain media URL falls through to generic");

    // a garbage/unreachable URL must produce an error Result (no throw)
    let r1 = reg.match_and_extract("https://grabit-test-no-such-host.invalid/media.mp4", map());
    check(r1.is_err(), "unreachable host errs");
    check(len(string(r1.unwrap_err())) > 0, "error carries a message");

    // empty URL errs too
    let r2 = reg.match_and_extract("", map());
    check(r2.is_err(), "empty URL errs");

    println("test_registry: ok");
}
