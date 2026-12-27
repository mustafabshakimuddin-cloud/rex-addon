#!/usr/bin/env bash
# Reel's AetherEngine fork (Fake HDR) against the original engine's newest release.
#
#   engine-sync.sh plan      decides what the sync does today (writes to $GITHUB_OUTPUT)
#   engine-sync.sh prepare   leaves the engine to test in ./engine (the fork branch, or it merged with the release)
#   engine-sync.sh gate      fails unless the engine Reel pins carries the newest release
#   engine-sync.sh bump SHA  points app/project.yml at SHA
#
# The fork tracks the newest release tag (X.Y.Z), not upstream main: releases are what the engine's author
# ships to its own apps, while main moves many times a day and can be mid-change.
set -euo pipefail

FORK="${FORK:-mustafabshakimuddin-cloud/AetherEngine}"
FORK_BRANCH="${FORK_BRANCH:-reel/sdr-to-hdr}"
UPSTREAM="${UPSTREAM:-superuser404notfound/AetherEngine}"
PROJECT="${PROJECT:-app/project.yml}"
ROOT="$(pwd)"
out() { if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1=$2" >> "$GITHUB_OUTPUT"; fi; echo "$1=$2"; }

pinned() { awk '/^  AetherEngine:/{f=1} f && /revision:/{print $2; exit}' "$ROOT/$PROJECT"; }

latest_tag() {
  git ls-remote --tags --refs "https://github.com/$UPSTREAM" \
    | awk '{sub("refs/tags/","",$2); print $2}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1
}

# A repository in ./engine with the newest tag, the pinned commit and the fork branch.
fetch_all() {
  TAG="$(latest_tag)"; [ -n "$TAG" ] || { echo "::error::no release tag found upstream"; exit 1; }
  PINNED="$(pinned)"; [ -n "$PINNED" ] || { echo "::error::no AetherEngine revision in $PROJECT"; exit 1; }
  rm -rf "$ROOT/engine"; git init -q "$ROOT/engine"; cd "$ROOT/engine"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git remote add fork "https://github.com/$FORK"
  git remote add upstream "https://github.com/$UPSTREAM"
  git fetch -q upstream "+refs/tags/$TAG:refs/tags/$TAG"
  git fetch -q fork "+refs/heads/$FORK_BRANCH:refs/remotes/fork/branch"
  git fetch -q fork "$PINNED" || git fetch -q upstream "$PINNED"
  TIP="$(git rev-parse fork/branch)"
}

has() { git merge-base --is-ancestor "$1" "$2"; }

# ENGINE_REF (a fork branch, an upstream tag or a commit) runs only the engine's tests on it: nothing is
# merged, landed, released or alerted. Used to tell a flaky or upstream test from a break in the fork.
test_only() {
  rm -rf "$ROOT/engine"; git init -q "$ROOT/engine"; cd "$ROOT/engine"
  git remote add fork "https://github.com/$FORK"
  git remote add upstream "https://github.com/$UPSTREAM"
  git fetch -q upstream "+refs/tags/$ENGINE_REF:refs/tags/$ENGINE_REF" 2>/dev/null \
    || git fetch -q fork "+refs/heads/$ENGINE_REF:refs/remotes/fork/ref" 2>/dev/null \
    || git fetch -q fork "$ENGINE_REF" || git fetch -q upstream "$ENGINE_REF"
  git checkout -q --detach FETCH_HEAD
  git log --oneline -1
}

case "${1:-}" in
  plan)
    if [ -n "${ENGINE_REF:-}" ]; then out action test-only; out tag "$ENGINE_REF"; exit 0; fi
    fetch_all
    out tag "$TAG"; out pinned "$PINNED"; out tip "$TIP"
    if has "$TAG" "$PINNED"; then
      out action up-to-date
    elif ! has "$PINNED" "$TIP"; then
      # Merging into the branch would drop changes Reel ships today.
      out action branch-lost-pin
    elif has "$TAG" "$TIP"; then
      out action adopt
    else
      git checkout -q --detach "$TIP"
      if git merge -q --no-commit --no-ff "$TAG" >/dev/null 2>&1; then
        git merge --abort 2>/dev/null || true
        out action merge
      else
        CONFLICTS="$(git diff --name-only --diff-filter=U | tr '\n' ' ')"
        git merge --abort 2>/dev/null || true
        out action conflict
        out conflicts "${CONFLICTS:-unknown (the merge stopped without naming files)}"
      fi
    fi
    ;;
  prepare)
    if [ -n "${ENGINE_REF:-}" ]; then test_only; exit 0; fi
    fetch_all
    git checkout -q --detach "$TIP"
    if ! has "$TAG" "$TIP"; then
      git merge -q --no-edit -m "Merge upstream $TAG into $FORK_BRANCH" "$TAG"
    fi
    git log --oneline -3
    ;;
  gate)
    fetch_all
    if has "$TAG" "$PINNED"; then
      echo "The engine Reel pins ($PINNED) carries the newest upstream release $TAG."
    else
      echo "::error::Reel pins engine ${PINNED:0:7}, which does not carry upstream $TAG. The release waits until the engine sync brings the fork up to date."
      exit 1
    fi
    ;;
  bump)
    SHA="${2:?usage: bump SHA [TAG]}"; TAG="${3:-}"
    python3 - "$ROOT/$PROJECT" "$SHA" "$TAG" <<'PY'
import re, sys
path, sha, tag = sys.argv[1:4]
s = open(path).read()
s, n = re.subn(r'(\n  AetherEngine:\n(?:    .*\n)*?    revision: )[0-9a-f]{40}', r'\g<1>' + sha, s, count=1)
if n != 1: sys.exit("revision line not found")
if tag:
    s = re.sub(r'(kept as a separate repo: )[0-9][0-9.]* plus', r'\g<1>' + tag + ' plus', s, count=1)
open(path, 'w').write(s)
PY
    git -C "$ROOT" diff --stat
    ;;
  *) echo "usage: $0 plan|prepare|gate|bump SHA [TAG]"; exit 2 ;;
esac
