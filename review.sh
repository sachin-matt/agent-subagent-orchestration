#!/usr/bin/env bash
set -euo pipefail

# ── Source shared config ────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

# ── Usage ───────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $(basename "$0")

Phase 3: Review implementation with Opus, fix issues, validate, and create PR.

Reads prd.json from the tasks directory, reviews all changes with Claude Opus,
fixes any issues found, runs end-to-end validation, and creates a pull request.

Options:
  -h, --help    Show this help message.

Example:
  .orchestrator/review.sh
EOF
    exit 0
}

for arg in "$@"; do
    case "$arg" in
        -h|--help) usage ;;
    esac
done

# ── Load PRD ────────────────────────────────────────────────────────
PRD_FILE="$ORCH_DIR/$TASKS_DIR/prd.json"

if [[ ! -f "$PRD_FILE" ]]; then
    err "prd.json not found at $PRD_FILE. Run plan.sh and build.sh first."
    exit 1
fi

# ── Extract project metadata ───────────────────────────────────────
WORKTREE_DIR="$(jq -r '.worktree' "$PRD_FILE")"
BRANCH_NAME="$(jq -r '.branchName' "$PRD_FILE")"
PROJECT_NAME="$(jq -r '.project' "$PRD_FILE")"

if [[ ! -d "$WORKTREE_DIR" ]]; then
    err "Worktree directory does not exist: $WORKTREE_DIR"
    exit 1
fi

log "Project  : $PROJECT_NAME"
log "Branch   : $BRANCH_NAME"
log "Worktree : $WORKTREE_DIR"

# ── Preflight: GitHub CLI ──────────────────────────────────────────
log "Checking GitHub CLI authentication..."
if ! gh auth status &>/dev/null; then
    err "GitHub CLI is not authenticated."
    echo ""
    echo "  Run:  gh auth login"
    echo "  Then retry:  .orchestrator/review.sh"
    echo ""
    exit 1
fi
log "GitHub CLI authenticated."

# ── Detect quality checks ─────────────────────────────────────────
detect_quality_checks "$WORKTREE_DIR"
if [[ -n "$QUALITY_CHECKS" ]]; then
    log "Quality checks: $QUALITY_CHECKS"
else
    log "No quality checks detected."
fi

# ── Report story status ───────────────────────────────────────────
TOTAL="$(jq '.stories | length' "$PRD_FILE")"
PASSED="$(jq '[.stories[] | select(.passes == true)] | length' "$PRD_FILE")"
FAILED="$(jq '[.stories[] | select(.failed == true)] | length' "$PRD_FILE")"
SKIPPED="$(jq '[.stories[] | select(.skipped == true)] | length' "$PRD_FILE")"

log "Story status: $PASSED passed, $FAILED failed, $SKIPPED skipped (of $TOTAL total)"

if [[ "$PASSED" -eq 0 ]]; then
    err "No stories passed. Nothing to review."
    exit 1
fi

# ── Gather review context ─────────────────────────────────────────
log "Gathering review context..."

REQUIREMENTS_FILE="$ORCH_DIR/$TASKS_DIR/feat_requirements.md"
PRD_MD_FILE="$ORCH_DIR/$TASKS_DIR/prd.md"
PROGRESS_PATH="$ORCH_DIR/$PROGRESS_FILE"

REQUIREMENTS_CONTENT=""
if [[ -f "$REQUIREMENTS_FILE" ]]; then
    REQUIREMENTS_CONTENT="$(cat "$REQUIREMENTS_FILE")"
fi

PRD_MD_CONTENT=""
if [[ -f "$PRD_MD_FILE" ]]; then
    PRD_MD_CONTENT="$(cat "$PRD_MD_FILE")"
fi

PRD_JSON_CONTENT="$(cat "$PRD_FILE")"

PROGRESS_CONTENT=""
if [[ -f "$PROGRESS_PATH" ]]; then
    PROGRESS_CONTENT="$(cat "$PROGRESS_PATH")"
fi

# Get diff against main
DIFF_CONTENT="$(git -C "$WORKTREE_DIR" diff main..."$BRANCH_NAME" 2>/dev/null || echo "(diff unavailable)")"

# Truncate diff if too large
if [[ "${#DIFF_CONTENT}" -gt 50000 ]]; then
    DIFF_CONTENT="${DIFF_CONTENT:0:50000}

... [TRUNCATED — diff exceeded 50000 characters] ..."
    log "Diff truncated to 50000 characters."
fi

# ── Review with Opus ───────────────────────────────────────────────
log "Invoking Claude Opus for code review..."

REVIEW_PROMPT="You are a senior engineering reviewer performing a thorough code review.

## Original Requirements

$REQUIREMENTS_CONTENT

## PRD

$PRD_MD_CONTENT

## Story Status (prd.json)

$PRD_JSON_CONTENT

## Build Progress

$PROGRESS_CONTENT

## Code Diff (main...$BRANCH_NAME)

