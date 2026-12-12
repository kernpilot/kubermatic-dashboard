#!/usr/bin/env bash
# upstream-check_test.sh: tests for kubehz/upstream-check.sh and the run:
# blocks of .github/workflows/kubehz-upstream-check.yml, against local
# repositories (this fork, the KKP fork, upstream) and a local stub of the
# GitHub API. No network. Needs python3 with PyYAML, curl and jq.
#
#   kubehz/upstream-check_test.sh
#
# A git wrapper on PATH logs each git command line and the auth header in
# its environment, so the tests see which read gets which token.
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
T="upstream-sync: kubermatic-dashboard needs a hand"
MARK='<!-- kubehz-upstream-check -->'

# The stub API. $WORK/extra.json, when it exists, adds answers or replaces them.
cat >"$WORK/stub.py" <<'EOF'
import json, os, sys, http.server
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
        if os.path.exists(f"{work}/extra.json"):
            answers.update(json.load(open(f"{work}/extra.json")))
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
body() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.body' "$WORK/requests.jsonl"; }
labels() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels' "$WORK/requests.jsonl" | sort -u; }

# The git wrapper: one line per command, "<arguments><TAB><key><TAB><value>"
# of GIT_CONFIG_KEY_0 and GIT_CONFIG_VALUE_0.
REAL_GIT=$(command -v git)
mkdir -p "$WORK/bin"
cat >"$WORK/bin/git" <<EOF
#!/bin/sh
printf '%s\t%s\t%s\n' "\$*" "\${GIT_CONFIG_KEY_0:-}" "\${GIT_CONFIG_VALUE_0:-}" >>"$WORK/git.log"
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$WORK/bin/git"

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
for b in kubehz/v1.0.1 kubehz/v1.0.2 kubehz/ci-fixes; do ref kkp "refs/heads/$b"; done
# public_has <text>: the text is in a public output of the last run (the log,
# the step summary or the issue body).
public_has() { grep -qF -- "$1" <<<"$OUT"$'\n'"$(cat "$WORK/summary")"$'\n'"$(body)"; }

