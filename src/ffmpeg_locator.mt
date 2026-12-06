// ffmpeg_locator.mt — make the ffmpeg binary resolvable with zero setup.
//
// The vendored `ffmpeg` package is a wrapper: it builds an argv list and
// spawns the real ffmpeg/ffprobe executable. Its own resolution order is
//
//   1. SPID3R_FFMPEG / SPID3R_FFPROBE
//   2. FFMPEG_PATH / FFPROBE_PATH
//   3. bare `ffmpeg` on PATH
//   4. `where` / `which`
//
// which is correct for an installed system, but leaves a checkout of this
// repository unable to mux even though a full ffmpeg build sits in
// `tools/`. This module adds a LAST-RESORT step 5: a bundled build next to
// the package, used only when all four of the above failed.
//
// Rules:
//   - never override a working system ffmpeg (steps 1-4 always win)
//   - an explicit GRABIT_FFMPEG_DIR / GRABIT_FFMPEG_PATH beats the guess
//   - failure is soft: callers keep working for the operations that do not
//     need ffmpeg at all (small direct downloads, YouTube audio tracks)

import "ffmpeg/lib" as ff;

/// Directory candidates for a bundled build, relative to the package root.
/// Ordered: the exact shipped build first, then generic layouts.
const BUNDLED_DIRS: list = [
    "tools/ffmpeg-9.1-essentials_build/bin",
    "tools/ffmpeg/bin",
    "tools/bin",
    "bin",
];

/// Binary file name for a kind, trying the Windows name first.
fn find_binary(dir: string, kind: string) -> string {
    let win = dir + "/" + kind + ".exe";
    if file_exists(win) {
        return win;
    }
    let nix = dir + "/" + kind;
    if file_exists(nix) {
        return nix;
    }
    return "";
}

/// Read an env var as a trimmed string ("" when unset/blank).
fn env_str(key: string) -> string {
    let v = env(key);
    if v.is_none() {
        return "";
    }
    return string(v.unwrap()).trim();
}

/// Ensure ffmpeg/ffprobe resolve, falling back to a bundled build.
///
/// Returns ok(path_of_ffmpeg) when a binary is usable, err(...) when
/// nothing could be found. Safe to call repeatedly and cheap after the
/// first success (the resolved path is pinned in SPID3R_FFMPEG).
public fn ensure_ffmpeg() {
    // Already pinned earlier in this process — nothing to probe.
    let pinned = env_str("SPID3R_FFMPEG");
    if len(pinned) > 0 and file_exists(pinned) {
        return ok(pinned);
    }

    // An explicit file wins over everything else we would guess.
    let explicit = env_str("GRABIT_FFMPEG_PATH");
    if len(explicit) > 0 and file_exists(explicit) {
        ff.use_binary("ffmpeg", explicit);
        let dir = "";
        let cut = explicit.index_of("/ffmpeg");
        if cut >= 0 {
            dir = explicit.slice(0, cut);
        }
        if len(dir) > 0 {
            let probe = find_binary(dir, "ffprobe");
            if len(probe) > 0 {
                ff.use_binary("ffprobe", probe);
            }
        }
        if ff.check_available().is_ok() {
            return ok(explicit);
        }
    }

    // Steps 1-4 of the ffmpeg package: if the system has one, use it.
    let avail = ff.check_available();
    if avail.is_ok() {
        return ok(string(avail.unwrap()["ffmpeg"]));
    }

    // Step 5 (last resort): a bundled build next to the package.
    let dirs = list();
    let env_dir = env_str("GRABIT_FFMPEG_DIR");
    if len(env_dir) > 0 {
        dirs.push(env_dir);
    }
    for d in BUNDLED_DIRS {
        dirs.push(d);
    }

    for d in dirs {
        let f = find_binary(d, "ffmpeg");
        if len(f) == 0 {
            continue;
        }
        let p = find_binary(d, "ffprobe");
        ff.use_binary("ffmpeg", f);
        if len(p) > 0 {
            ff.use_binary("ffprobe", p);
        }
        if ff.check_available().is_ok() {
            return ok(f);
        }
    }

    return err("ffmpeg not found: install FFmpeg and add it to PATH, set FFMPEG_PATH, "
        + "or point GRABIT_FFMPEG_DIR at a build directory "
        + "(muxing, encoding, HLS/DASH assembly need it; plain downloads do not)");
}
