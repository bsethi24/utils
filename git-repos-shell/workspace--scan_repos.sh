#!/usr/bin/env bash
set -o pipefail

# ==============================================================================
# CONFIGURATION (Single Source of Truth)
# ==============================================================================
readonly MASTER_DIR="./master"
readonly DOCS_DIR="./docs/repos"
readonly GRAPHS_DIR="./docs/graphs"
readonly RUNS_DIR="./docs/runs"

# Housekeeping/non-code extensions expected to be skipped by Graphify
readonly EXPECTED_SKIPS_CSV=".md,.txt,.gitignore,.gitattributes,.editorconfig,.dockerignore,.license,.png,.jpg,.jpeg,.svg,.ico,.pdf,.lock"

# Pause between Claude calls (seconds) to avoid corporate API/Lorica throttling
readonly CLAUDE_SLEEP_SEC=2

# ==============================================================================
# ARGUMENT PARSING: ./scan_repos.sh [repo_name] [--force]
# ==============================================================================
TARGET_REPO=""
FORCE_RESCAN=0

for arg in "$@"; do
  case "$arg" in
    --force) FORCE_RESCAN=1 ;;
    *)       TARGET_REPO="$arg" ;;
  esac
done

# ==============================================================================
# PRE-FLIGHT CHECKS
# ==============================================================================
PYTHON_BIN=$(command -v python3 || command -v python)
for cmd in git graphify claude; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required command '$cmd' not found in PATH." >&2
    exit 1
  fi
done
if [ -z "$PYTHON_BIN" ]; then
  echo "ERROR: Python (python3 or python) is required for auditing." >&2
  exit 1
fi

mkdir -p "$DOCS_DIR" "$GRAPHS_DIR" "$RUNS_DIR"

readonly RUN_TS=$(date +"%Y%m%d_%H%M%S")
readonly RUN_LOG="$RUNS_DIR/scan_${RUN_TS}.log"
readonly SUMMARY_CSV="$RUNS_DIR/SCAN_SUMMARY_${RUN_TS}.csv"
readonly SUMMARY_MD="$RUNS_DIR/SCAN_SUMMARY_${RUN_TS}.md"
readonly LATEST_MD="./docs/LATEST_SUMMARY.md"

log() {
  local msg="[$(date +"%Y-%m-%d %H:%M:%S")] $1"
  echo "$msg" | tee -a "$RUN_LOG"
}

print_legend() {
  cat <<'EOF' | tee -a "$RUN_LOG"
================================================================================
REFERENCE LEGEND (Modes & Statuses)
--------------------------------------------------------------------------------
GRAPHIFY MODE (HOW the graph was built):
  CODE_ONLY              : Fast offline AST scan (0 LLM tokens). Normal for Java/Python repos.
  FULL_SEMANTIC_FALLBACK : --code-only found 0 nodes; auto-ran /graphify (e.g., devops, transform).
  FALLBACK_FAILED        : Both passes found 0 nodes. Check docs/graphs/<repo>/graphify_fallback.err.
  NONE                   : Empty Git repo (0 commits); Graphify skipped.

COVERAGE STATUS (WHAT was indexed vs. skipped):
  FULL_COVERAGE          : 100% of Git extensions indexed (0 skipped). No action needed.
  EXPECTED_SKIP_ONLY     : Only housekeeping files skipped (.md, .gitignore, images). No action needed.
  PARTIAL_SKIP           : Config/template files skipped (e.g., .yml, .properties). Check <repo>.md.
  GRAPHIFY_EMPTY         : 0 files indexed even after fallback. Needs manual inspection.
  EMPTY_REPO             : 0 commits in Git. Logged and skipped automatically.
================================================================================
EOF
}