# run_check [VAR=value...]: run the script; sets rc and OUT.
run_check() {
  : >"$WORK/requests.jsonl"
  : >"$WORK/summary"
  : >"$WORK/git.log"
  rc=0
  OUT=$(env PATH="$WORK/bin:$PATH" GH_TOKEN=t GITHUB_REPOSITORY=o/r GITHUB_API_URL="$API" GITHUB_STEP_SUMMARY="$WORK/summary" \
    ORIGIN_URL="$WORK/origin.git" KKP_URL="$WORK/kkp.git" UPSTREAM_URL="$WORK/upstream.git" \
    RUN_URL=https://example.test/run "$@" "$SCRIPT" 2>&1) || rc=$?
}
short() { tail -n 3 <<<"$1" | tr '\n' ' '; }
sections() { grep -c '^### ' <<<"$(body)" || true; }
# has <text> / has_line <line>: the issue body has the text, or the whole
# line. A here-string, not a pipe: with pipefail, grep -q that stops early
# can fail the writer of a long body.
has() { grep -qF -- "$1" <<<"$(body)"; }
has_line() { grep -qxF -- "$1" <<<"$(body)"; }

# Up to date: no issue. The rc tag and the other minor do not count.
run_check
if [[ $rc -eq 0 && -z "$(titles)" && "$OUT" == *"series=v1.0.2 kkp=read upstream=v1.0.2 default=kubehz/v1.0.2-b51"* ]] &&
  grep -qF '| newest upstream release in v1.0 | `v1.0.2` |' "$WORK/summary"; then
  pass "up to date: exit 0, no issue, the versions in the job summary"
else fail "up to date: rc=$rc issues=[$(titles)] $(short "$OUT")"; fi

# Upstream has a newer release in the minor: one labelled issue with the steps.
ref upstream refs/tags/v1.0.3
run_check
if [[ $rc -eq 3 && "$(titles)" == "$T" && "$(labels)" == '["ci-red:upstream-sync"]' && "$(body | head -n1)" == "$MARK" ]]; then
  pass "upstream v1.0.3: exit 3 and one labelled issue with the constant title and the marker line"
else fail "upstream newer: rc=$rc issues=[$(titles)] labels=$(labels) $(short "$OUT")"; fi
if has_line '### A newer upstream release exists: v1.0.3' &&
  has 'git cherry-pick -x v1.0.2..origin/kubehz/v1.0.2-b51' &&
  has 'the image `kkp/dashboard:v1.0.3` must be in the registry' &&
  has 'before the KKP fork moves to `v1.0.3`' &&
  has '| the KKP fork | read (this public repository does not name its versions) |' &&
  ! public_has 'kubehz/v1.0.2`' && ! public_has 'kubehz/v1.0.2 '; then
  pass "upstream v1.0.3: the issue names the upstream release, the cherry-pick range and the image, not the KKP series"
else fail "upstream newer: body=$(body | head -n 12 | tr '\n' ' ')"; fi

# The KKP fork moved to v1.0.3 too: still one issue with one section.
ref kkp refs/heads/kubehz/v1.0.3
run_check
if [[ $rc -eq 3 && "$(titles)" == "$T" && "$(sections)" -eq 1 ]]; then pass "KKP and upstream at v1.0.3: one issue, one section"; else fail "K = U: rc=$rc issues=[$(titles)] sections=$(sections)"; fi

# The KKP fork has a series that upstream did not release: one issue with a
# section for the upstream release and one for the KKP fork. The private
# version v1.0.4 and the other branch names of the KKP fork are in no public
# output: not in the log, the step summary or the issue.
ref kkp refs/heads/kubehz/v1.0.4
run_check
if [[ $rc -eq 3 && "$(titles)" == "$T" && "$(sections)" -eq 2 ]] &&
  has_line '### A newer upstream release exists: v1.0.3' &&
  has_line '### The KKP fork runs a version without a series branch here' &&
  has 'the image `kkp/dashboard:<version>` must be in the registry'; then
  pass "KKP v1.0.4 without an upstream tag: one issue, a section for the upstream release and one for the KKP fork"
else fail "K > U: rc=$rc issues=[$(titles | tr '\n' '|')] sections=$(sections)"; fi
if ! public_has 'v1.0.4' && ! public_has 'ci-fixes' && ! public_has 'kubehz/v1.0.3`' && [[ "$OUT" == *"kkp=read"* ]]; then
  pass "the private KKP fork: no version or branch name of it in the log, the summary or the issue"
else fail "KKP names leak: $(grep -nE 'v1\.0\.4|ci-fixes' <<<"$OUT"$'\n'"$(cat "$WORK/summary")"$'\n'"$(body)" | head -n 3 | tr '\n' ' ')"; fi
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
if [[ $rc -eq 3 && "$(titles)" == "$T" ]] && has_line '### Make kubehz/v1.0.3-b51 the default branch' &&
  has 'git checkout origin/kubehz/v1.0.1-b51 -- .github/workflows/kubehz-upstream-check.yml kubehz/'; then
  pass "a stale default branch: the issue says how to move it"
else fail "default branch: rc=$rc issues=[$(titles)]"; fi

# The issue of the check is open: a comment, no new issue.
jq -n --arg m "$MARK" '{"GET /repos/o/r/issues": [200, [{number: 7, title: "upstream-sync: kubermatic-dashboard needs a hand",
  user: {login: "github-actions[bot]"}, body: ($m + "\n\nold"), labels: [{name: "ci-red:upstream-sync"}]}]],
  "POST /repos/o/r/issues/7/comments": [201, {html_url: "https://example.test/o/r/issues/7#c1"}]}' >"$WORK/extra.json"
run_check
if [[ $rc -eq 3 && -z "$(titles)" && "$(jq -r 'select(.method == "POST") | .path' "$WORK/requests.jsonl")" == /repos/o/r/issues/7/comments ]]; then
  pass "the open issue of the check gets a comment"
