#!/usr/bin/env python3
"""End-to-end check of session access control (docs/session-access-control.md, #248).

Runs against a live Inferno: the local compose stack or the dev environment. Never point
it at prod: it starts test runs. It uses only fake credentials, which are sent to the AU
Core reference server as an Authorization and an X-Vendor-Key header.

    scripts/session_access_e2e.py                       # http://localhost
    scripts/session_access_e2e.py --base https://dev.example --no-docker

Owner: creates a session through the form POST (as the landing page does), runs a group,
edits an input and runs again. Viewer: the same session ID with no cookie. Feedback: the
two session calls /feedback/ makes. Legacy (compose only, needs --postgres-container):
a session whose owner row is deleted, standing in for one created before the change.
Logs (compose only): no credential in the web or worker logs.

Prints PASS or FAIL per check and exits non-zero on any failure.
"""
import argparse
import http.cookiejar
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request

SUITE = "au_core_v300_preview1"
GROUP = f"{SUITE}-{SUITE}_fhir_api-au_core_v030_ballot_capability_statement"
FHIR = "https://fhir.hl7.org.au/aucore/fhir/DEFAULT"
SECRETS = {
    "access_token": "e2e-fake-access-token-7f3a91",
    "client_secret": "e2e-fake-client-secret-c04d2e",
    "refresh_token": "e2e-fake-refresh-token-88b1c0",
    "header_value": "e2e-fake-vendor-key-5d6e7f",
}
MARKER = "[REDACTED]"
RESULTS = []


def check(name, ok, detail=""):
    RESULTS.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}{('  (' + detail + ')') if detail else ''}", flush=True)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def opener(jar=None, follow=True):
    handlers = [urllib.request.HTTPCookieProcessor(jar)] if jar is not None else []
    if not follow:
        handlers.append(NoRedirect())
    return urllib.request.build_opener(*handlers)


class Client:
    def __init__(self, base, jar=None, follow=True):
        self.base, self.opener = base, opener(jar, follow)

    def call(self, method, path, body=None, form=None):
        data, headers = None, {"Accept": "application/json"}
        if body is not None:
            data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
        if form is not None:
            data, headers["Content-Type"] = form.encode(), "application/x-www-form-urlencoded"
        req = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
        try:
            with self.opener.open(req, timeout=120) as r:
                return r.status, r.read().decode(), {k.lower(): v for k, v in r.headers.items()}
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(), {k.lower(): v for k, v in e.headers.items()}


def no_secret(text):
    return not any(secret in text for secret in SECRETS.values())


def inputs(url=FHIR, patients="baratz-toni", header_name="X-Vendor-Key"):
    return [
        {"name": "url", "value": url},
        {"name": "patient_ids", "value": patients},
        {"name": "smart_credentials", "value": json.dumps({
            "access_token": SECRETS["access_token"], "refresh_token": SECRETS["refresh_token"],
            "client_secret": SECRETS["client_secret"], "client_id": "e2e-client",
            "token_url": "https://auth.example.org/token"})},
        {"name": "header_name", "value": header_name},
        {"name": "header_value", "value": SECRETS["header_value"]},
    ]


def wait_done(client, run_id, timeout=900):  # a cold validator loads IGs for minutes
    deadline, status = time.time() + timeout, None
    while time.time() < deadline:
        _, body, _ = client.call("GET", f"/suites/api/test_runs/{run_id}")
        status = json.loads(body).get("status")
        if status in ("done", "cancelled"):
            break
        time.sleep(2)
    return status


