#!/usr/bin/env bash


# Option 2: Updated curl + python Script (If gh CLI Is Not Installed)
# If gh is not available on your laptop, supply alm-github.com in API_BASE with /api/v3 appended, and set TARGET_DIR="./master":
# (If your org clones via SSH instead of HTTPS, change r['clone_url'] to r['ssh_url'].)


API_BASE="https://alm-github.com/api/v3"   # Enterprise REST API endpoint
ORG="org-name"                             # Organization name
TOKEN="YOUR_PERSONAL_ACCESS_TOKEN"         # Token generated on alm-github.com
TARGET_DIR="./master"                      # Clones directly into workspace/master/

mkdir -p "$TARGET_DIR" && cd "$TARGET_DIR" || exit 1

curl -s -H "Authorization: token $TOKEN" \
  "$API_BASE/orgs/$ORG/repos?per_page=100&page=1" | \
  python -c "import sys, json; [print(r['clone_url']) for r in json.load(sys.stdin)]" | \
while read -r url; do
  name=$(basename "$url" .git)
  if [ -d "$name" ]; then
    echo "SKIP (exists): $name"
  else
    echo "CLONING: $name"
    git clone "$url" || echo "FAILED: $name"
  fi
done


# cd workspace
# chmod +x git clone using curl and python.sh
# ./git clone using curl and python.sh
