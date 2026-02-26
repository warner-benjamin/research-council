#!/usr/bin/env bash
# Phase 1: Launch research agents in parallel and wait for all to complete
#
# Usage: run-research-phase.sh <research_id> <topic> <max_iters> \
#          <claude_model> <codex_model> <codex_reasoning> <gemini_model> [providers]

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(dirname "$SCRIPT_DIR")"
PROJECT_DIR="$(pwd)"

RESEARCH_ID="$1"
TOPIC="$2"
MAX_ITERS="$3"
CLAUDE_MODEL="$4"
CODEX_MODEL="$5"
CODEX_REASONING="$6"
GEMINI_MODEL="$7"
PROVIDERS="${8:-claude,codex,gemini}"

WORKSPACE="${PROJECT_DIR}/research/${RESEARCH_ID}"
PROGRESS_LOG="${WORKSPACE}/progress.log"

mkdir -p "$WORKSPACE"

# Ensure WORKSPACE is absolute (needed for agents that cd elsewhere)
WORKSPACE="$(cd "$WORKSPACE" && pwd)"
PROGRESS_LOG="${WORKSPACE}/progress.log"

log() {
  echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*" | tee -a "$PROGRESS_LOG"
}

log "Phase 1: Starting initial research"
log "  Topic: ${TOPIC}"
log "  Providers: ${PROVIDERS}"
log "  Max iterations: ${MAX_ITERS}"
AGENT_INFO="Claude: ${CLAUDE_MODEL}"
[[ "$PROVIDERS" == *codex* ]] && AGENT_INFO="${AGENT_INFO} | Codex: ${CODEX_MODEL} (${CODEX_REASONING})"
[[ "$PROVIDERS" == *gemini* ]] && AGENT_INFO="${AGENT_INFO} | Gemini: ${GEMINI_MODEL}"
log "  ${AGENT_INFO}"

# ── Prompt file (shared base, customized per agent) ───────────────────────
RESEARCH_PROMPT="$(cat "${PLUGIN_ROOT}/prompts/research-system.md")

## Your Research Topic

${TOPIC}

## Output

Write your report to the file path specified below. Create or overwrite the file with your full report."

# ── Launch Claude subagent ────────────────────────────────────────────────
CLAUDE_REPORT="${WORKSPACE}/claude-report.md"
CLAUDE_STATE="${WORKSPACE}/claude-state.txt"
CLAUDE_SETTINGS="${WORKSPACE}/claude-settings.json"

echo "1" > "$CLAUDE_STATE"

cat > "$CLAUDE_SETTINGS" << SETTINGS_EOF
{
  "hooks": {
    "Stop": [{
      "hooks": [{
        "type": "command",
        "command": "${PLUGIN_ROOT}/scripts/claude-stop-hook.sh",
        "timeout": 120
      }]
    }]
  }
}
SETTINGS_EOF

log "Phase 1: Launching Claude agent (${CLAUDE_MODEL})"

(
  RESEARCH_REPORT_PATH="$CLAUDE_REPORT" \
  RESEARCH_STATE_PATH="$CLAUDE_STATE" \
  RESEARCH_MAX_ITERS="$MAX_ITERS" \
  env -u CLAUDECODE claude -p \
    --model "$CLAUDE_MODEL" \
    --dangerously-skip-permissions \
    --settings "$CLAUDE_SETTINGS" \
    --max-turns 200 \
    "${RESEARCH_PROMPT}

Write your report to: ${CLAUDE_REPORT}" > "${WORKSPACE}/claude-stdout.log" 2>&1
  log "Phase 1: Claude agent finished (exit $?)"
) &
CLAUDE_PID=$!

# ── Launch Codex subagent (if enabled) ────────────────────────────────────
CODEX_REPORT="${WORKSPACE}/codex-report.md"
CODEX_PID=""

if [[ "$PROVIDERS" == *codex* ]]; then
  log "Phase 1: Launching Codex agent (${CODEX_MODEL}, reasoning: ${CODEX_REASONING})"

  (
    cd "$PROJECT_DIR"
    bash "${PLUGIN_ROOT}/scripts/codex-wrapper.sh" \
      "$TOPIC" \
      "$CODEX_REPORT" \
      "$MAX_ITERS" \
      "$CODEX_MODEL" \
      "$CODEX_REASONING" \
      "$PROGRESS_LOG" > "${WORKSPACE}/codex-stdout.log" 2>&1
    log "Phase 1: Codex agent finished (exit $?)"
  ) &
  CODEX_PID=$!
fi

