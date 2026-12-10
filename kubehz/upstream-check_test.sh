#!/usr/bin/env bash
# upstream-check_test.sh: tests for kubehz/upstream-check.sh and the run:
# blocks of .github/workflows/kubehz-upstream-check.yml, against local
# repositories (this fork, the KKP fork, upstream) and a local stub of the
# GitHub API. No network. Needs python3 with PyYAML, curl and jq.
#
#   kubehz/upstream-check_test.sh
#
# The backticks in single quotes are markdown code spans, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SCRIPT="$HERE/upstream-check.sh"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/kubehz-upstream-check.yml}"
WORK=$(mktemp -d)
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=author GIT_AUTHOR_EMAIL=author@example.com
export GIT_COMMITTER_NAME=committer GIT_COMMITTER_EMAIL=committer@example.com
fails=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

cat >"$WORK/stub.py" <<'EOF'
import json, sys, http.server
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def handle_one(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        path = self.path.split("?")[0]
        with open(f"{work}/requests.jsonl", "a") as f:
            f.write(json.dumps({"method": method, "path": path, "body": json.loads(body) if body else None}) + "\n")
        answers = {
            "GET /repos/o/r/labels/ci-red%3Aupstream-sync": [200, {"name": "ci-red:upstream-sync"}],
            "GET /repos/o/r/issues": [200, []],
            "POST /repos/o/r/issues": [201, {"number": 1, "html_url": "https://example.test/o/r/issues/1"}],
        }
        status, payload = answers.get(f"{method} {path}", [404, {"message": "Not Found"}])
        out = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def do_GET(self): self.handle_one("GET")
    def do_POST(self): self.handle_one("POST")
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(f"{work}/port", "w").write(str(s.server_address[1]))
s.serve_forever()
EOF
python3 "$WORK/stub.py" "$WORK" &
server_pid=$!
for _ in $(seq 50); do [[ -s "$WORK/port" ]] && break; sleep 0.1; done
[[ -s "$WORK/port" ]] || { echo "the stub server did not start"; exit 1; }
API="http://127.0.0.1:$(cat "$WORK/port")"
titles() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.title' "$WORK/requests.jsonl"; }
body_of() { jq -r --arg t "$1" 'select(.method == "POST" and .path == "/repos/o/r/issues" and .body.title == $t) | .body.body' "$WORK/requests.jsonl"; }
labels() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels' "$WORK/requests.jsonl" | sort -u; }

# Three bare repositories. One commit is enough: the script reads refs only.
git init -q "$WORK/seed"
git -C "$WORK/seed" commit -q --allow-empty -m seed
c=$(git -C "$WORK/seed" rev-parse HEAD)
for r in origin kkp upstream; do
  git init -q --bare "$WORK/$r.git"
  git -C "$WORK/seed" push -q "$WORK/$r.git" HEAD:refs/heads/seed
  git -C "$WORK/$r.git" update-ref -d refs/heads/seed
done
ref() { git -C "$WORK/$1.git" update-ref "$2" "$c"; }
unref() { git -C "$WORK/$1.git" update-ref -d "$2"; }
for t in v1.0.0 v1.0.1 v1.0.2 v1.0.3-rc.1 v1.1.0; do ref upstream "refs/tags/$t"; done
for b in kubehz/v1.0.1-b51 kubehz/v1.0.2-b51 dashapi-fix; do ref origin "refs/heads/$b"; done
git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/kubehz/v1.0.2-b51
for b in kubehz/v1.0.1 kubehz/v1.0.2 kubehz/ci-fleet-fixes; do ref kkp "refs/heads/$b"; done

# run_check [VAR=value...]: run the script; sets rc and OUT.
run_check() {
  : >"$WORK/requests.jsonl"
  : >"$WORK/summary"
  rc=0
  OUT=$(env GH_TOKEN=t GITHUB_REPOSITORY=o/r GITHUB_API_URL="$API" GITHUB_STEP_SUMMARY="$WORK/summary" \
    ORIGIN_URL="$WORK/origin.git" KKP_URL="$WORK/kkp.git" UPSTREAM_URL="$WORK/upstream.git" \
    RUN_URL=https://example.test/run "$@" "$SCRIPT" 2>&1) || rc=$?
}
short() { tail -n 3 <<<"$1" | tr '\n' ' '; }

# Up to date: no issue. The rc tag and the other minor do not count.
run_check
if [[ $rc -eq 0 && -z "$(titles)" && "$OUT" == *"series=v1.0.2 kkp=v1.0.2 upstream=v1.0.2 default=kubehz/v1.0.2-b51"* ]] &&
  grep -qF '| newest upstream release in v1.0 | `v1.0.2` |' "$WORK/summary"; then
  pass "up to date: exit 0, no issue, the versions in the job summary"
else fail "up to date: rc=$rc issues=[$(titles)] $(short "$OUT")"; fi

# Upstream has a newer release in the minor: one labelled issue with the steps.
ref upstream refs/tags/v1.0.3
run_check
t="upstream-sync: kubermatic-dashboard needs kubehz/v1.0.3-b51"
if [[ $rc -eq 3 && "$(titles)" == "$t" && "$(labels)" == '["ci-red:upstream-sync"]' ]]; then
  pass "upstream v1.0.3: exit 3 and one labelled issue"
else fail "upstream newer: rc=$rc issues=[$(titles)] labels=$(labels) $(short "$OUT")"; fi
if body_of "$t" | grep -qF 'git cherry-pick -x v1.0.2..origin/kubehz/v1.0.2-b51' &&
  body_of "$t" | grep -qF 'docker.kubehz.in.net/kkp/dashboard:v1.0.3' &&
  body_of "$t" | grep -qF 'before the KKP fork moves to `v1.0.3`' &&
  body_of "$t" | grep -qF '| newest series of the KKP fork | `kubehz/v1.0.2` |'; then
  pass "upstream v1.0.3: the issue names the versions, the cherry-pick range and the image"
else fail "upstream newer: body=$(body_of "$t" | head -n 12 | tr '\n' ' ')"; fi

# The KKP fork moved to v1.0.3 too: still one issue (no second one for K).
ref kkp refs/heads/kubehz/v1.0.3
run_check
if [[ $rc -eq 3 && "$(titles)" == "$t" ]]; then pass "KKP and upstream at v1.0.3: one issue"; else fail "K = U: rc=$rc issues=[$(titles)]"; fi

# The KKP fork has a series that upstream did not release: two issues.
ref kkp refs/heads/kubehz/v1.0.4
run_check
t4="upstream-sync: kubermatic-dashboard needs kubehz/v1.0.4-b51"
if [[ $rc -eq 3 && "$(titles | sort | tr '\n' '|')" == "${t}|${t4}|" ]] &&
  body_of "$t4" | grep -qF 'Upstream has no tag `v1.0.4`' && body_of "$t4" | grep -qF 'The KKP fork has the series `kubehz/v1.0.4`'; then
  pass "KKP v1.0.4 without an upstream tag: an issue for each version, the second says upstream has no tag"
else fail "K > U: rc=$rc issues=[$(titles | tr '\n' '|')]"; fi
unref kkp refs/heads/kubehz/v1.0.4
unref kkp refs/heads/kubehz/v1.0.3

# The new series exists: no issue again.
ref origin refs/heads/kubehz/v1.0.3-b51
git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/kubehz/v1.0.3-b51
run_check
if [[ $rc -eq 0 && -z "$(titles)" ]]; then pass "the new series exists and is the default branch: no issue"; else fail "after the series: rc=$rc issues=[$(titles)]"; fi

# The default branch is not the newest series.
git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/kubehz/v1.0.1-b51
run_check
td="upstream-sync: make kubehz/v1.0.3-b51 the default branch of kubermatic-dashboard"
if [[ $rc -eq 3 && "$(titles)" == "$td" ]] && body_of "$td" | grep -qF 'git checkout origin/kubehz/v1.0.1-b51 -- .github/workflows/kubehz-upstream-check.yml kubehz/'; then
  pass "a stale default branch: one labelled issue that says how to move it"
else fail "default branch: rc=$rc issues=[$(titles)]"; fi
git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/kubehz/v1.0.3-b51

# The KKP fork cannot be read. Without a token: a warning, and the minor of
# the series here. With a token: an error.
run_check KKP_URL="$WORK/missing.git"
if [[ $rc -eq 0 && "$OUT" == *"::warning"*"KKP_TOKEN is not set"* && "$OUT" == *"kkp=unknown"* ]] &&
  grep -qF 'not read (no token' "$WORK/summary"; then
  pass "no token: a warning, the minor of the series here, and the job summary says so"
else fail "no token: rc=$rc $(short "$OUT")"; fi
run_check KKP_URL="$WORK/missing.git" KKP_TOKEN=secret-token
if [[ $rc -eq 1 && "$OUT" == *"::error"*"cannot read the KKP fork"* && -z "$(titles)" && "$OUT" != *"secret-token"* ]]; then
  pass "a token and a failed read: exit 1, no issue, the token is not in the output"
else fail "token read fails: rc=$rc $(short "$OUT")"; fi
run_check ORIGIN_URL="$WORK/missing.git"
if [[ $rc -eq 1 && "$OUT" == *"cannot read the branches"* ]]; then pass "this repository cannot be read: exit 1"; else fail "origin read: rc=$rc"; fi

# A dry run: the title starts with [dry run], and there is no label.
ref upstream refs/tags/v1.0.4
run_check PREFIX="[dry run] " ISSUE_LABEL=""
if [[ $rc -eq 3 && "$(titles)" == "[dry run] upstream-sync: kubermatic-dashboard needs kubehz/v1.0.4-b51" && "$(labels)" == null ]]; then
  pass "dry run: [dry run] title, no label"
else fail "dry run: rc=$rc issues=[$(titles)] labels=$(labels)"; fi

# The workflow: the check step maps exit 3 to issued=true and a failed step.
mkdir -p "$WORK/wf/kubehz"
python3 - "$WORKFLOW" "Check the upstream releases" >"$WORK/step.sh" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["check"]["steps"]
print([s for s in steps if s.get("name") == sys.argv[2]][0]["run"])
EOF
for want in 0 1 3; do
  printf '#!/bin/sh\nexit %s\n' "$want" >"$WORK/wf/kubehz/upstream-check.sh"
  chmod +x "$WORK/wf/kubehz/upstream-check.sh"
  : >"$WORK/output"
  rc=0
  (cd "$WORK/wf" && GITHUB_OUTPUT="$WORK/output" bash --noprofile --norc -e "$WORK/step.sh") >/dev/null 2>&1 || rc=$?
  got="rc=$rc output=$(cat "$WORK/output")"
  case "$want" in
    0) if [[ "$got" == "rc=0 output=" ]]; then pass "step: exit 0 passes"; else fail "step 0: $got"; fi ;;
    1) if [[ "$got" == "rc=1 output=" ]]; then pass "step: an error fails, and the last step opens the issue"; else fail "step 1: $got"; fi ;;
    3) if [[ "$got" == "rc=1 output=issued=true" ]]; then pass "step: a finding fails the step with issued=true"; else fail "step 3: $got"; fi ;;
  esac
