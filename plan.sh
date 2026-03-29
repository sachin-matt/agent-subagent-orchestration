#!/usr/bin/env bash
set -euo pipefail

# ── Source shared config ────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

# ── Usage ───────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $(basename "$0") <path-to-requirements-file> [--force]

Phase 1: Generate a PRD from a requirements file using Claude Opus.

Arguments:
  <path-to-requirements-file>   Path to the requirements markdown file.
  --force                       Remove and recreate worktree if it already exists.
  -h, --help                    Show this help message.

Example:
  .orchestrator/plan.sh docs/feat_requirements_auth.md
  .orchestrator/plan.sh docs/feat_requirements_auth.md --force
EOF
    exit 0
}

# ── Parse arguments ─────────────────────────────────────────────────
REQUIREMENTS_FILE=""
FORCE=false

for arg in "$@"; do
    case "$arg" in
        -h|--help) usage ;;
        --force)   FORCE=true ;;
        *)
            if [[ -z "$REQUIREMENTS_FILE" ]]; then
                REQUIREMENTS_FILE="$arg"
            else
                err "Unexpected argument: $arg"
                exit 1
            fi
            ;;
    esac
done

if [[ -z "$REQUIREMENTS_FILE" ]]; then
    err "Missing required argument: path to requirements file."
    echo ""
    usage
fi

# ── Preflight checks ───────────────────────────────────────────────
# Requirements file exists and is non-empty
if [[ ! -f "$REQUIREMENTS_FILE" ]]; then
    err "Requirements file not found: $REQUIREMENTS_FILE"
    exit 1
fi
if [[ ! -s "$REQUIREMENTS_FILE" ]]; then
    err "Requirements file is empty: $REQUIREMENTS_FILE"
    exit 1
fi

# Inside a git repo
if ! git -C "$REPO_ROOT" rev-parse --is-inside-work-tree &>/dev/null; then
    err "Not inside a git repository."
    exit 1
fi

# No uncommitted changes
if ! git -C "$REPO_ROOT" diff --quiet || ! git -C "$REPO_ROOT" diff --cached --quiet; then
    err "Uncommitted changes detected. Please commit or stash before running plan.sh."
    exit 1
fi

# claude CLI available
if ! command -v claude &>/dev/null; then
    err "'claude' CLI is not installed or not on PATH."
    exit 1
fi

log "All preflight checks passed."

# ── Derive feature name ────────────────────────────────────────────
# Strip directory, extension, and any "feat_requirements" / "feat-requirements" prefix.
RAW_NAME="$(basename "$REQUIREMENTS_FILE" .md)"
RAW_NAME="${RAW_NAME#feat_requirements_}"
RAW_NAME="${RAW_NAME#feat-requirements-}"
RAW_NAME="${RAW_NAME#feat_requirements}"
RAW_NAME="${RAW_NAME#feat-requirements}"
# Leading underscore/dash left over after stripping
RAW_NAME="${RAW_NAME#_}"
RAW_NAME="${RAW_NAME#-}"

# Convert to kebab-case: lowercase, replace underscores/spaces with dashes, collapse dashes
FEATURE_NAME="$(echo "$RAW_NAME" | tr '[:upper:]' '[:lower:]' | tr '_  ' '---' | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')"

if [[ -z "$FEATURE_NAME" ]]; then
    err "Could not derive a feature name from: $REQUIREMENTS_FILE"
    exit 1
fi

log "Feature name: $FEATURE_NAME"

# ── Branch name ─────────────────────────────────────────────────────
BRANCH_NAME="${BRANCH_PREFIX}/${FEATURE_NAME}"

# Handle branch name collision — append 6-char random hex if branch already exists
if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH_NAME" 2>/dev/null; then
    HASH_SUFFIX="$(head -c 3 /dev/urandom | xxd -p)"
    BRANCH_NAME="${BRANCH_NAME}-${HASH_SUFFIX}"
    log "Branch name collision; using: $BRANCH_NAME"
fi

log "Branch: $BRANCH_NAME"

# ── Create git worktree ────────────────────────────────────────────
WORKTREES_DIR="${REPO_ROOT}/.worktrees"
WORKTREE_DIR="${WORKTREES_DIR}/${FEATURE_NAME}"

mkdir -p "$WORKTREES_DIR"