def start_run(client, session_id, run_inputs):
    return client.call("POST", "/suites/api/test_runs",
                       {"test_session_id": session_id, "test_group_id": GROUP, "inputs": run_inputs})


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--base", default="http://localhost")
    ap.add_argument("--postgres-container", default="sessionauth-postgres-1")
    ap.add_argument("--web-container", default="sessionauth-inferno_web-1")
    ap.add_argument("--worker-container", default="sessionauth-inferno_worker-1")
    ap.add_argument("--no-docker", action="store_true", help="skip the legacy and log checks (remote target)")
    args = ap.parse_args()
    if "inferno.hl7.org.au" in args.base:
        sys.exit("refusing to run against prod: this script starts test runs")
    base = args.base.rstrip("/")

    owner_jar = http.cookiejar.CookieJar()
    owner = Client(base, owner_jar)
    viewer = Client(base)

    # Owner creates a session the way the landing page form does.
    status, _, headers = Client(base, owner_jar, follow=False).call("POST", f"/suites/{SUITE}", form="")
    session_id = headers.get("location", "").rstrip("/").split("/")[-1]
    # Over https the cookie carries the __Host- prefix and Secure; plain http cannot.
    https = base.startswith("https://")
    cookie_name = "__Host-inferno_session_keys" if https else "inferno_session_keys"
    cookie = next((c for c in owner_jar if c.name == cookie_name), None)
    check("owner: form POST creates a session and sets the owner cookie",
          status == 302 and cookie is not None, f"session {session_id}, cookie {cookie_name}")
    check("owner cookie is HttpOnly, SameSite=Lax, Path=/" + (", Secure" if https else ""),
          cookie is not None and cookie.has_nonstandard_attr("HttpOnly") and cookie.path == "/"
          and (cookie.get_nonstandard_attr("SameSite") or "").lower() == "lax"
          and (cookie.secure or not https))

    status, body, _ = start_run(owner, session_id, inputs())
    check("owner: starts a run with credentials entered", status == 200, f"HTTP {status}")
    run_id = json.loads(body)["id"]
    check("owner: run completes", wait_done(owner, run_id) == "done")

    # header_name is an input of this group; patient_ids is not, so Inferno would not store it.
    status, body, _ = start_run(owner, session_id, inputs(header_name="X-Vendor-Token"))
    check("owner: edits an input and starts a second run", status == 200, f"HTTP {status}")
    run2_id = json.loads(body)["id"]
    wait_done(owner, run2_id)
    _, body, _ = owner.call("GET", f"/suites/api/test_sessions/{session_id}/session_data")
    data = {d["name"]: d["value"] for d in json.loads(body)}
    check("owner: sees the edited input and their own credentials",
          data.get("header_name") == "X-Vendor-Token" and SECRETS["client_secret"] in body)

    _, body, _ = owner.call("GET", f"/suites/api/test_runs/{run_id}/results")
    request_ids = [r["id"] for res in json.loads(body) for r in res.get("requests", [])]
    check("run recorded outgoing requests", request_ids, f"{len(request_ids)} requests")
    _, req_body, _ = owner.call("GET", f"/suites/api/requests/{request_ids[0]}")
    check("owner: recorded request shows the auth headers it sent",
          SECRETS["access_token"] in req_body or SECRETS["header_value"] in req_body)

    # Viewer: the same session ID, no cookie.
    read_paths = {
        "session": f"/suites/api/test_sessions/{session_id}",
        "session_data": f"/suites/api/test_sessions/{session_id}/session_data",
        "results": f"/suites/api/test_sessions/{session_id}/results",
        "results all": f"/suites/api/test_sessions/{session_id}/results?all=true",
        "last_test_run": f"/suites/api/test_sessions/{session_id}/last_test_run",
        "test_run": f"/suites/api/test_runs/{run_id}?include_results=true",
        "test_run results": f"/suites/api/test_runs/{run_id}/results",
    }
    read_paths.update({f"request {i}": f"/suites/api/requests/{rid}" for i, rid in enumerate(request_ids)})
    # The results I/O route serves one input or output raw, from the session's current
    # results only: every credential input of a current result that recorded them.
    _, body, _ = owner.call("GET", f"/suites/api/test_sessions/{session_id}/results")
    io_result = next((r for r in json.loads(body)
                      if any(i.get("name") in ("smart_credentials", "header_value") for i in r.get("inputs") or [])),
                     None)
    io_paths = {}
    if io_result:
        for name in ("smart_credentials", "header_value"):
            if any(i.get("name") == name for i in io_result.get("inputs") or []):
                io_paths[f"io {name}"] = (f"/suites/api/test_sessions/{session_id}/results/"
                                          f"{io_result['id']}/io/inputs/{name}")
    check("run recorded credential inputs on a result (for the I/O route)", io_paths, ", ".join(io_paths))
    read_paths.update(io_paths)
    leaks = []
    for label, path in read_paths.items():
        status, body, _ = viewer.call("GET", path)
        if status != 200 or not no_secret(body):
            leaks.append(f"{label}:{status}")
    n_requests = sum(1 for label in read_paths if label.startswith("request "))
    check(f"viewer: {len(read_paths) - n_requests} read routes and {n_requests} recorded requests "
          "answer 200 with no credential", not leaks, ", ".join(leaks))

    _, body, _ = viewer.call("GET", f"/suites/api/test_sessions/{session_id}/results")
    viewer_results = json.loads(body)
    check("viewer: results keep id, test_id, result and created_at",
          viewer_results and all({"id", "result", "created_at"} <= set(r) for r in viewer_results)
          and any(r.get("test_id") for r in viewer_results))
    _, body, _ = viewer.call("GET", f"/suites/api/requests/{request_ids[0]}")
    seen = {h["name"].lower(): h["value"] for h in json.loads(body)["request_headers"]}
    check("viewer: Authorization and the custom auth header are redacted",
          seen.get("authorization", MARKER) == MARKER and seen.get("x-vendor-key", MARKER) == MARKER,
          json.dumps(seen)[:200])

    status, _, _ = start_run(viewer, session_id, inputs(url="https://attacker.example/fhir"))
    check("viewer: cannot start a run (403)", status == 403, f"HTTP {status}")
    _, body, _ = owner.call("GET", f"/suites/api/test_sessions/{session_id}/session_data")
    check("viewer: could not change inputs", "attacker.example" not in body)
    status, _, _ = viewer.call("PUT", f"/suites/api/test_sessions/{session_id}/session_data/apply_preset?preset_id=x")
    check("viewer: cannot apply a preset (403)", status == 403, f"HTTP {status}")
    status, _, _ = viewer.call("DELETE", f"/suites/api/test_runs/{run2_id}")
    check("viewer: cannot cancel a run (403)", status == 403, f"HTTP {status}")
    status, page, _ = viewer.call("GET", f"/suites/{SUITE}/{session_id}")
    check("viewer: client page is put into read-only (/view) mode", status == 200 and "'/view'" in page)
    status, page, _ = owner.call("GET", f"/suites/{SUITE}/{session_id}")
    check("owner: client page is unchanged", status == 200 and "'/view'" not in page)

    # Feedback flow: the page and the two session calls it makes, as a viewer and as the owner.
    for who, client in (("viewer", viewer), ("owner", owner)):
        s1, b1, _ = client.call("GET", f"/suites/api/test_sessions/{session_id}")
        s2, b2, _ = client.call("GET", f"/suites/api/test_sessions/{session_id}/results")
        session = json.loads(b1) if s1 == 200 else {}
        check(f"feedback ({who}): session and results calls answer 200 with the picker's fields",
              s1 == 200 and s2 == 200 and session.get("test_suite_id") == SUITE
              and session.get("test_suite", {}).get("test_groups")
              and all({"id", "result", "created_at"} <= set(r) for r in json.loads(b2)))
    status, page, _ = viewer.call("GET", f"/feedback/?session={session_id}")
    check("feedback: /feedback/ page serves", status == 200, f"HTTP {status}")
    status, _, _ = viewer.call("GET", "/feedback/api/config")
    check("feedback: /feedback/api/config answers", status == 200, f"HTTP {status}")

    if not args.no_docker:
        def psql(sql, flags="-qc"):
            return subprocess.run(["docker", "exec", args.postgres_container, "psql", "-U", "postgres",
                                   "-d", "inferno", flags, sql], check=True, capture_output=True, text=True).stdout

        # Legacy: a session with no owner row, as if created before the change.
        _, body, _ = Client(base).call("POST", f"/suites/api/test_sessions?test_suite_id={SUITE}")
        legacy_id = json.loads(body)["id"]
        psql(f"DELETE FROM session_owners WHERE test_session_id = '{legacy_id}'")
        anyone = Client(base)
        status, body, _ = start_run(anyone, legacy_id, inputs())
        check("legacy: anyone with the ID can still run (nobody locked out)", status == 200, f"HTTP {status}")
        wait_done(anyone, json.loads(body)["id"])
        _, body, _ = anyone.call("GET", f"/suites/api/test_sessions/{legacy_id}/session_data")
        check("legacy: session data is redacted for everyone", no_secret(body) and MARKER in body)
        status, body, _ = start_run(anyone, legacy_id, [{"name": "url", "value": "https://attacker.example/fhir"},
                                                        {"name": "patient_ids", "value": "x"}])
        rows = psql(f"SELECT name FROM session_data WHERE test_session_id = '{legacy_id}' ORDER BY name",
                    "-Atc").split()
        check("legacy: a run that does not resupply credentials clears the stored ones",
              status == 200 and "smart_credentials" not in rows and "header_value" not in rows, ",".join(rows))
        if status == 200:
            wait_done(anyone, json.loads(body)["id"])

        logs = subprocess.run(f"docker logs {args.web_container} 2>&1; docker logs {args.worker_container} 2>&1",
                              shell=True, capture_output=True, text=True).stdout
        check("logs: no credential in the web or worker logs", no_secret(logs))

    print(f"\nowner session {session_id}")
    print(f"{sum(RESULTS)}/{len(RESULTS)} checks passed")
    sys.exit(0 if all(RESULTS) else 1)


if __name__ == "__main__":
    main()
