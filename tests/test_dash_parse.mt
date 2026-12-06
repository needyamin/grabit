// test_dash_parse.mt — PURE checks for dl_dash: MPD parsing and template
// expansion. No network — everything runs against an embedded fixture.

import "src/dl_dash" as dash;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn main() {
    // ------------------------------------------------------------------
    // expand_template
    // ------------------------------------------------------------------
    check(dash.expand_template("$RepresentationID$/$Number$.m4s", "v1", 800000, 5, 0) == "v1/5.m4s",
        "template: RepresentationID + Number");
    check(dash.expand_template("$Bandwidth$-$Number%05d$.m4s", "v", 800000, 42, 0) == "800000-00042.m4s",
        "template: Bandwidth + %05d zero-padded Number");
    check(dash.expand_template("$$x$Number$y", "v", 1, 7, 0) == "$x7y",
        "template: $$ escapes to a literal $");
    check(dash.expand_template("$Time%03d$.m4s", "v", 1, 0, 7) == "007.m4s",
        "template: Time with width");
    check(dash.expand_template("$Unknown$-$Number$", "v", 1, 3, 0) == "$Unknown$-3",
        "template: unknown identifier passes through");
    check(dash.expand_template("$RepresentationID$/init.mp4", "v1", 1, 0, 0) == "v1/init.mp4",
        "template: init template with RepresentationID only");

    // ------------------------------------------------------------------
    // MPD fixture: SegmentTemplate with $RepresentationID$/$Number$/
    // $Bandwidth$, one video set, one audio set, one SegmentBase skip
    // ------------------------------------------------------------------
    let mpd = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        + "<MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\" type=\"static\""
        + " mediaPresentationDuration=\"PT10S\" minBufferTime=\"PT1.5S\""
        + " profiles=\"urn:mpeg:dash:profile:isoff-live:2011\">\n"
        + "  <!-- a comment that must be ignored -->\n"
        + "  <Period id=\"p0\" duration=\"PT10S\">\n"
        + "    <AdaptationSet mimeType=\"video/mp4\" contentType=\"video\">\n"
        + "      <SegmentTemplate timescale=\"1000\" duration=\"2000\""
        + " initialization=\"$RepresentationID$/init.mp4\""
        + " media=\"$RepresentationID$/$Number$.m4s\" startNumber=\"1\"/>\n"
        + "      <Representation id=\"v0\" bandwidth=\"800000\" width=\"640\""
        + " height=\"360\" codecs=\"avc1.64001e\"/>\n"
        + "      <Representation id=\"v1\" bandwidth=\"2500000\" width=\"1280\""
        + " height=\"720\" codecs=\"avc1.640028\"/>\n"
        + "    </AdaptationSet>\n"
        + "    <AdaptationSet mimeType=\"audio/mp4\" contentType=\"audio\">\n"
        + "      <SegmentTemplate timescale=\"48000\" duration=\"96000\""
        + " initialization=\"$RepresentationID$/init.mp4\""
        + " media=\"$RepresentationID$/$Number$.m4s\"/>\n"
        + "      <Representation id=\"a0\" bandwidth=\"96000\""
        + " audioSamplingRate=\"48000\" codecs=\"mp4a.40.2\"/>\n"
        + "    </AdaptationSet>\n"
        + "  </Period>\n"
        + "</MPD>\n";

    let base = "https://cdn.example.com/dash/manifest.mpd";
    let pr = dash.parse_mpd(mpd, base);
    check(pr.is_ok(), "MPD parses");
    let m = pr.unwrap();
    check(bool(m["is_static"]), "MPD type=static detected");
    check(float(m["duration"]) == 10.0, "mediaPresentationDuration parsed as 10s");
    check(string(m["base_url"]) == base, "base_url echoed");

    let vr = m["video_reps"];
    check(len(vr) == 2, "2 video representations, got " + string(len(vr)));
    let v1 = vr[1];
    check(string(v1["id"]) == "v1", "video rep id");
    check(int(v1["bandwidth"]) == 2500000, "video rep bandwidth");
    check(int(v1["width"]) == 1280 and int(v1["height"]) == 720, "video rep geometry");
    check(string(v1["codecs"]) == "avc1.640028", "video rep codecs");
    check(int(v1["segment_count"]) == 5, "segment_count = ceil(10s / 2s) = 5, got " + string(int(v1["segment_count"])));
    check(float(v1["duration_per_seg"]) == 2.0, "duration_per_seg 2s");
    check(int(v1["timescale"]) == 1000, "timescale");
    check(string(v1["url_template"]) == "https://cdn.example.com/dash/$RepresentationID$/$Number$.m4s",
        "media template resolved against base: " + string(v1["url_template"]));
    check(string(v1["init_template"]) == "https://cdn.example.com/dash/$RepresentationID$/init.mp4",
        "init template resolved against base");
    check(len(v1["segment_urls"]) == 0, "template-mode rep carries no segment_urls");

    // Template expansion for a real representation (v0, 5 segments).
    let v0 = vr[0];
    let i = 0;
    while i < 5 {
        let u = dash.expand_template(string(v0["url_template"]), "v0", 800000, 1 + i, 0);
        check(u == "https://cdn.example.com/dash/v0/" + string(1 + i) + ".m4s",
            "expanded video segment URL " + string(i) + ": " + u);
        i += 1;
    }

    let ar = m["audio_reps"];
    check(len(ar) == 1, "1 audio representation");
    let a0 = ar[0];
    check(string(a0["id"]) == "a0", "audio rep id");
    check(string(a0["codecs"]) == "mp4a.40.2", "audio rep codecs");
    check(int(a0["segment_count"]) == 5, "audio segment_count 5 (96k/48k = 2s each)");
    check(len(string(a0["init_template"])) > 0, "audio init template resolved");

    let notes = m["notes"];
    check(len(notes) == 0, "no skip notes for this fixture, got " + string(len(notes)));

    // ------------------------------------------------------------------
    // Skips: SegmentBase representation + $Time$ template
    // ------------------------------------------------------------------
    let mpd2 = "<MPD type=\"static\" mediaPresentationDuration=\"PT10S\">\n"
        + "  <Period duration=\"PT10S\">\n"
        + "    <AdaptationSet mimeType=\"video/mp4\">\n"
        + "      <Representation id=\"sb\" bandwidth=\"1000000\" width=\"640\""
        + " height=\"360\" codecs=\"avc1.4d401f\">\n"
        + "        <BaseURL>video.mp4</BaseURL>\n"
        + "        <SegmentBase indexRange=\"0-1000\"/>\n"
        + "      </Representation>\n"
        + "    </AdaptationSet>\n"
        + "    <AdaptationSet mimeType=\"video/mp4\">\n"
        + "      <SegmentTemplate media=\"$Time$.m4s\" duration=\"2000\""
        + " timescale=\"1000\"/>\n"
        + "      <Representation id=\"tl\" bandwidth=\"800000\" width=\"640\""
        + " height=\"360\" codecs=\"avc1.4d401f\"/>\n"
        + "    </AdaptationSet>\n"
        + "  </Period>\n"
        + "</MPD>\n";
    let pr2 = dash.parse_mpd(mpd2, "https://cdn.example.com/other.mpd");
    check(pr2.is_ok(), "skip-fixture MPD parses");
    let m2 = pr2.unwrap();
    check(len(m2["video_reps"]) == 0, "both unsupported representations skipped");
    let notes2 = m2["notes"];
    check(len(notes2) == 2, "two skip notes, got " + string(len(notes2)));
    let n0 = string(notes2[0]);
    check(n0.contains("sb") and n0.contains("SegmentBase"), "SegmentBase note names the representation");
    let n1 = string(notes2[1]);
    check(n1.contains("$Time$"), "$Time$ note explains the limitation");

    // ------------------------------------------------------------------
    // SegmentList mode: Initialization + SegmentURL entries
    // ------------------------------------------------------------------
    let mpd3 = "<MPD type=\"static\" mediaPresentationDuration=\"PT8S\">\n"
        + "  <Period>\n"
        + "    <AdaptationSet mimeType=\"video/mp4\">\n"
        + "      <Representation id=\"L1\" bandwidth=\"500000\" width=\"320\""
        + " height=\"180\" codecs=\"avc1.4d400c\">\n"
        + "        <SegmentList duration=\"4000\" timescale=\"1000\">\n"
        + "          <Initialization sourceURL=\"init-L1.mp4\"/>\n"
        + "          <SegmentURL media=\"seg-L1-1.m4s\"/>\n"
        + "          <SegmentURL media=\"seg-L1-2.m4s\"/>\n"
        + "        </SegmentList>\n"
        + "      </Representation>\n"
        + "    </AdaptationSet>\n"
        + "  </Period>\n"
        + "</MPD>\n";
    let pr3 = dash.parse_mpd(mpd3, "https://cdn.example.com/list.mpd");
    check(pr3.is_ok(), "SegmentList MPD parses");
    let m3 = pr3.unwrap();
    let vr3 = m3["video_reps"];
    check(len(vr3) == 1, "SegmentList rep captured");
    let rep3 = vr3[0];
    check(int(rep3["segment_count"]) == 2, "SegmentList segment_count = 2");
    check(string(rep3["init_template"]) == "https://cdn.example.com/init-L1.mp4",
        "SegmentList initialization resolved");
    let urls3 = rep3["segment_urls"];
    check(len(urls3) == 2 and string(urls3[0]) == "https://cdn.example.com/seg-L1-1.m4s",
        "SegmentURL entries resolved");

    // Degenerate: not XML at all
    let bad = dash.parse_mpd("this is not xml", "https://a.com/x.mpd");
    check(bad.is_err(), "non-XML input errors cleanly");

    println("test_dash_parse: all checks passed");
    return 0;
}