if [[ -d "$WORKTREE_DIR" ]]; then
    if $FORCE; then
        log "Removing existing worktree at $WORKTREE_DIR (--force)"
        git -C "$REPO_ROOT" worktree remove --force "$WORKTREE_DIR" 2>/dev/null || true
        rm -rf "$WORKTREE_DIR"
    else
        err "Worktree already exists at $WORKTREE_DIR. Use --force to recreate."
        exit 1
    fi
fi

log "Creating worktree at $WORKTREE_DIR from main..."
git -C "$REPO_ROOT" worktree add -b "$BRANCH_NAME" "$WORKTREE_DIR" main
log "Worktree created."

# ── Copy .orchestrator/ into worktree ───────────────────────────────
WORKTREE_ORCH_DIR="${WORKTREE_DIR}/.orchestrator"
if [[ -d "$WORKTREE_ORCH_DIR" ]]; then
    rm -rf "$WORKTREE_ORCH_DIR"
fi
cp -R "$ORCH_DIR" "$WORKTREE_ORCH_DIR"
log "Copied .orchestrator/ into worktree."

# ── Copy requirements into worktree tasks dir ───────────────────────
WORKTREE_TASKS_DIR="${WORKTREE_ORCH_DIR}/${TASKS_DIR}"
mkdir -p "$WORKTREE_TASKS_DIR"
cp "$REQUIREMENTS_FILE" "${WORKTREE_TASKS_DIR}/feat_requirements.md"
log "Copied requirements to ${WORKTREE_TASKS_DIR}/feat_requirements.md"

# ── Resolve absolute requirements path for prompts ──────────────────
ABS_REQUIREMENTS="${WORKTREE_TASKS_DIR}/feat_requirements.md"
ABS_TASKS_DIR="$WORKTREE_TASKS_DIR"

# ── PRD generation prompt ───────────────────────────────────────────
PRD_PROMPT='You are a senior product engineer. Read the requirements file at __TASKS_DIR__/feat_requirements.md and produce two artefacts.

## 1. prd.md  (Ralph PRD format)

Write a Product Requirements Document that includes:
- Title and overview
- Goals and non-goals
- User stories labelled US-001, US-002, ... in dependency order
- Each story must be small enough to implement in a single context window
- Each story must have concrete, verifiable acceptance criteria
- Edge cases, error handling, and idempotency considerations
- Technical notes relevant to implementation

## 2. prd.json

A machine-readable file with this exact structure:

```json
{
  "project": "__PROJECT_NAME__",
  "branchName": "__BRANCH_NAME__",
  "worktree": "__WORKTREE_PATH__",
  "stories": [
    {
      "id": "US-001",
      "title": "Short title",
      "description": "What this story delivers",
      "acceptanceCriteria": [
        "Given ... when ... then ..."
      ],
      "priority": 1,
      "passes": false,
      "retries": 0
    }
  ]
}
```

Rules:
- Order stories by dependency (a story must not depend on a later one).
- Keep each story small enough for one context window (~500 lines of implementation).
- Acceptance criteria must be testable assertions, not vague statements.
- Include stories for tests and edge cases, not just happy paths.
- Every user story in prd.md must appear in prd.json and vice versa.

Use the Write tool to save:
- prd.md  -> __TASKS_DIR__/prd.md
- prd.json -> __TASKS_DIR__/prd.json

Do NOT print the file contents to stdout. Just write them.'

# Substitute placeholders
PRD_PROMPT="${PRD_PROMPT//__PROJECT_NAME__/$FEATURE_NAME}"
PRD_PROMPT="${PRD_PROMPT//__BRANCH_NAME__/$BRANCH_NAME}"
PRD_PROMPT="${PRD_PROMPT//__WORKTREE_PATH__/$WORKTREE_DIR}"
PRD_PROMPT="${PRD_PROMPT//__TASKS_DIR__/$ABS_TASKS_DIR}"

log "Invoking Claude Opus to generate PRD..."

claude -p \
    --model "$OPUS_MODEL" \
    --dangerously-skip-permissions \
    --add-dir "$WORKTREE_DIR" \
    <<< "$PRD_PROMPT" > /dev/null

log "Claude PRD generation complete."

