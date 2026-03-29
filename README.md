# .orchestrator

A drop-in orchestration pipeline that uses Claude Opus for planning and review, and a local LLM (via LM Studio) for implementation.

## How It Works

```
feat_requirements.md ──> plan.sh (Opus) ──> prd.md + prd.json
                                                  │
                                                  ▼
                                            build.sh (Local LLM)
                                            ┌─ US-001 ──> implement ──> test ──> commit
                                            ├─ US-002 ──> implement ──> test ──> commit
                                            └─ US-003 ──> implement ──> test ──> commit
                                                  │
                                                  ▼
                                            review.sh (Opus)
                                            ├─ Review code against PRD
                                            ├─ Fix issues
                                            ├─ Validate end-to-end
                                            └─ Create GitHub PR
```

## Prerequisites

- **claude** CLI (`claude --version`)
- **jq** (`jq --version`)
- **gh** CLI, authenticated (`gh auth status`)
- **git** repo with a `main` branch
- **LM Studio** running with a model loaded at `http://127.0.0.1:1234`
- LM Studio settings at `~/.claude/lmstudio.settings.json`

## Quick Start

### 1. Write your requirements

Create `.orchestrator/tasks/feat_requirements.md` describing the feature you want built.

### 2. Plan (Claude Opus)

```bash
.orchestrator/plan.sh .orchestrator/tasks/feat_requirements.md
```

This creates a git worktree, generates `prd.md` and `prd.json`, and validates the PRD quality. Review the PRD before proceeding.

### 3. Build (Local LLM)

```bash
cd <worktree-path>
.orchestrator/build.sh
```

The local LLM implements each user story sequentially. Each story gets up to 3 retries. Progress is logged to `progress.txt`.

### 4. Review (Claude Opus)

```bash
cd <worktree-path>
.orchestrator/review.sh
```

Opus reviews all changes against the PRD, fixes issues, validates end-to-end, and creates a GitHub PR if everything passes.

## Configuration

Edit `.orchestrator/config.sh` to customize:

| Variable | Default | Description |
|----------|---------|-------------|
| `LMSTUDIO_SETTINGS` | `~/.claude/lmstudio.settings.json` | Path to LM Studio claude settings |
| `OPUS_MODEL` | `opus` | Model alias for Opus calls |
| `MAX_RETRIES` | `3` | Max retries per story |
| `MAX_REVIEW_FIXES` | `2` | Max fix iterations during review |
| `QUALITY_CHECKS` | auto-detected | Commands to run for quality checks |
| `RUN_COMMAND` | empty | Command to start the application |
| `E2E_TEST_COMMAND` | empty | Command to run E2E tests |

Quality checks are auto-detected from `package.json`, `Makefile`, or `pyproject.toml` if not explicitly set.

## File Layout

```
.orchestrator/
├── config.sh                # Shared configuration
├── plan.sh                  # Phase 1: PRD generation
├── build.sh                 # Phase 2: Story implementation
├── review.sh                # Phase 3: Review and PR
├── README.md                # This file
├── prompts/
│   └── worker-prompt.md     # Worker prompt template
├── tasks/
│   ├── feat_requirements.md # Your requirements (input)
│   ├── prd.md               # Generated PRD
│   └── prd.json             # Machine-readable story tracker
└── progress.txt             # Build log
```

## Resuming

The pipeline is idempotent. If `build.sh` is interrupted, re-run it — it picks up from where it left off by reading story status from `prd.json`.

## Failure Handling

- **Story fails after 3 retries:** Marked as failed, next story continues.
- **Review finds issues:** Opus fixes them (up to 2 attempts).
- **E2E validation fails:** No PR created, worktree preserved for manual fix.