else fail "comment: rc=$rc issues=[$(titles)] $(short "$OUT")"; fi
# A person opened an issue with the same title: the check does not use it.
jq -n --arg m "$MARK" '{"GET /repos/o/r/issues": [200, [{number: 8, title: "upstream-sync: kubermatic-dashboard needs a hand",
  user: {login: "someone"}, body: ($m + "\n\ncopied"), labels: [{name: "ci-red:upstream-sync"}]}]]}' >"$WORK/extra.json"
run_check
if [[ $rc -eq 3 && "$(titles)" == "$T" && -z "$(jq -r 'select(.path | endswith("/comments")) | .path' "$WORK/requests.jsonl")" ]]; then
  pass "an issue of a person with the same title is not used: a new issue"
else fail "identity: rc=$rc issues=[$(titles)] $(short "$OUT")"; fi
rm -f "$WORK/extra.json"
git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/kubehz/v1.0.3-b51

# The tokens. GH_TOKEN goes to the two reads of this repository, KKP_TOKEN to
# the read of the KKP fork, no token to upstream. Each as the auth header in
# the environment of the one git command; never on a command line or in the
# output.
run_check GH_TOKEN=origin-secret KKP_TOKEN=kkp-secret
hdr() { printf 'AUTHORIZATION: basic %s' "$(printf 'x-access-token:%s' "$1" | base64 -w0)"; }
key=http.https://github.com/.extraheader
# reads <repository>: the key and the header of each git command that reads it.
reads() { awk -F '\t' -v r="$WORK/$1.git" 'index($1, r) { print $2 "|" $3 }' "$WORK/git.log" | sort -u; }
if [[ $rc -eq 0 && "$(reads origin)" == "${key}|$(hdr origin-secret)" &&
  "$(awk -F '\t' -v r="$WORK/origin.git" 'index($1, r)' "$WORK/git.log" | wc -l)" -eq 2 &&
  "$(reads kkp)" == "${key}|$(hdr kkp-secret)" && "$(reads upstream)" == "|" ]]; then
  pass "tokens: GH_TOKEN for both reads of this repository, KKP_TOKEN for the KKP fork, none for upstream"
else fail "tokens: rc=$rc log=$(tr '\t\n' '| ' <"$WORK/git.log")"; fi
secrets_re="secret|$(printf 'x-access-token:origin-secret' | base64 -w0 | cut -c1-16)|$(printf 'x-access-token:kkp-secret' | base64 -w0 | cut -c1-16)"
if ! cut -f1 "$WORK/git.log" | grep -qE "$secrets_re" && ! grep -qE "$secrets_re" <<<"$OUT"; then
  pass "tokens: not on a git command line, not in the output"
else fail "tokens leak: args=$(cut -f1 "$WORK/git.log" | tr '\n' '|') out=$(short "$OUT")"; fi
run_check GH_TOKEN=""
if [[ $rc -eq 0 && "$(reads origin)" == "|" ]]; then pass "tokens: without GH_TOKEN, no header"; else fail "no GH_TOKEN: rc=$rc $(reads origin)"; fi

# The KKP fork cannot be read. Without a token: a warning, and the minor of
# the series here. With a token: an error.
run_check KKP_URL="$WORK/missing.git"
if [[ $rc -eq 0 && "$OUT" == *"::warning"*"KKP_TOKEN is not set"* && "$OUT" == *"kkp=not-read"* ]] &&
  grep -qF 'not read (no token' "$WORK/summary"; then
  pass "no token: a warning, the minor of the series here, and the job summary says so"
else fail "no token: rc=$rc $(short "$OUT")"; fi
run_check KKP_URL="$WORK/missing%20.git" KKP_TOKEN=secret-token
if [[ $rc -eq 1 && "$OUT" == *"::error"*"cannot read the KKP fork"* && -z "$(titles)" && "$OUT" != *"secret-token"* ]]; then
  pass "a token and a failed read: exit 1, no issue, the token is not in the output"