\`\`\`diff
$DIFF_CONTENT
\`\`\`

## Review Checklist

Please review the implementation against this checklist:

1. **Acceptance criteria met** — all acceptance criteria from passed stories are satisfied
2. **No bugs or security issues** — no obvious bugs, vulnerabilities, or unsafe patterns
3. **Edge cases handled** — error handling, boundary conditions, empty/null cases
4. **Follows existing patterns** — consistent with the codebase's conventions and style
5. **No scope creep** — implementation matches the PRD, nothing extra added
6. **Cross-story integration** — stories work together correctly, no conflicts
7. **No duplicate code** — no unnecessary duplication introduced
8. **Imports correct** — all imports resolve, no missing or unused imports

## Output Format

If all checks pass, output exactly on its own line:
REVIEW: ALL CLEAR

If any issues are found, output exactly on its own line:
REVIEW: ISSUES FOUND

Followed by a numbered list of specific issues that need fixing. Be precise — include file names and line references where possible."

REVIEW_OUTPUT="$(claude -p \
    --model "$OPUS_MODEL" \
    --print \
    --add-dir "$WORKTREE_DIR" \
    <<< "$REVIEW_PROMPT" 2>/dev/null || true)"

echo "$REVIEW_OUTPUT"

# ── Fix loop ───────────────────────────────────────────────────────
FIX_ATTEMPTS=0

while echo "$REVIEW_OUTPUT" | grep -q "REVIEW: ISSUES FOUND" && [[ "$FIX_ATTEMPTS" -lt "$MAX_REVIEW_FIXES" ]]; do
    FIX_ATTEMPTS=$((FIX_ATTEMPTS + 1))
    log "Review found issues. Fix attempt $FIX_ATTEMPTS of $MAX_REVIEW_FIXES..."

    # Extract the issues list (everything after "REVIEW: ISSUES FOUND")
    ISSUES_LIST="$(echo "$REVIEW_OUTPUT" | sed -n '/REVIEW: ISSUES FOUND/,$ p')"

    FIX_PROMPT="You are a senior engineer. Fix the following review issues in the codebase.

## Issues to Fix

$ISSUES_LIST

## Instructions

- Fix each issue listed above.
- Do not change anything beyond what is needed to address the issues.
- After fixing, commit your changes with the message: fix: review corrections for $PROJECT_NAME
- Ensure all fixes are correct and complete."

    # Invoke Opus to fix issues
    claude -p \
        --model "$OPUS_MODEL" \
        --dangerously-skip-permissions \
        --print \
        --add-dir "$WORKTREE_DIR" \
        <<< "$FIX_PROMPT" > /dev/null 2>&1 || true

    # Run quality checks after fix
    if [[ -n "$QUALITY_CHECKS" ]]; then
        log "Running quality checks after fix..."
        QC_OUTPUT="$(cd "$WORKTREE_DIR" && eval "$QUALITY_CHECKS" 2>&1)" && QC_PASSED=true || QC_PASSED=false
        if $QC_PASSED; then
            log "Quality checks PASSED after fix."
        else
            log "Quality checks FAILED after fix."
            log "$QC_OUTPUT"
        fi
    fi

    # Commit fixes (if there are uncommitted changes)
    if ! git -C "$WORKTREE_DIR" diff --quiet || ! git -C "$WORKTREE_DIR" diff --cached --quiet; then
        git -C "$WORKTREE_DIR" add -A
        git -C "$WORKTREE_DIR" commit -m "fix: review corrections for $PROJECT_NAME" || true
    fi

    # Re-review with updated diff
    log "Re-reviewing after fixes..."
    DIFF_CONTENT="$(git -C "$WORKTREE_DIR" diff main..."$BRANCH_NAME" 2>/dev/null || echo "(diff unavailable)")"
    if [[ "${#DIFF_CONTENT}" -gt 50000 ]]; then
        DIFF_CONTENT="${DIFF_CONTENT:0:50000}

... [TRUNCATED — diff exceeded 50000 characters] ..."
    fi

    REVIEW_PROMPT="You are a senior engineering reviewer performing a follow-up code review after fixes were applied.

## Original Requirements

$REQUIREMENTS_CONTENT

## PRD

$PRD_MD_CONTENT

## Code Diff (main...$BRANCH_NAME) — after fixes

\`\`\`diff
$DIFF_CONTENT
\`\`\`

## Previous Issues

$ISSUES_LIST

## Review Checklist

1. Acceptance criteria met
2. No bugs or security issues
3. Edge cases handled
4. Follows existing patterns
5. No scope creep
6. Cross-story integration
7. No duplicate code
8. Imports correct

Verify the previous issues have been fixed and no new issues were introduced.

If all checks pass, output exactly on its own line:
REVIEW: ALL CLEAR

If issues remain or new issues found, output exactly on its own line:
REVIEW: ISSUES FOUND

Followed by a numbered list of remaining issues."

    REVIEW_OUTPUT="$(claude -p \
        --model "$OPUS_MODEL" \
        --print \
        --add-dir "$WORKTREE_DIR" \
        <<< "$REVIEW_PROMPT" 2>/dev/null || true)"

    echo "$REVIEW_OUTPUT"
done

# ── Determine review result ────────────────────────────────────────
REVIEW_PASSED=false
if echo "$REVIEW_OUTPUT" | grep -q "REVIEW: ALL CLEAR"; then
    REVIEW_PASSED=true
    log "Review PASSED."
else
    log "Review did NOT pass after $FIX_ATTEMPTS fix attempt(s)."
fi

# ── End-to-end validation ──────────────────────────────────────────
E2E_PASSED=true
E2E_RESULT="not configured"
RUN_RESULT="not configured"

if [[ -n "$E2E_TEST_COMMAND" ]]; then
    log "Running end-to-end tests: $E2E_TEST_COMMAND"
    E2E_OUTPUT="$(cd "$WORKTREE_DIR" && eval "$E2E_TEST_COMMAND" 2>&1)" && E2E_PASSED=true || E2E_PASSED=false
    if $E2E_PASSED; then
        E2E_RESULT="PASSED"
        log "E2E tests PASSED."
    else
        E2E_RESULT="FAILED"
        log "E2E tests FAILED."
        echo "$E2E_OUTPUT" | tail -20
    fi
fi

if [[ -n "$RUN_COMMAND" ]] && $E2E_PASSED; then
    log "Starting application: $RUN_COMMAND"
    (cd "$WORKTREE_DIR" && eval "$RUN_COMMAND" &>/dev/null &)
    APP_PID=$!
    sleep 5

    if kill -0 "$APP_PID" 2>/dev/null; then
        RUN_RESULT="PASSED (app started and running)"
        log "Application started successfully (PID $APP_PID)."
        kill "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
    else
        RUN_RESULT="FAILED (app exited within 5s)"
        log "Application failed to stay running."
        E2E_PASSED=false
    fi
fi

# ── PR creation or failure report ──────────────────────────────────
if $REVIEW_PASSED && $E2E_PASSED; then
    log "All checks passed. Creating pull request..."

    # Build story checkboxes for PR body
    STORY_CHECKBOXES="$(jq -r '.stories[] |
        if .passes == true then "- [x] \(.id): \(.title)"
        elif .failed == true then "- [ ] \(.id): \(.title) (FAILED)"
        elif .skipped == true then "- [ ] \(.id): \(.title) (SKIPPED)"
        else "- [ ] \(.id): \(.title)"
        end' "$PRD_FILE")"

    # Build PR title (truncate to 70 chars)
    PR_TITLE="feat: $PROJECT_NAME"
    if [[ "${#PR_TITLE}" -gt 70 ]]; then
        PR_TITLE="${PR_TITLE:0:67}..."
    fi

    # Build PR body
    PR_BODY="$(cat <<EOF
## Summary

Automated implementation of **$PROJECT_NAME** via the orchestrator pipeline.

- **Stories completed:** $PASSED / $TOTAL
- **Stories failed:** $FAILED
- **Stories skipped:** $SKIPPED

## Stories

$STORY_CHECKBOXES

## Review

- Opus review: **ALL CLEAR**
- Fix attempts: $FIX_ATTEMPTS

## Validation

- E2E tests: $E2E_RESULT
- App startup: $RUN_RESULT

---
*Generated by .orchestrator pipeline*
EOF
)"

    # Push branch
    log "Pushing branch $BRANCH_NAME to origin..."
    git -C "$WORKTREE_DIR" push -u origin "$BRANCH_NAME"

    # Create PR
    log "Creating pull request..."
    PR_URL="$(cd "$WORKTREE_DIR" && gh pr create \
        --title "$PR_TITLE" \
        --body "$PR_BODY" \
        --base main \
        --head "$BRANCH_NAME" 2>&1)"

    log "Pull request created: $PR_URL"

    # Clean up worktree
    log "Cleaning up worktree..."
    git -C "$REPO_ROOT" worktree remove "$WORKTREE_DIR" --force 2>/dev/null || true

    # ── Summary ────────────────────────────────────────────────────
    echo ""
    echo "========================================"
    echo "  Phase 3 Complete: Review & PR"
    echo "========================================"
    echo "  Project : $PROJECT_NAME"
    echo "  Branch  : $BRANCH_NAME"
    echo "  Stories : $PASSED/$TOTAL passed"
    echo "  PR      : $PR_URL"
    echo "========================================"
    echo ""
else
    # ── Failure report ─────────────────────────────────────────────
    echo ""
    echo "========================================"
    echo "  Phase 3 FAILED: Review & Validation"
    echo "========================================"
    echo "  Project      : $PROJECT_NAME"
    echo "  Branch       : $BRANCH_NAME"
    echo "  Review       : $(if $REVIEW_PASSED; then echo 'PASSED'; else echo 'FAILED'; fi)"
    echo "  E2E tests    : $E2E_RESULT"
    echo "  App startup  : $RUN_RESULT"
    echo "  Fix attempts : $FIX_ATTEMPTS / $MAX_REVIEW_FIXES"
    echo "  Worktree     : $WORKTREE_DIR (left intact for manual inspection)"
    echo "========================================"
    echo ""
    echo "No pull request was created. Review the issues above and fix manually."
    echo ""
    exit 1
fi
