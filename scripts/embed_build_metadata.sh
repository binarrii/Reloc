#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${SRCROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

resolve_short_commit() {
  local commit="${RELOC_GIT_COMMIT:-}"
  if [[ -z "$commit" ]] && command -v git >/dev/null 2>&1; then
    commit="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD 2>/dev/null || true)"
  fi
  if [[ -z "$commit" && -f "$REPO_ROOT/scripts/git_archive_commit.txt" ]]; then
    local raw_archive
    raw_archive="$(tr -d '[:space:]' < "$REPO_ROOT/scripts/git_archive_commit.txt" 2>/dev/null || true)"
    if [[ -n "$raw_archive" && "$raw_archive" != '$Format:'* ]]; then
      commit="$raw_archive"
    fi
  fi
  printf '%s' "$commit" | LC_ALL=C tr 'A-F' 'a-f' | LC_ALL=C tr -cd '0-9a-f' | cut -c1-7
}

COMMIT_SHORT="$(resolve_short_commit)"

if [[ "${1:-}" == "--print-commit" ]]; then
  printf '%s\n' "$COMMIT_SHORT"
  exit 0
fi

OUT_HEADER="${1:?usage: embed_build_metadata.sh <out-header-path> | --print-commit}"
mkdir -p "$(dirname "$OUT_HEADER")"
TMP_HEADER="${OUT_HEADER}.tmp.$$"
printf '#pragma once\n#define RL_GIT_COMMIT_SHORT "%s"\n' "$COMMIT_SHORT" > "$TMP_HEADER"

if [[ ! -f "$OUT_HEADER" ]] || ! cmp -s "$TMP_HEADER" "$OUT_HEADER"; then
  mv "$TMP_HEADER" "$OUT_HEADER"
else
  rm -f "$TMP_HEADER"
fi