else fail "token read fails: rc=$rc $(short "$OUT")"; fi
if [[ "$OUT" != *"missing"* && "$OUT" != *"$WORK"* && "$OUT" == *"this public log does not show its error"* ]]; then
  pass "a failed read of the KKP fork: the git error (it names the private repository) is not in the output"
else fail "KKP error leak: $(grep '^::error' <<<"$OUT")"; fi
run_check ORIGIN_URL="$WORK/missing%20.git"
if [[ $rc -eq 1 && "$(grep -c '^::error' <<<"$OUT")" -eq 1 && "$(grep '^::error' <<<"$OUT")" == *"cannot read the branches of"*"missing%2520.git"* ]]; then
  pass "this repository cannot be read: exit 1, and the annotation is escaped (% as %25)"
else fail "origin read: rc=$rc $(grep '^::error' <<<"$OUT")"; fi

# A dry run: the title starts with [dry run], another marker, no label.
ref upstream refs/tags/v1.0.4
run_check PREFIX="[dry run] " ISSUE_LABEL="" ISSUE_MARKER='<!-- kubehz-upstream-check:dry-run -->'
if [[ $rc -eq 3 && "$(titles)" == "[dry run] $T" && "$(labels)" == null &&
  "$(body | head -n1)" == '<!-- kubehz-upstream-check:dry-run -->' ]]; then
  pass "dry run: [dry run] title, another marker, no label"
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
    1) if [[ "$got" == "rc=1 output=" ]]; then pass "step: an error fails, and the last step comments on the issue"; else fail "step 1: $got"; fi ;;
    3) if [[ "$got" == "rc=1 output=issued=true" ]]; then pass "step: a finding fails the step with issued=true"; else fail "step 3: $got"; fi ;;
  esac
done

if python3 - "$WORKFLOW" "$SCRIPT" <<'EOF'; then pass "structure: runner, pins, credentials, tokens, label, marker, one title, last step"; else fail "structure (see the lines above)"; fi
import re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
script = open(sys.argv[2]).read()
job = wf["jobs"]["check"]
errors = []
if job.get("runs-on") != "ubuntu-latest":
    errors.append("the job runs on GitHub-hosted runners only")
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
if check["env"].get("GH_TOKEN") != "${{ github.token }}":
    errors.append("the reads of this repository do not get GITHUB_TOKEN")
last = [s for s in job["steps"] if s.get("name") == "Open the issue for a failed step"][0]
if "cancelled()" not in last["if"] or "steps.check.outputs.issued" not in last["if"]:
    errors.append("the last step does not run on a cancel, or does not skip after an issue")
if '"$ISSUE_LABEL"' not in last["run"]:
    errors.append("the last issue has no label")
title = "upstream-sync: kubermatic-dashboard needs a hand"
if f'"${{PREFIX}}{title}"' not in last["run"] or f'TITLE="${{PREFIX}}{title}"' not in script:
    errors.append("the last step and the script do not use the one title")
if job["env"]["ISSUE_LABEL"] != "${{ github.event.inputs.dry_run != 'true' && 'ci-red:upstream-sync' || '' }}":
    errors.append("ISSUE_LABEL is not ci-red:upstream-sync outside a dry run")
if job["env"].get("ISSUE_MARKER") != "${{ github.event.inputs.dry_run == 'true' && '<!-- kubehz-upstream-check:dry-run -->' || '<!-- kubehz-upstream-check -->' }}":
    errors.append(f"ISSUE_MARKER: {job['env'].get('ISSUE_MARKER')}")
if 'KKP_URL="${KKP_URL:-https://github.com/${GITHUB_REPOSITORY%%/*}/kubermatic.git}"' not in script:
    errors.append("the KKP fork is not the repository kubermatic of the same owner")
if '"$KKP_TOKEN"' in script or "kkp_args" in script or re.search(r"git -c [^\n]*extraheader", script):
    errors.append("a token can reach a git command line")
for e in errors:
    print("  " + e)
sys.exit(1 if errors else 0)
EOF

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
