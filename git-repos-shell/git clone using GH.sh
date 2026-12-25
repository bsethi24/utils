#!/usr/bin/env bash
export GH_HOST="alm-github.com"   # Hostname only (no https://, no /org-name)
ORG="org-name"                    # Organization name from alm-github.com/org-name
TARGET_DIR="./master"             # Clones directly into workspace/master/

mkdir -p "$TARGET_DIR" && cd "$TARGET_DIR" || exit 1

gh repo list "$ORG" --limit 1000 --json nameWithOwner --jq '.[].nameWithOwner' | while read -r repo; do
  name="${repo##*/}"
  if [ -d "$name" ]; then
    echo "SKIP (exists): $name"
  else
    echo "CLONING: $repo"
    gh repo clone "$repo" "$name" || echo "FAILED: $repo"
  fi
done



# cd workspace
# chmod +x git clone using GH.sh
# ./git clone using GH.sh


# chmod +x clone_all.sh
# ./clone_all.sh
