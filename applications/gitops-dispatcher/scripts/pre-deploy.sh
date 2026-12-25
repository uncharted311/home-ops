#!/bin/sh
set -eu

STATE_DIR="/opt/docker/gitops-dispatcher"
QUEUE_DIR="$STATE_DIR/queue"
LAST_FILE="$STATE_DIR/last_deployed_sha"
QUEUED_FILE="$STATE_DIR/queued_sha"
SEQ_FILE="$STATE_DIR/seq"
TMP_JOB=""

cleanup() {
  rc=$?
  if [ -n "$TMP_JOB" ]; then
    rm -f "$TMP_JOB"
  fi
  exit "$rc"
}
trap cleanup EXIT

mkdir -p "$QUEUE_DIR"
chmod 700 "$STATE_DIR" "$QUEUE_DIR"

REPO_ROOT="$(git -c safe.directory='*' rev-parse --show-toplevel)"
HEAD_SHA="$(git -c safe.directory='*' -C "$REPO_ROOT" rev-parse HEAD)"

if [ ! -f "$LAST_FILE" ] && [ ! -f "$QUEUED_FILE" ]; then
  printf '%s\n' "$HEAD_SHA" > "$LAST_FILE"
  printf '%s\n' "$HEAD_SHA" > "$QUEUED_FILE"
  chmod 600 "$LAST_FILE" "$QUEUED_FILE"
  echo "[gitops-pre] Initialized state at $HEAD_SHA (skipping initial mass deploy)"
  exit 0
fi

BASE_SHA=""
if [ -f "$QUEUED_FILE" ]; then
  BASE_SHA="$(tr -d '[:space:]' < "$QUEUED_FILE")"
elif [ -f "$LAST_FILE" ]; then
  BASE_SHA="$(tr -d '[:space:]' < "$LAST_FILE")"
fi

if [ -z "$BASE_SHA" ]; then
  printf '%s\n' "$HEAD_SHA" > "$QUEUED_FILE"
  chmod 600 "$QUEUED_FILE"
  echo "[gitops-pre] Empty base SHA; reset queued_sha to $HEAD_SHA"
  exit 0
fi

if [ "$BASE_SHA" = "$HEAD_SHA" ]; then
  echo "[gitops-pre] No new commits since $HEAD_SHA"
  exit 0
fi

if ! git -c safe.directory='*' -C "$REPO_ROOT" cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
  echo "[gitops-pre] ERROR: Base commit $BASE_SHA not found in git history (force-push or reclone?)." >&2
  echo "[gitops-pre] Recovery: inspect history, write desired base SHA to $QUEUED_FILE, and deploy affected stacks manually." >&2
  exit 1
fi

SEQ=0
if [ -f "$SEQ_FILE" ]; then
  RAW_SEQ="$(tr -d '[:space:]' < "$SEQ_FILE")"
  case "$RAW_SEQ" in
    ''|*[!0-9]*) SEQ=0 ;;
    *) SEQ=$((RAW_SEQ)) ;;
  esac
fi
SEQ=$((SEQ + 1))

TMP_JOB="$(mktemp "$QUEUE_DIR/.job.XXXXXX")"
{
  printf '# BASE=%s\n' "$BASE_SHA"
  printf '# HEAD=%s\n' "$HEAD_SHA"
  git -c core.quotePath=false -c safe.directory='*' -C "$REPO_ROOT" diff --no-renames --name-only "$BASE_SHA" "$HEAD_SHA"
} > "$TMP_JOB"
chmod 600 "$TMP_JOB"

JOB_NAME="$(printf '%010d_%s.job' "$SEQ" "$HEAD_SHA")"
mv "$TMP_JOB" "$QUEUE_DIR/$JOB_NAME"
TMP_JOB=""

printf '%s\n' "$SEQ" > "$SEQ_FILE"
printf '%s\n' "$HEAD_SHA" > "$QUEUED_FILE"
chmod 600 "$SEQ_FILE" "$QUEUED_FILE"
echo "[gitops-pre] Queued job $JOB_NAME ($BASE_SHA -> $HEAD_SHA)"
