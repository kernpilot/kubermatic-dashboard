#!/usr/bin/env bash
# upstream-check.sh: check whether this fork needs a new series branch, and
# open an issue when it does. The kubehz-upstream-check workflow runs it each
# week. It changes no branch: a person makes the new series (the steps are in
# the issue).
#
#   GH_TOKEN=<token> GITHUB_REPOSITORY=kernpilot/kubermatic-dashboard \
#     [KKP_TOKEN=<token>] kubehz/upstream-check.sh
#
# The model. This repository keeps one series branch per KKP version:
# kubehz/<version>-b51 = the upstream tag <version> of kubermatic/dashboard
# plus the kubehz patch commits. kubehz-cluster builds the dashboard-api
# image kkp/dashboard:<version> from it (clusters/.targets/kkp/b51/), and the
# KKP operator runs that image with the tag of its own version. So each KKP
# version needs a series branch here, and its image in Harbor before the KKP
# fork moves to that version. Updates come only by a new series from a newer
# upstream release, never by dependency bumps on a series.
#
# What the script reads (git ls-remote only, no clone):
#   S  the newest series branch kubehz/vX.Y.Z-b51 here (ORIGIN_URL)
#   K  the newest series branch kubehz/vX.Y.Z of the KKP fork (KKP_URL). That
#      repository is private: the read needs KKP_TOKEN. Without the token,
#      when the read fails, K is unknown, the minor of S counts instead, and
#      a warning says so. With the token, a failed read is an error.
#   U  the newest upstream release tag (vX.Y.Z) in the minor of K, or of S
#      (UPSTREAM_URL)
#   D  the default branch here
# Findings, each one an issue (one title per finding; an open issue with
# the same title gets a comment instead):
#   - a version in {U, K} that has no series branch here:
#     "upstream-sync: kubermatic-dashboard needs kubehz/<version>-b51"
#   - D is not the newest series branch:
#     "upstream-sync: make kubehz/<S>-b51 the default branch of kubermatic-dashboard"
#     (GitHub starts the schedule of this check, and Dependabot reads the
#     dependency graph, from the default branch).
#
# Environment: GH_TOKEN, GITHUB_REPOSITORY (the issues), KKP_TOKEN
# (optional), ISSUE_LABEL (the label of each issue; empty for none), PREFIX
# (the start of each title, e.g. "[dry run] "), RUN_URL, GITHUB_STEP_SUMMARY.
# ORIGIN_URL, KKP_URL and UPSTREAM_URL default to the GitHub repositories;
# the tests set them to local repositories.
#
# Exit 0: no finding. Exit 3: a finding; the issue is open. Other: an error
# (a read failed, or the issue helper failed).
# The backticks in single quotes are markdown code spans for the issue.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ORIGIN_URL="${ORIGIN_URL:-https://github.com/${GITHUB_REPOSITORY:?upstream-check: set GITHUB_REPOSITORY}.git}"
KKP_URL="${KKP_URL:-https://github.com/kernpilot/kubermatic.git}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/kubermatic/dashboard.git}"
PREFIX="${PREFIX:-}"
ISSUE_LABEL="${ISSUE_LABEL-ci-red:upstream-sync}"
RUN_URL="${RUN_URL:-}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
export GIT_TERMINAL_PROMPT=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

semver='[0-9]+\.[0-9]+\.[0-9]+'
newest() { sort -V | tail -n1; }

# S: the series branches here.
git ls-remote --heads "$ORIGIN_URL" 'refs/heads/kubehz/*' >"$tmp/origin" ||
  { echo "::error title=upstream-check::cannot read the branches of ${ORIGIN_URL}"; exit 1; }
