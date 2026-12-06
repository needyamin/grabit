// auth.mt — Auth schemes and token helpers for netstack.
//
// Header builders for Basic / Bearer / API-key auth, SHA-256 and HMAC
// helpers, a full JWT HS256 implementation (encode, decode, verify with
// exp/nbf/iat leeway) and an OAuth2 client-credentials grant.

import "core" as core;
import "http" as http;

// ---------------------------------------------------------------------------
// Header builders
// ---------------------------------------------------------------------------

/// HTTP Basic authorization header value ("Basic <base64>").
public fn basic(user: string, pass: string) -> string {
    return "Basic " + base64_encode(string(user) + ":" + string(pass));
}

/// Ready-to-merge Authorization header for Basic auth.
public fn basic_header(user: string, pass: string) -> map {
    return map("Authorization", basic(user, pass));
}

/// Ready-to-merge Authorization header for Bearer auth.
public fn bearer(token: string) -> map {
    return map("Authorization", "Bearer " + string(token).trim());
}

/// Ready-to-merge header for an arbitrary API-key scheme, e.g.
/// api_key("X-Api-Key", "secret") or api_key("X-Goog-Api-Key", key).
public fn api_key(name: string, value: string) -> map {
    return map(string(name).trim(), string(value).trim());
}

// ---------------------------------------------------------------------------
// Hash helpers
// ---------------------------------------------------------------------------

/// SHA-256 of a string as lowercase hex.
public fn sha256_hex(text: string) -> string {
    return sha256(string(text));
}

/// HMAC-SHA256(key, message) as lowercase hex. The key comes first,
/// matching hmac_sha256.
public fn hmac_sha256_hex(key: string, msg: string) -> string {
    return hmac_sha256(string(key), string(msg));
}

/// Timing-safe string comparison: both sides are MACed with the same random
/// key before comparison so length and byte positions do not leak.
public fn secure_equals(a: string, b: string) -> bool {
    let key = "netstack-constant-compare";
    let rb = random_bytes(16);
    if rb.is_ok() {
        key = core.to_hex(rb.unwrap().to_list());
    }
    return hmac_sha256(key, string(a)) == hmac_sha256(key, string(b));
}

// ---------------------------------------------------------------------------
// JWT (HS256)
// ---------------------------------------------------------------------------

fn b64u_json(v) -> string {
    return base64_url_encode(json_write(v));
}

/// Encode a JWT signed with HS256. `header_extra` may override or extend the
/// default header ({"alg": "HS256", "typ": "JWT"}).
public fn jwt_encode_hs256(payload: map, secret: string, header_extra: map = null) {
    let s = string(secret);
    if len(s) == 0 {
        return err("JWT secret must not be empty");
    }
    let head = map("alg", "HS256", "typ", "JWT");
    if header_extra != null {
        for (k, v) in header_extra {
            head[string(k)] = v;
        }
    }
    let h = b64u_json(head);
    let p = b64u_json(payload);
    let signing = h + "." + p;
    let sig_hex = hmac_sha256(s, signing);
    let sig_bytes = core.from_hex(sig_hex);
    if sig_bytes.is_err() {
        return err("HMAC-SHA256 produced invalid hex: " + string(sig_bytes.unwrap_err()));
    }
    return ok(signing + "." + base64_url_encode(sig_bytes.unwrap()));
}

/// Decode a JWT without verifying it. Payload: header, payload, signature
/// (base64url as sent), signed_part, algorithm.
public fn jwt_decode(token: string) {
    let t = string(token).trim();
    let parts = t.split(".");
    if len(parts) < 2 or len(parts) > 3 {
        return err("Malformed JWT: expected 2 or 3 dot-separated parts, found " + string(len(parts)));
    }
    let hb = base64_url_decode(parts[0]).utf8();
    let head = core.parse_json(hb, "JWT header");
    if head.is_err() {
        return head;
    }
    let pb = base64_url_decode(parts[1]).utf8();
    let claims = core.parse_json(pb, "JWT payload");
    if claims.is_err() {
        return claims;
    }
    let h = head.unwrap();
    let sig = "";
    if len(parts) == 3 {
        sig = string(parts[2]).trim();
    }
    let alg = "";
    if h.has("alg") {
        alg = string(h["alg"]);
    }
    return ok(map(
        "header", h,
        "payload", claims.unwrap(),
        "signature", sig,
        "signed_part", string(parts[0]) + "." + string(parts[1]),
        "algorithm", alg
    ));
}