# Reusable audit function: compares Git tracked files vs graph.json (Python 3.10+ safe)
audit_graph() {
  local repo_dir="$1"
  local graph_json_path="$2"

  git -C "$repo_dir" ls-files | "$PYTHON_BIN" -c '
import sys, os, json

graph_path = sys.argv[1]
expected_skips = set(sys.argv[2].split(","))

def get_ext(path):
    base = os.path.basename(path.strip())
    if not base:
        return None
    if "." in base:
        return "." + base.rsplit(".", 1)[1].lower()
    return "(no-extension)"

git_files = [line.strip() for line in sys.stdin if line.strip()]
git_exts = sorted({get_ext(f) for f in git_files if get_ext(f)})

graph_files = set()
if os.path.isfile(graph_path):
    try:
        with open(graph_path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        for node in data.get("nodes", []):
            sf = node.get("source_file")
            if sf:
                graph_files.add(sf.replace("\\", "/"))
    except Exception:
        pass

graph_exts = sorted({get_ext(f) for f in graph_files if get_ext(f)})
skipped_exts = sorted(set(git_exts) - set(graph_exts))
unexpected_skips = sorted(set(skipped_exts) - expected_skips)

if len(graph_files) == 0:
    status = "GRAPHIFY_EMPTY"
elif len(skipped_exts) == 0:
    status = "FULL_COVERAGE"
elif len(unexpected_skips) == 0:
    status = "EXPECTED_SKIP_ONLY"
else:
    status = "PARTIAL_SKIP"

skipped_str = "|".join(skipped_exts)
print(f"{status},{len(git_files)},{len(git_exts)},{len(graph_files)},{len(graph_exts)},{len(skipped_exts)},{skipped_str}")
' "$graph_json_path" "$EXPECTED_SKIPS_CSV"
}

# Collect target repo directories for accurate [X/N] progress counter
REPO_DIRS=()
for dir in "$MASTER_DIR"/*/; do
  [ -d "$dir/.git" ] || continue
  repo=$(basename "$dir")
  if [ -n "$TARGET_REPO" ] && [ "$repo" != "$TARGET_REPO" ]; then
    continue
  fi
  REPO_DIRS+=("$dir")
done

readonly TOTAL_REPOS=${#REPO_DIRS[@]}
if [ "$TOTAL_REPOS" -eq 0 ]; then
  echo "ERROR: No matching Git repositories found in $MASTER_DIR (Target: ${TARGET_REPO:-ALL})." >&2
  exit 1
fi

log "=== Repo Scan Started (Target: ${TARGET_REPO:-ALL} | Count: $TOTAL_REPOS | Force: $FORCE_RESCAN) ==="
log "Run Artifacts: $RUN_LOG | $SUMMARY_CSV | $SUMMARY_MD"
print_legend

# Initialize timestamped CSV
echo "repo,graphify_mode,status,git_files,git_ext_count,graphify_files,graphify_ext_count,skipped_ext_count,skipped_extensions,claude_status,notes" > "$SUMMARY_CSV"

# ==============================================================================
# MAIN LOOP
# ==============================================================================
CURRENT=0
for dir in "${REPO_DIRS[@]}"; do
  CURRENT=$((CURRENT + 1))
  repo=$(basename "$dir")

  log "--------------------------------------------------"
  log "[$CURRENT/$TOTAL_REPOS] REPO: $repo"

  out_file="$DOCS_DIR/$repo.md"
  repo_graph_dir="$GRAPHS_DIR/$repo"
  graph_json="$repo_graph_dir/graphify-out/graph.json"
  graph_report="$repo_graph_dir/graphify-out/GRAPH_REPORT.md"

  graphify_mode="CODE_ONLY"
  run_notes="Standard --code-only AST pass"

  # 1. Handle empty repositories
  if ! git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1; then
    log "  STATUS: Empty repository (no commits)."
    [ ! -f "$out_file" ] && echo -e "# $repo\n\n**Status:** Empty repository (no commits)." > "$out_file"
    echo "$repo,NONE,EMPTY_REPO,0,0,0,0,0,,SKIPPED_EMPTY,\"Empty Git repo (0 commits)\"" >> "$SUMMARY_CSV"
    continue
  fi

  # 2. Deterministic Git file-extension inventory
  file_inventory=$(git -C "$dir" ls-files | awk -F/ '{
    name=$NF
    if (name ~ /\./) {
      sub(/.*\./, ".", name)
      ext=tolower(name)
    } else {
      ext="(no-extension)"
    }
    count[ext]++
    total++
  } END {
    printf "Total tracked files: %d\n", total
    for (e in count) printf "- %s: %d\n", e, count[e]
  }' | sort)

  # 3. Run Graphify (--code-only + cluster-only --no-label)
  mkdir -p "$repo_graph_dir"
  if [ -f "$graph_json" ] && [ "$FORCE_RESCAN" -eq 0 ]; then
    log "  GRAPHIFY: Existing graph.json found, reusing."
  else
    log "  GRAPHIFY: Running: graphify extract \"$dir\" --code-only --out \"$repo_graph_dir\""
    graphify extract "$dir" --code-only --out "$repo_graph_dir" >>"$RUN_LOG" 2>"$repo_graph_dir/graphify.err"
    log "  GRAPHIFY: Running: graphify cluster-only \"$dir\" --no-label --out \"$repo_graph_dir\""
    graphify cluster-only "$dir" --no-label --out "$repo_graph_dir" >>"$RUN_LOG" 2>>"$repo_graph_dir/graphify.err"
    if [ -f "$graph_report" ]; then
      rm -f "$repo_graph_dir/graphify.err"
      log "  GRAPHIFY: Completed --code-only pass."
    else
      log "  GRAPHIFY: No GRAPH_REPORT.md produced by --code-only."
    fi
  fi

  # 4. First Audit (after --code-only)
  audit_line=$(audit_graph "$dir" "$graph_json")
  IFS=',' read -r g_status git_files git_ext_cnt graph_files graph_ext_cnt skip_ext_cnt skip_exts <<< "$audit_line"
  log "  AUDIT (Pass 1): status=$g_status | git_files=$git_files ($git_ext_cnt exts) | graphify_files=$graph_files ($graph_ext_cnt exts)"

  # 4b. Automatic Full /graphify Fallback if GRAPHIFY_EMPTY
  if [ "$g_status" = "GRAPHIFY_EMPTY" ]; then
    log "  FALLBACK TRIGGERED: Reason='--code-only indexed 0 AST nodes (likely config/YAML/J2/XML repo)'"
    log "  FALLBACK CMD: claude -p \"/graphify ./master/$repo\" --permission-mode acceptEdits --allowedTools \"Read,Glob,Grep,Bash,Write\""

    claude -p "/graphify ./master/$repo" \
      --permission-mode acceptEdits \
      --allowedTools "Read,Glob,Grep,Bash,Write" \
      >>"$RUN_LOG" 2>"$repo_graph_dir/graphify_fallback.err"

    # Relocate graphify-out/ into docs/graphs/<repo>/ to keep master/ 100% clean
    if [ -d "./master/$repo/graphify-out" ]; then
      rm -rf "$repo_graph_dir/graphify-out"
      mv "./master/$repo/graphify-out" "$repo_graph_dir/graphify-out"
      log "  FALLBACK CLEANUP: Moved ./master/$repo/graphify-out -> $repo_graph_dir/graphify-out"
    elif [ -d "./graphify-out" ]; then
      rm -rf "$repo_graph_dir/graphify-out"
      mv "./graphify-out" "$repo_graph_dir/graphify-out"
      log "  FALLBACK CLEANUP: Moved ./graphify-out -> $repo_graph_dir/graphify-out"
    fi

    # Verify master/<repo> is still clean
    if [ -n "$(git -C "$dir" status --porcelain)" ]; then
      log "  WARNING: master/$repo has untracked/modified files after fallback. Check git status."
    else
      log "  VERIFY: master/$repo working tree is 100% clean."
    fi

    # Re-audit graph.json after fallback
    audit_line=$(audit_graph "$dir" "$graph_json")
    IFS=',' read -r g_status git_files git_ext_cnt graph_files graph_ext_cnt skip_ext_cnt skip_exts <<< "$audit_line"

    if [ "$g_status" != "GRAPHIFY_EMPTY" ]; then
      rm -f "$repo_graph_dir/graphify_fallback.err"
      graphify_mode="FULL_SEMANTIC_FALLBACK"
      run_notes="Auto-ran /graphify after --code-only returned 0 nodes"
      log "  AUDIT (Pass 2 - Post-Fallback): status=$g_status | graphify_files=$graph_files ($graph_ext_cnt exts)"
    else
      graphify_mode="FALLBACK_FAILED"
      run_notes="Fallback /graphify returned 0 nodes (see graphify_fallback.err)"
      log "  FALLBACK RESULT: Still 0 nodes (check $repo_graph_dir/graphify_fallback.err)"
    fi
    sleep "$CLAUDE_SLEEP_SEC"
  fi

  # 5. Run Claude Code read-only analysis
  claude_status="SKIPPED_EXISTS"
  if [ -f "$out_file" ] && [ "$FORCE_RESCAN" -eq 0 ]; then
    log "  CLAUDE: Existing $out_file found, skipping."
  else
    if [ -f "$graph_report" ]; then
      graph_note="Also read \`$graph_report\` first to ensure you do not miss any high-centrality classes, hidden modules, or internal call chains."
    else
      graph_note="No Graphify report was generated; inspect all files directly."
    fi

    PROMPT="Analyze ONLY the repository at \`master/$repo\` by inspecting ALL actual source code and definitions—including Java (.java), Python (.py), Groovy (.groovy), SQL (.sql), Shell scripts (.sh), Ansible playbooks/roles/Jinja2 templates (.yml, .yaml, .j2), manifests/configs (.json, .xml, .properties, .cfg), build files (pom.xml, build.gradle, pyproject.toml, requirements.txt), test suites, and Jenkinsfile. Do NOT trust README.md unless verified against actual code.

Exact tracked file inventory for \`master/$repo\`:
$file_inventory

$graph_note

Output a clean, factual Markdown report with these exact sections:
1. Purpose & Business Role
2. Tech Stack & Build Tool
3. Key Entry Points & Folder Structure
4. End-to-End Internal Flow (Input -> Processing -> Output)
5. External Interfaces (APIs, Solace queues/topics, S3/StorageGRID, Redis, Vault, DBs - cite exact file paths)
6. Local Build, Tests & CI/CD (exact commands + test coverage status)
7. Coverage & Sampling Note (state which file extensions/folders were fully inspected vs. sampled, and confirm no major file type from the inventory was skipped)
8. Red Flags / Unknowns (missing tests, hardcoded secrets, empty modules)
If anything is not found in the code, explicitly write \"Not found in repo\" instead of guessing."

    log "  CLAUDE: Scanning master/$repo..."
    tmp_claude="$DOCS_DIR/$repo.tmp"
    claude -p "$PROMPT" \
      --permission-mode dontAsk \
      --allowedTools "Read,Glob,Grep" \
      > "$tmp_claude" 2>"$DOCS_DIR/$repo.err"

    if [ -s "$tmp_claude" ]; then
      {
        echo "# $repo"
        echo ""
        echo "## Tracked File Inventory (Git Ground Truth)"
        echo "$file_inventory"
        echo ""
        echo "## Graphify Coverage Audit (Run: $RUN_TS)"
        echo "- **Graphify Mode:** $graphify_mode ($run_notes)"
        echo "- **Status:** $g_status"
        echo "- **Git Files / Unique Extensions:** $git_files files / $git_ext_cnt extensions"
        echo "- **Graphify Indexed Files / Unique Extensions:** $graph_files files / $graph_ext_cnt extensions"
        echo "- **Skipped Extensions by Graphify:** ${skip_exts:-None}"
        echo "- **Legend:** See \`docs/LATEST_SUMMARY.md\` for Mode & Status definitions."
        echo ""
        cat "$tmp_claude"
      } > "$out_file"
      rm -f "$tmp_claude" "$DOCS_DIR/$repo.err"
      claude_status="DONE"
      log "  CLAUDE: DONE -> $out_file"
    else
      rm -f "$tmp_claude"
      claude_status="FAILED"
      log "  CLAUDE: FAILED (see $DOCS_DIR/$repo.err)"
    fi
    sleep "$CLAUDE_SLEEP_SEC"
  fi

  echo "$repo,$graphify_mode,$g_status,$git_files,$git_ext_cnt,$graph_files,$graph_ext_cnt,$skip_ext_cnt,$skip_exts,$claude_status,\"$run_notes\"" >> "$SUMMARY_CSV"
done

# ==============================================================================
# 6. GENERATE TIMESTAMPED MARKDOWN SUMMARY + REFERENCE LEGEND
# ==============================================================================
log "--------------------------------------------------"
log "Generating final summary report: $SUMMARY_MD"

"$PYTHON_BIN" - "$SUMMARY_CSV" "$SUMMARY_MD" "$RUN_LOG" "$EXPECTED_SKIPS_CSV" "$RUN_TS" <<'PYEOF'
import csv
import sys

csv_path, md_path, log_path, expected_csv, run_ts = sys.argv[1:6]
expected_skips = sorted(expected_csv.split(","))
expected_str = ", ".join(expected_skips)

with open(csv_path, newline="", encoding="utf-8") as fh:
    rows = list(csv.DictReader(fh))

full_cov = [r for r in rows if r["status"] in ("FULL_COVERAGE", "EXPECTED_SKIP_ONLY")]
exceptions = [r for r in rows if r["status"] in ("GRAPHIFY_EMPTY", "PARTIAL_SKIP")]
fallbacks = [r for r in rows if r["graphify_mode"] in ("FULL_SEMANTIC_FALLBACK", "FALLBACK_FAILED")]
empty_repos = [r for r in rows if r["status"] == "EMPTY_REPO"]

exceptions.sort(key=lambda r: (0 if r["status"] == "GRAPHIFY_EMPTY" else 1, r["repo"]))

with open(md_path, "w", encoding="utf-8") as out:
    out.write(f"# Workspace Repo Scan Summary ({run_ts})\n\n")
    out.write(f"- **Execution Log:** `{log_path}`\n")
    out.write(f"- **CSV Report:** `{csv_path}`\n")
    out.write(f"- **Total Repos Processed:** {len(rows)}\n")
    out.write(f"- **Full / Expected Coverage:** {len(full_cov)}\n")
    out.write(f"- **Auto Semantic Fallbacks Triggered:** {len(fallbacks)}\n")
    out.write(f"- **Remaining Exceptions (Review Needed):** {len(exceptions)}\n")
    out.write(f"- **Empty Repos:** {len(empty_repos)}\n\n")

    out.write("## Reference Legend (For Any Reader)\n\n")
    out.write("### A. Graphify Mode (How the Knowledge Graph Was Built)\n\n")
    out.write("| Mode | What Happened | Example & Action |\n")
    out.write("| :--- | :--- | :--- |\n")
    out.write("| **`CODE_ONLY`** | Fast offline local AST scan (0 LLM tokens). | *e.g., `manifest-service` (Java/Python).* Normal path; no action needed. |\n")
    out.write("| **`FULL_SEMANTIC_FALLBACK`** | `--code-only` found 0 nodes, so the script auto-ran `/graphify` and cleaned `master/`. | *e.g., `devops` or `transform` (YAML/J2/XML).* Succeeded; no action needed. |\n")
    out.write("| **`FALLBACK_FAILED`** | Both `--code-only` and `/graphify` returned 0 nodes. | Check `docs/graphs/<repo>/graphify_fallback.err` for errors or unsupported binary files. |\n")
    out.write("| **`NONE`** | Repo has 0 commits (`EMPTY_REPO`). | Graphify was skipped automatically. |\n\n")

    out.write("### B. Coverage Status (What Was Indexed vs. Skipped)\n\n")
    out.write("| Status | Criteria | Example & Action |\n")
    out.write("| :--- | :--- | :--- |\n")
    out.write("| **`FULL_COVERAGE`** | 0 extensions skipped. | *e.g., a pure Python library with only `.py` files.* No action needed. |\n")
    out.write(f"| **`EXPECTED_SKIP_ONLY`** | Only housekeeping extensions skipped: `{expected_str}` | *e.g., `manifest-service` skipping only `.md` and `.gitignore`.* All real code mapped; no action needed. |\n")
    out.write("| **`PARTIAL_SKIP`** | One or more config/template/data extensions skipped (e.g., `.yml`, `.j2`, `.properties`, `.xml`, `.sql`). | *e.g., `solace-listener` where `.java` is in Graphify and `.properties` is skipped.* Confirm `<repo>.md` covered the skipped configs. |\n")
    out.write("| **`GRAPHIFY_EMPTY`** | 0 files indexed even after fallback. | Inspect `docs/graphs/<repo>/graphify_fallback.err`. |\n")
    out.write("| **`EMPTY_REPO`** | 0 commits in Git (`HEAD` does not exist). | Empty repository; logged and skipped. |\n\n")

    out.write("## 1. Repo-Wise Coverage Table\n\n")
    out.write("| Repo | Mode | Status | Git Files | Git Exts | Graphify Files | Graphify Exts | Skipped Exts | Claude Scan | Notes |\n")
    out.write("| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- | :--- | :--- |\n")
    for r in rows:
        skipped = r["skipped_extensions"].replace("|", ", ") if r["skipped_extensions"] else "None"
        out.write(
            f"| `{r['repo']}` | {r['graphify_mode']} | {r['status']} | {r['git_files']} | "
            f"{r['git_ext_count']} | {r['graphify_files']} | {r['graphify_ext_count']} | "
            f"{skipped} | {r['claude_status']} | {r['notes']} |\n"
        )

    out.write("\n## 2. Auto Semantic Fallbacks Executed\n\n")
    if fallbacks:
        for r in fallbacks:
            out.write(f"- **`{r['repo']}`** (`{r['graphify_mode']}` -> `{r['status']}`) — {r['notes']}\n")
    else:
        out.write("- None triggered.\n")

    out.write("\n## 3. Exception List (Review Needed)\n\n")
    if exceptions:
        for r in exceptions:
            skipped = r["skipped_extensions"].replace("|", ", ") if r["skipped_extensions"] else "All files (0 nodes)"
            out.write(f"- **`{r['repo']}`** (`{r['status']}` | `{r['graphify_mode']}`) — Skipped: `{skipped}`\n")
    else:
        out.write("- None.\n")

    out.write("\n## 4. Full / Expected Coverage List\n\n")
    if full_cov:
        for r in full_cov:
            skipped = r["skipped_extensions"].replace("|", ", ") if r["skipped_extensions"] else "None"
            out.write(
                f"- **`{r['repo']}`** (`{r['status']}` | `{r['graphify_mode']}`) — "
                f"{r['git_files']} files, {r['git_ext_count']} exts (Skipped: `{skipped}`)\n"
            )
    else:
        out.write("- None.\n")

    if empty_repos:
        out.write("\n## 5. Empty Repositories\n\n")
        for r in empty_repos:
            out.write(f"- `{r['repo']}`\n")
PYEOF

cp "$SUMMARY_MD" "$LATEST_MD"
log "=== Scan Finished. Reports: $SUMMARY_MD | $SUMMARY_CSV | $LATEST_MD ==="