mapfile -t series < <(sed -nE "s#^[0-9a-f]+\trefs/heads/kubehz/(v${semver})-b51\$#\1#p" "$tmp/origin" | sort -V)
[[ ${#series[@]} -gt 0 ]] || { echo "::error title=upstream-check::no series branch kubehz/vX.Y.Z-b51 in ${ORIGIN_URL}"; exit 1; }
S="${series[${#series[@]} - 1]}"
has_series() { printf '%s\n' "${series[@]}" | grep -qxF "$1"; }

# D: the default branch here.
D=$(git ls-remote --symref "$ORIGIN_URL" HEAD | sed -nE 's#^ref: refs/heads/(.+)\tHEAD$#\1#p')
[[ -n "$D" ]] || { echo "::error title=upstream-check::cannot read the default branch of ${ORIGIN_URL}"; exit 1; }

# K: the newest series of the KKP fork.
K=""
kkp_note=""
kkp_args=()
if [[ -n "${KKP_TOKEN:-}" ]]; then
  auth=$(printf 'x-access-token:%s' "$KKP_TOKEN" | base64 -w0)
  echo "::add-mask::${auth}"
  kkp_args=(-c "http.https://github.com/.extraheader=AUTHORIZATION: basic ${auth}")
fi
if git "${kkp_args[@]}" ls-remote --heads "$KKP_URL" 'refs/heads/kubehz/*' >"$tmp/kkp" 2>"$tmp/kkp.err"; then
  K=$(sed -nE "s#^[0-9a-f]+\trefs/heads/kubehz/(v${semver})\$#\1#p" "$tmp/kkp" | newest)
  [[ -n "$K" ]] || { echo "::error title=upstream-check::no series branch kubehz/vX.Y.Z in the KKP fork"; exit 1; }
elif [[ -n "${KKP_TOKEN:-}" ]]; then
  echo "::error title=upstream-check::cannot read the KKP fork with KKP_TOKEN: $(head -c 300 "$tmp/kkp.err" | tr '\n' ' ')"
  exit 1
else
  kkp_note="not read (no token: set the secret KKP_FORK_READ_TOKEN, contents read on kernpilot/kubermatic)"
  echo "::warning title=upstream-check::the KKP fork is private and KKP_TOKEN is not set; the check uses the minor of the newest series branch here (${S})"
fi

# U: the newest upstream release in the minor of K (or of S).
ref="${K:-$S}"
minor="${ref%.*}"
git ls-remote --tags --refs "$UPSTREAM_URL" "refs/tags/${minor}.*" >"$tmp/upstream" ||
  { echo "::error title=upstream-check::cannot read the tags of ${UPSTREAM_URL}"; exit 1; }
U=$(sed -nE "s#^[0-9a-f]+\trefs/tags/(v${semver})\$#\1#p" "$tmp/upstream" | grep -F "${minor}." | newest || true)
[[ -n "$U" ]] || { echo "::error title=upstream-check::upstream has no release tag in ${minor}"; exit 1; }

{
  printf '| | |\n|---|---|\n'
  printf '| newest series branch here | `kubehz/%s-b51` |\n' "$S"
  printf '| newest series of the KKP fork | %s |\n' "${K:+\`kubehz/$K\`}${kkp_note}"
  printf '| newest upstream release in %s | `%s` |\n' "$minor" "$U"
  printf '| default branch here | `%s` |\n' "$D"
} >"$tmp/versions.md"
cat "$tmp/versions.md" >>"$SUMMARY"
echo "series=${S} kkp=${K:-unknown} upstream=${U} default=${D}"

found=0
# issue <title> <body file>
issue() {
  "$HERE/open-issue.sh" "${PREFIX}$1" "$2" "$ISSUE_LABEL"
  found=$((found + 1))
}

# Finding 1: a version that kubehz needs, with no series branch.
mapfile -t needed < <(printf '%s\n' "$U" ${K:+"$K"} | sort -u -V)
for v in "${needed[@]}"; do
  has_series "$v" && continue
  body="$tmp/body-${v}.md"
  {
    if [[ "$v" == "$U" ]]; then
      printf 'Upstream kubermatic/dashboard released `%s`. This repository has no series branch `kubehz/%s-b51`.' "$v" "$v"
    else
      printf 'The KKP fork has the series `kubehz/%s`. This repository has no series branch `kubehz/%s-b51`.' "$v" "$v"
    fi
    if [[ -n "$K" && "$(printf '%s\n' "$v" "$K" | newest)" == "$K" && "$v" != "$K" ]]; then
      printf ' The KKP fork runs an older version (`%s`).' "$K"
    fi
    printf '\n\nThe KKP operator runs the dashboard-api image `docker.kubehz.in.net/kkp/dashboard` with the tag of its own version. So the image `kkp/dashboard:%s` must be in Harbor before the KKP fork moves to `%s` (`scripts/kkp/pinrev.sh` in kubehz-cluster checks it).\n\n' "$v" "$v"
    if ! git ls-remote --exit-code --tags --refs "$UPSTREAM_URL" "refs/tags/${v}" >/dev/null 2>&1; then
      printf '**Upstream has no tag `%s`.** A series needs the upstream release first.\n\n' "$v"
    fi
    cat "$tmp/versions.md"
    printf '\nThe steps, for a person (this check changes nothing):\n\n'
    printf '1. In a clone of this repository: `git fetch origin && git fetch https://github.com/kubermatic/dashboard.git tag %s tag %s`\n' "$v" "$S"
    printf '2. `git checkout -b kubehz/%s-b51 %s`\n' "$v" "$v"
    printf '3. Replay the patches of the newest series: `git cherry-pick -x %s..origin/kubehz/%s-b51`. Each patch carries its regression test; keep it. A conflict: keep the intent of the patch on the new upstream code (clusters/.targets/kkp/b51/README.md in kubehz-cluster names each patch).\n' "$S" "$S"
    printf '4. Carry the files of this check and the empty Dependabot config: `git checkout origin/%s -- .github/workflows/kubehz-upstream-check.yml kubehz/ .github/dependabot.yml`, then commit.\n' "$D"
    printf '5. Push `kubehz/%s-b51`, have it reviewed, and make it the default branch (Settings, General, Default branch).\n' "$v"
    printf '6. In kubehz-cluster, `clusters/.targets/kkp/b51/`: set `FROM quay.io/kubermatic/dashboard:%s@sha256:<digest>` and the labels in the Dockerfile, export the patch files again from the new branch (README.md there), and run `build.sh https://github.com/kernpilot/kubermatic-dashboard <full commit>` under the heavy lock.\n' "$v"
    printf '7. After the review, push the image id that build.sh printed ONCE (the kkp/ tags are immutable): `docker tag <image id> docker.kubehz.in.net/kkp/dashboard:%s && docker push docker.kubehz.in.net/kkp/dashboard:%s`, and read the pushed digest back. Do this before the KKP fork moves to `%s`.\n' "$v" "$v" "$v"
    printf '8. Close this issue.\n'
    [[ -z "$RUN_URL" ]] || printf '\nRun: %s\n' "$RUN_URL"
  } >"$body"
  issue "upstream-sync: kubermatic-dashboard needs kubehz/${v}-b51" "$body"
done

# Finding 2: the default branch is not the newest series.
if [[ "$D" != "kubehz/${S}-b51" ]]; then
  body="$tmp/body-default.md"
  {
    printf 'The default branch of this repository is `%s`, but the newest series branch is `kubehz/%s-b51`.\n\n' "$D" "$S"
    printf 'GitHub starts the schedule of this check from the default branch, and Dependabot reads the dependency graph of the default branch: its alerts are about `%s`, not about the series that kubehz builds.\n\n' "$D"
    printf '1. Carry the files of this check and the empty Dependabot config to `kubehz/%s-b51` (with a PR): `git checkout origin/%s -- .github/workflows/kubehz-upstream-check.yml kubehz/ .github/dependabot.yml`.\n' "$S" "$D"
    printf '2. Make `kubehz/%s-b51` the default branch (Settings, General, Default branch).\n' "$S"
    [[ -z "$RUN_URL" ]] || printf '\nRun: %s\n' "$RUN_URL"
  } >"$body"
  issue "upstream-sync: make kubehz/${S}-b51 the default branch of kubermatic-dashboard" "$body"
fi

if [[ $found -gt 0 ]]; then
  echo "upstream-check: ${found} finding(s); the issues are open"
  exit 3
fi
echo "upstream-check: kubehz/${S}-b51 is the newest series and the default branch, and upstream has no newer release in ${minor}"
