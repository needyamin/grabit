// extractor.mt — the InfoExtractor contract (documentation module).
//
// grabit's extractor architecture mirrors yt-dlp's: every extractor is a
// module that turns a URL into one or more InfoDicts. v0.1.0 ships a single
// implementation (extractors_generic.mt); site extractors arrive in v0.2.0+
// and register in registry.mt.
//
// ---------------------------------------------------------------------------
// The contract every extractor implements:
//
//   /// Extract media information from `url`.
//   /// opts is the shared download-options map (cookies/referer/headers/
//   /// proxy/quiet — see dl_http.mt for the passthrough contract).
//   /// Returns ok(list of InfoDict) — one entry per media item — or
//   /// err(actionable message) when nothing can be extracted.
//   public fn extract(url: string, opts: map) -> Result(list of InfoDict)
//
// Rules for implementations:
//   1. NEVER throw: every failure path returns err(...) with a message that
//      tells the user what went wrong and what grabit supports instead.
//   2. Every InfoDict sets "extractor" to the extractor's short name
//      (e.g. "generic") — registry.mt and the CLI report on it.
//   3. Every Format follows the shared data-model contract in info_dict.mt
//      (protocol "https" | "hls" | "dash"; manifest_url set for manifests;
//      filesize 0 when unknown).
//   4. Extractors are fixture-testable offline: parsing lives in pure
//      functions (parse_* / *_formats) separated from network I/O, so
//      tests feed recorded manifest text without any network.
//   5. Extractors MUST NOT print; quiet/progress handling belongs to the
//      download layer (dl_*.mt) and the CLI.
//
// The download side of the contract (probe/parse/fetch) lives in the
// dl_http.mt / dl_hls.mt / dl_dash.mt modules owned by the download team;
// extractors call them, they never open sockets themselves in v0.1.0.
// ---------------------------------------------------------------------------