# ── Launch Gemini subagent (if enabled) ───────────────────────────────────
GEMINI_REPORT="${WORKSPACE}/gemini-report.md"
GEMINI_PID=""

if [[ "$PROVIDERS" == *gemini* ]]; then
  GEMINI_STATE="${WORKSPACE}/gemini-state.txt"
  GEMINI_WORKSPACE="${WORKSPACE}/gemini-workspace"

  echo "1" > "$GEMINI_STATE"
  mkdir -p "${GEMINI_WORKSPACE}/.gemini"

  # Create isolated Gemini settings with AfterAgent hook
  cat > "${GEMINI_WORKSPACE}/.gemini/settings.json" << GEMINI_SETTINGS_EOF
{
  "hooksConfig": {"enabled": true},
  "hooks": {
    "AfterAgent": [{
      "matcher": "*",
      "hooks": [{
        "name": "research-loop",
        "type": "command",
        "command": "${PLUGIN_ROOT}/scripts/gemini-afteragent-hook.sh",
        "timeout": 30000
      }]
    }]
  }
}
GEMINI_SETTINGS_EOF

  # Gemini writes to a local file in its workspace (sandbox restriction),
  # then we copy it to the expected location after Gemini finishes.
  GEMINI_LOCAL_REPORT="report.md"

  # Create GEMINI.md in the workspace with research instructions
  cat > "${GEMINI_WORKSPACE}/GEMINI.md" << GEMINI_MD_EOF
$(cat "${PLUGIN_ROOT}/prompts/research-system.md")

## Your Research Topic

${TOPIC}

## Output

Write your report to: ${GEMINI_LOCAL_REPORT}
GEMINI_MD_EOF

  log "Phase 1: Launching Gemini agent (${GEMINI_MODEL})"

  (
    cd "$GEMINI_WORKSPACE"
    RESEARCH_REPORT_PATH="${GEMINI_WORKSPACE}/${GEMINI_LOCAL_REPORT}" \
    RESEARCH_STATE_PATH="$GEMINI_STATE" \
    RESEARCH_MAX_ITERS="$MAX_ITERS" \
    RESEARCH_PROGRESS_LOG="$PROGRESS_LOG" \
    gemini --model "$GEMINI_MODEL" --approval-mode=yolo \
      "Conduct deep research on: ${TOPIC}. Write your comprehensive report to ${GEMINI_LOCAL_REPORT}." \
      > "${WORKSPACE}/gemini-stdout.log" 2>&1
    GEMINI_EXIT=$?
    # Copy report from Gemini workspace to expected location
    if [ -f "${GEMINI_LOCAL_REPORT}" ] && [ -s "${GEMINI_LOCAL_REPORT}" ]; then
      cp "${GEMINI_LOCAL_REPORT}" "${GEMINI_REPORT}"
    fi
    log "Phase 1: Gemini agent finished (exit $GEMINI_EXIT)"
  ) &
  GEMINI_PID=$!
fi

# ── Wait for all agents ──────────────────────────────────────────────────
PIDS_TO_WAIT=("$CLAUDE_PID")
[ -n "$CODEX_PID" ] && PIDS_TO_WAIT+=("$CODEX_PID")
[ -n "$GEMINI_PID" ] && PIDS_TO_WAIT+=("$GEMINI_PID")

log "Phase 1: Waiting for ${#PIDS_TO_WAIT[@]} agent(s)"

FAILURES=0
for pid in "${PIDS_TO_WAIT[@]}"; do
  wait "$pid" || FAILURES=$((FAILURES + 1))
done

# ── Report results ────────────────────────────────────────────────────────
EXPECTED_REPORTS=("$CLAUDE_REPORT")
[[ "$PROVIDERS" == *codex* ]] && EXPECTED_REPORTS+=("$CODEX_REPORT")
[[ "$PROVIDERS" == *gemini* ]] && EXPECTED_REPORTS+=("$GEMINI_REPORT")
TOTAL=${#EXPECTED_REPORTS[@]}

REPORTS_FOUND=0
for f in "${EXPECTED_REPORTS[@]}"; do
  if [ -f "$f" ] && [ -s "$f" ]; then
    REPORTS_FOUND=$((REPORTS_FOUND + 1))
    log "Phase 1: Report found: $(basename "$f") ($(wc -l < "$f") lines)"
  else
    log "Phase 1: WARNING — missing report: $(basename "$f")"
  fi
done

if [ "$REPORTS_FOUND" -eq 0 ]; then
  log "Phase 1: FATAL — no reports produced by any agent"
  exit 1
fi

log "Phase 1: Complete (${REPORTS_FOUND}/${TOTAL} reports produced, ${FAILURES} agent failures)"