fn claim_int(claims: map, key: string) {
    if not claims.has(key) or claims[key] == null {
        return err("missing");
    }
    try {
        return ok(int(claims[key]));
    } catch (_e) {
        return err("Invalid '" + key + "' claim: not a number");
    }
}

/// Verify a JWT signed with HS256. Checks the algorithm, recomputes the
/// signature (timing-safe comparison) and validates exp/nbf/iat with a
/// leeway in seconds (default 60, clamped to 0..3600).
/// Payload on success: valid, header, payload.
public fn jwt_verify_hs256(token: string, secret: string, leeway_s: int = 60) {
    let s = string(secret);
    if len(s) == 0 {
        return err("JWT secret must not be empty");
    }
    let d = jwt_decode(token);
    if d.is_err() {
        return d;
    }
    let m = d.unwrap();
    let alg = string(m["algorithm"]);
    if alg != "HS256" {
        return err("JWT algorithm '" + alg + "' is not HS256; refusing to verify");
    }
    let expected = hmac_sha256(s, string(m["signed_part"]));
    let got = "";
    try {
        got = core.to_hex(base64_url_decode(string(m["signature"])).to_list());
    } catch (_e) {
        return err("Malformed JWT signature encoding");
    }
    if not secure_equals(expected, got) {
        return err("JWT signature mismatch");
    }
    let claims = m["payload"];
    if type_of(claims) != "map" {
        return err("JWT payload is not a JSON object");
    }
    let leeway = core.clamp_int(leeway_s, 0, 3600);
    let now_s = int(now_ms() / 1000);
    let exp = claim_int(claims, "exp");
    if exp.is_ok() {
        if now_s > int(exp.unwrap()) + leeway {
            return err("JWT expired (exp=" + string(int(exp.unwrap())) + ")");
        }
    }
    let nbf = claim_int(claims, "nbf");
    if nbf.is_ok() {
        if now_s + leeway < int(nbf.unwrap()) {
            return err("JWT not valid yet (nbf=" + string(int(nbf.unwrap())) + ")");
        }
    }
    let iat = claim_int(claims, "iat");
    if iat.is_ok() {
        if now_s + leeway < int(iat.unwrap()) {
            return err("JWT issued in the future (iat=" + string(int(iat.unwrap())) + ")");
        }
    }
    return ok(map(
        "valid", true,
        "header", m["header"],
        "payload", claims
    ));
}

/// Convenience: the payload claims of a JWT without verification.
/// Use jwt_verify_hs256 when the signature must be trusted.
public fn jwt_claims(token: string) {
    let d = jwt_decode(token);
    if d.is_err() {
        return d;
    }
    return ok(d.unwrap()["payload"]);
}

// ---------------------------------------------------------------------------
// OAuth2 client-credentials grant
// ---------------------------------------------------------------------------

/// POST the client-credentials grant to a token endpoint.
/// Payload: the parsed token response (access_token, token_type, expires_in…).
public fn oauth2_client_credentials(token_url: string, client_id: string, client_secret: string, scope: string = "") {
    let u = string(token_url).trim();
    if len(u) == 0 {
        return err("Token URL must not be empty");
    }
    let cid = string(client_id).trim();
    let csec = string(client_secret);
    if len(cid) == 0 or len(csec) == 0 {
        return err("client_id and client_secret must not be empty");
    }
    let form = map(
        "grant_type", "client_credentials",
        "client_id", cid,
        "client_secret", csec
    );
    let s = string(scope).trim();
    if len(s) > 0 {
        form["scope"] = s;
    }
    let r = http.post_form(u, form, null, null);
    if r.is_err() {
        return r;
    }
    let resp = r.unwrap();
    if not http.ok_status(resp) {
        return err("Token endpoint returned HTTP " + string(int(resp["status"])) + ": " +
            core.preview(core.to_text(resp["body"]), 200));
    }
    return core.parse_json(string(resp["body"]), "token response");
}
