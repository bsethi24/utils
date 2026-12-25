#!/usr/bin/env bash
MASTER_DIR="/c/path/to/workspace/master"   # Update to your exact workspace/master path
LOG_FILE="/c/path/to/workspace/sync.log"

echo "=== Sync started: $(date) ===" >> "$LOG_FILE"

for dir in "$MASTER_DIR"/*/; do
  [ -d "$dir/.git" ] || continue
  repo=$(basename "$dir")

  # Skip empty repos (no commits yet)
  if ! git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1; then
    echo "SKIP (empty): $repo" >> "$LOG_FILE"
    continue
  fi

  # Skip if someone accidentally left uncommitted changes in master/
  if [ -n "$(git -C "$dir" status --porcelain)" ]; then
    echo "SKIP (dirty): $repo" >> "$LOG_FILE"
    continue
  fi

  # # Fetch and fast-forward pull only
  # if git -C "$dir" fetch --prune --quiet && git -C "$dir" pull --ff-only --quiet; then
    # echo "OK: $repo" >> "$LOG_FILE"
  # else
    # echo "FAILED: $repo" >> "$LOG_FILE"
  # fi
  
  # Fetch and fast-forward pull origin after Auto-detect whichever branch is currently checked out (master/amin)
  branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD)
  if git -C "$dir" fetch --prune --quiet && git -C "$dir" pull --ff-only origin "$branch" --quiet; then
    echo "OK: $repo" >> "$LOG_FILE"
  else
    echo "FAILED: $repo" >> "$LOG_FILE"
  fi

  # # Fetch and Auto-detect whichever branch is currently checked out (master/amin) and then hard reset to always mirror remote exactly (even if someone force-pushes):
  # branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD)
  # if git -C "$dir" fetch --prune --quiet && git -C "$dir" reset --hard "origin/$branch" --quiet; then
    # echo "OK: $repo" >> "$LOG_FILE"
  # else
    # echo "FAILED: $repo" >> "$LOG_FILE"
  # fi
 
done

echo "=== Sync finished: $(date) ===" >> "$LOG_FILE"





# ./workspace/sync_master.sh