done

if python3 - "$WORKFLOW" <<'EOF'; then pass "structure: runner, pins, credentials, tokens, label, last step"; else fail "structure (see the lines above)"; fi
import re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"]["check"]
errors = []
if job.get("runs-on") != "ubuntu-latest":
    errors.append("a public repository runs on GitHub-hosted runners only")
if set(wf["permissions"]) != {"contents", "issues"} or wf["permissions"]["contents"] != "read":
    errors.append(f"permissions: {wf['permissions']}")
for s in job["steps"]:
    if "uses" in s and not re.search(r"@[0-9a-f]{40}$", s["uses"]):
        errors.append(f"not pinned by SHA: {s['uses']}")
    if "uses" in s and s["uses"].startswith("actions/checkout@") and s["with"].get("persist-credentials") is not False:
        errors.append("the checkout keeps credentials")
    if "${{" in s.get("run", ""):
        errors.append(f"an expression in the run: block of {s.get('name')!r}")
check = [s for s in job["steps"] if s.get("name") == "Check the upstream releases"][0]
if check["env"].get("KKP_TOKEN") != "${{ secrets.KKP_FORK_READ_TOKEN }}":
    errors.append("KKP_TOKEN does not come from the secret KKP_FORK_READ_TOKEN")
last = [s for s in job["steps"] if s.get("name") == "Open the issue for a failed step"][0]
if "cancelled()" not in last["if"] or "steps.check.outputs.issued" not in last["if"]:
    errors.append("the last step does not run on a cancel, or does not skip after an issue")
if '"$ISSUE_LABEL"' not in last["run"]:
    errors.append("the last issue has no label")
if job["env"]["ISSUE_LABEL"] != "${{ github.event.inputs.dry_run != 'true' && 'ci-red:upstream-sync' || '' }}":
    errors.append("ISSUE_LABEL is not ci-red:upstream-sync outside a dry run")
for e in errors:
    print("  " + e)
sys.exit(1 if errors else 0)
EOF

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
