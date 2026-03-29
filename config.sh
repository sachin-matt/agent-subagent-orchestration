#!/usr/bin/env bash
# Shared configuration for the orchestrator pipeline.
# Source this file from plan.sh, build.sh, and review.sh.

# ── Model configuration ──────────────────────────────────────────
LMSTUDIO_SETTINGS="$HOME/.claude/lmstudio.settings.json"
OPUS_MODEL="opus"

# ── Orchestrator settings ────────────────────────────────────────
MAX_RETRIES=3
MAX_REVIEW_FIXES=2
BRANCH_PREFIX="orchestrator"

# ── Project quality checks ───────────────────────────────────────
# Auto-detected from package.json / Makefile if left empty.
# Override per-project by editing these values.
QUALITY_CHECKS=""        # e.g., "npm run typecheck && npm run lint && npm test"
RUN_COMMAND=""           # e.g., "npm run dev"
E2E_TEST_COMMAND=""      # e.g., "npm run test:e2e"

# ── Paths (relative to .orchestrator/) ───────────────────────────
TASKS_DIR="tasks"
PROMPTS_DIR="prompts"
PROGRESS_FILE="progress.txt"

# ── LM Studio endpoint ──────────────────────────────────────────
LMSTUDIO_URL="http://127.0.0.1:1234"

# ── Resolve ORCH_DIR to the directory containing this script ─────
ORCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$ORCH_DIR/.." && pwd)"

# ── Helper: detect quality checks if not configured ──────────────
detect_quality_checks() {
    if [[ -n "$QUALITY_CHECKS" ]]; then
        return
    fi
    local wt_dir="${1:-$REPO_ROOT}"
    if [[ -f "$wt_dir/package.json" ]]; then
        local scripts
        scripts=$(jq -r '.scripts // {} | keys[]' "$wt_dir/package.json" 2>/dev/null)
        local checks=()
        for cmd in typecheck lint test; do
            if echo "$scripts" | grep -qx "$cmd"; then
                checks+=("npm run $cmd")
            fi
        done
        if [[ ${#checks[@]} -gt 0 ]]; then
            QUALITY_CHECKS=$(IFS=' && '; echo "${checks[*]}")
        fi
    elif [[ -f "$wt_dir/Makefile" ]]; then
        local targets
        targets=$(grep -oE '^[a-zA-Z_-]+:' "$wt_dir/Makefile" | tr -d ':')
        local checks=()
        for cmd in lint test check; do
            if echo "$targets" | grep -qx "$cmd"; then
                checks+=("make $cmd")
            fi
        done
        if [[ ${#checks[@]} -gt 0 ]]; then
            QUALITY_CHECKS=$(IFS=' && '; echo "${checks[*]}")
        fi
    elif [[ -f "$wt_dir/pyproject.toml" ]]; then
        QUALITY_CHECKS="python -m pytest"
    fi
}

# ── Helper: print with prefix ────────────────────────────────────
log() {
    echo "[orchestrator] $*"
}

err() {
    echo "[orchestrator] ERROR: $*" >&2
}
