// graphql.mt — GraphQL client for netstack.
//
// Sends queries and mutations as JSON over http.request and surfaces the
// GraphQL result shape (data / errors) while keeping HTTP-level detail.

import "core" as core;
import "http" as http;

/// Build request headers from opts: headers (map) merged over JSON defaults,
/// plus bearer (string) when present.
fn build_headers(o: map) -> map {
    let hdrs = map(
        "Content-Type", "application/json",
        "Accept", "application/json"
    );
    if o.has("headers") and type_of(o["headers"]) == "map" {
        for (k, v) in o["headers"] {
            hdrs[string(k)] = string(v);
        }
    }
    let tok = "";
    if o.has("bearer") and o["bearer"] != null {
        tok = string(o["bearer"]).trim();
    }
    if len(tok) > 0 {
        hdrs["Authorization"] = "Bearer " + tok;
    }
    return hdrs;
}

fn first_error_message(errors) -> string {
    if type_of(errors) == "list" and len(errors) > 0 {
        let e0 = errors[0];
        if type_of(e0) == "map" and e0.has("message") {
            return string(e0["message"]);
        }
    }
    return "";
}

/// Send a GraphQL operation. `payload` must contain "query" and may carry
/// "variables" and "operationName". `opts` recognizes headers (map),
/// bearer (string), operation_name (string) and every http.request option
/// (follow_redirects, timeout_ms, retries, proxy, …).
/// Payload on success: status, data, errors, headers, duration_ms.
public fn request(endpoint: string, payload: map, opts: map = null) {
    let u = string(endpoint).trim();
    if len(u) == 0 {
        return err("GraphQL endpoint must not be empty");
    }
    if type_of(payload) != "map" or not payload.has("query") {
        return err("GraphQL payload must be a map with a 'query' key");
    }
    let o = map();
    if opts != null and type_of(opts) == "map" {
        for (k, v) in opts {
            o[string(k)] = v;
        }
    }
    let body_map = map("query", payload["query"]);
    if payload.has("variables") and payload["variables"] != null {
        body_map["variables"] = payload["variables"];
    }
    if payload.has("operationName") and payload["operationName"] != null {
        body_map["operationName"] = payload["operationName"];
    } elif o.has("operation_name") and o["operation_name"] != null {
        body_map["operationName"] = string(o["operation_name"]);
    }
    let r = http.request("POST", u, build_headers(o), core.json_text(body_map), o);
    if r.is_err() {
        return r;
    }
    let resp = r.unwrap();
    let st = int(resp["status"]);
    let parsed = core.parse_json(string(resp["body"]), "GraphQL response");
    if parsed.is_err() {
        if st < 200 or st > 299 {
            return err("HTTP " + string(st) + ": " + core.preview(string(resp["body"]), 200));
        }
        return parsed;
    }
    let doc = parsed.unwrap();
    let errors = null;
    let data = null;
    if type_of(doc) == "map" {
        if doc.has("errors") {
            errors = doc["errors"];
        }
        if doc.has("data") {
            data = doc["data"];
        }
    }
    if st < 200 or st > 299 {
        let first = first_error_message(errors);
        if len(first) > 0 {
            return err("HTTP " + string(st) + ": " + first);
        }
        return err("HTTP " + string(st) + ": " + core.preview(string(resp["body"]), 200));
    }
    return ok(map(
        "status", st,
        "data", data,
        "errors", errors,
        "headers", resp["headers"],
        "duration_ms", int(resp["duration_ms"])
    ));
}

/// Run a query string with optional variables.
public fn query(endpoint: string, q: string, variables: map = null, opts: map = null) {
    let text = string(q).trim();
    if len(text) == 0 {
        return err("GraphQL query must not be empty");
    }
    let payload = map("query", text);
    if variables != null {
        if type_of(variables) != "map" {
            return err("variables must be a map or null");
        }
        payload["variables"] = variables;
    }
    return request(endpoint, payload, opts);
}

/// Run a mutation string with optional variables.
public fn mutation(endpoint: string, q: string, variables: map = null, opts: map = null) {
    let text = string(q).trim();
    if len(text) == 0 {
        return err("GraphQL mutation must not be empty");
    }
    let payload = map("query", text);
    if variables != null {
        if type_of(variables) != "map" {
            return err("variables must be a map or null");
        }
        payload["variables"] = variables;
    }
    return request(endpoint, payload, opts);
}