# ── Verify outputs ─────────────────────────────────────────────────
if [[ ! -f "${ABS_TASKS_DIR}/prd.md" ]]; then
    err "prd.md was not created."
    exit 1
fi
if [[ ! -f "${ABS_TASKS_DIR}/prd.json" ]]; then
    err "prd.json was not created."
    exit 1
fi

# Validate prd.json structure
STORY_COUNT="$(jq '.stories | length' "${ABS_TASKS_DIR}/prd.json" 2>/dev/null || echo 0)"
if [[ "$STORY_COUNT" -eq 0 ]]; then
    err "prd.json has no stories or is malformed."
    exit 1
fi

log "Generated PRD with $STORY_COUNT stories."

# ── Validation loop ────────────────────────────────────────────────
VALIDATION_PROMPT='You are a senior engineering reviewer. You must validate the PRD against the original requirements.

Read these three files:
1. __TASKS_DIR__/feat_requirements.md  (original requirements)
2. __TASKS_DIR__/prd.md               (generated PRD)
3. __TASKS_DIR__/prd.json             (generated stories JSON)

Check ALL of the following:

1. **Business logic completeness** — every requirement in the original file is covered by at least one user story.
2. **Test coverage** — stories include edge cases, race conditions, deadlocks, and idempotency where applicable.
3. **Story sizing** — each story is small enough to implement in one context window (~500 lines).
4. **Acceptance criteria quality** — every criterion is a concrete, testable assertion (Given/When/Then or equivalent).
5. **Dependency ordering** — no story depends on a later story in the list.
6. **JSON consistency** — every US-xxx in prd.md exists in prd.json and vice versa; JSON is well-formed.

If ALL checks pass, output exactly:
VALIDATION: PASS

If ANY check fails, output:
VALIDATION: FAIL
<explanation of failures>

Then rewrite BOTH files (__TASKS_DIR__/prd.md and __TASKS_DIR__/prd.json) using the Write tool with corrections applied. Do not print the rewritten file contents to stdout.'

VALIDATION_PROMPT="${VALIDATION_PROMPT//__TASKS_DIR__/$ABS_TASKS_DIR}"

MAX_VALIDATION_RETRIES=2
VALIDATION_ATTEMPT=0
VALIDATED=false

while [[ $VALIDATION_ATTEMPT -lt $MAX_VALIDATION_RETRIES ]]; do
    VALIDATION_ATTEMPT=$((VALIDATION_ATTEMPT + 1))
    log "Validation attempt $VALIDATION_ATTEMPT of $MAX_VALIDATION_RETRIES..."

    VALIDATION_OUTPUT="$(claude -p \
        --model "$OPUS_MODEL" \
        --dangerously-skip-permissions \
        --add-dir "$WORKTREE_DIR" \
        <<< "$VALIDATION_PROMPT" 2>/dev/null)"

    if echo "$VALIDATION_OUTPUT" | grep -q "VALIDATION: PASS"; then
        log "Validation PASSED."
        VALIDATED=true
        break
    else
        log "Validation FAILED (attempt $VALIDATION_ATTEMPT)."
        if [[ $VALIDATION_ATTEMPT -lt $MAX_VALIDATION_RETRIES ]]; then
            log "Retrying validation..."
        fi
    fi
done

if ! $VALIDATED; then
    log "WARNING: Validation did not pass after $MAX_VALIDATION_RETRIES attempts. Proceeding with best-effort PRD."
fi

# Re-read story count in case validation rewrote the files
STORY_COUNT="$(jq '.stories | length' "${ABS_TASKS_DIR}/prd.json" 2>/dev/null || echo "$STORY_COUNT")"

# ── Summary ─────────────────────────────────────────────────────────
echo ""
echo "========================================"
echo "  Phase 1 Complete: PRD Generated"
echo "========================================"
echo "  Feature : $FEATURE_NAME"
echo "  Branch  : $BRANCH_NAME"
echo "  Worktree: $WORKTREE_DIR"
echo "  Stories : $STORY_COUNT"
echo "  PRD     : ${ABS_TASKS_DIR}/prd.md"
echo "  JSON    : ${ABS_TASKS_DIR}/prd.json"
echo "========================================"
echo ""
echo "Next step:"
echo "  .orchestrator/build.sh ${WORKTREE_DIR}"
echo ""
