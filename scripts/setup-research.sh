#!/usr/bin/env bash
set -euo pipefail

# Deep Research Council — Setup Script
# Validates prerequisites, creates workspace, and prepares the research lifecycle.

# ── Parse arguments ───────────────────────────────────────────────────────
TEST_MODE=false
PROVIDERS_ARG=""
ARGS=()

while [[ $# -gt 0 ]]; do
  case $1 in
    --test)
      TEST_MODE=true
      shift
      ;;
    --providers)
      if [[ $# -lt 2 ]] || [[ "$2" == --* ]] || [[ -z "$2" ]]; then
        echo "Error: --providers requires a comma-separated value (codex, gemini, or codex,gemini)."
        exit 1
      fi
      PROVIDERS_ARG="$2"
      shift 2
      ;;
    --help|-h)
      cat << 'HELP'
Usage: /deep-research [--test] [--providers LIST] <research topic>

Launches deep research across multiple AI agents in parallel.

Phases:
  1. Agents independently research the topic (with iterative loops)
  2. Each agent reads all reports and refines with new avenues (cross-pollination)
  3. Main Claude synthesizes everything into a final report

Options:
  --test              Use cheap/fast models and 2 iterations (for testing)
  --providers LIST    Comma-separated providers to use (default: auto-detect)
                      Valid: claude, codex, gemini. Claude is always included.
                      Example: --providers codex         (Claude + Codex)
                      Example: --providers codex,gemini  (all three)
                      If omitted, all providers with installed CLIs are used.

Prerequisites:
  - claude CLI (Claude Code) — always required
  - codex CLI (OpenAI Codex) — optional
  - gemini CLI (Google Gemini) — optional
  - jq (JSON processor)

Example:
  /deep-research How do transformer attention mechanisms scale with sequence length?
  /deep-research --test What is the history of the Python programming language?
  /deep-research --providers codex --test What are the best practices for Rust error handling?
HELP
      exit 0
      ;;
    *)
      ARGS+=("$1")
      shift
      ;;
  esac
done

TOPIC="${ARGS[*]:-}"

if [ -z "$TOPIC" ]; then
  echo "Error: No research topic provided."
  echo "Usage: /deep-research [--test] [--providers LIST] <research topic>"
  echo ""
  echo "Example: /deep-research How do LLMs handle long-context reasoning?"
  exit 1
fi

# ── Check for existing session ────────────────────────────────────────────
if [ -f ".claude/deep-research.local.md" ]; then
  echo "Error: A research session is already active."
  echo "Use /cancel-research to abort it first, or wait for it to complete."
  exit 1
fi

# ── Check required dependencies ──────────────────────────────────────────
if ! command -v jq &>/dev/null; then
  echo "Error: jq is required (brew install jq / apt install jq)"
  exit 1
fi

if ! command -v claude &>/dev/null; then
  echo "Error: claude CLI is required (this plugin runs inside Claude Code)"
  exit 1
fi

# ── Resolve providers ───────────────────────────────────────────────────
if [ -n "$PROVIDERS_ARG" ]; then
  # Explicit provider selection — validate each one
  PROVIDERS="claude"
  IFS=',' read -ra REQUESTED <<< "$PROVIDERS_ARG"
  for p in "${REQUESTED[@]}"; do
    p=$(echo "$p" | tr -d ' ')
    case "$p" in
      claude) ;; # always included
      codex|gemini)
        if ! command -v "$p" &>/dev/null; then
          echo "Error: --providers specifies '$p' but the '$p' CLI is not installed."
          exit 1
        fi
        if [[ ",${PROVIDERS}," != *",${p},"* ]]; then
          PROVIDERS="${PROVIDERS},${p}"
        fi
        ;;
      *)
        echo "Error: Unknown provider '$p'. Valid providers: claude, codex, gemini"
        exit 1
        ;;
    esac
  done
else
  # Auto-detect available providers
  PROVIDERS="claude"
  command -v codex &>/dev/null && PROVIDERS="${PROVIDERS},codex"
  command -v gemini &>/dev/null && PROVIDERS="${PROVIDERS},gemini"
fi

# ── Verify CLI auth (best-effort checks) ─────────────────────────────────
WARNINGS=()

if [[ "$PROVIDERS" == *codex* ]]; then
  if ! codex --version &>/dev/null 2>&1; then
    WARNINGS+=("codex may not be authenticated — run 'codex login' if research fails")
  fi
fi

if [[ "$PROVIDERS" == *gemini* ]]; then
  if [ -z "${GEMINI_API_KEY:-}" ] && [ -z "${GOOGLE_API_KEY:-}" ]; then
    if [ ! -f "${HOME}/.gemini/oauth_creds.json" ] && [ ! -f "${HOME}/.config/gemini/oauth_creds.json" ]; then
      WARNINGS+=("gemini may not be authenticated — run 'gemini' once to set up auth, or set GEMINI_API_KEY")
    fi
  fi
fi

# ── Require at least 2 providers ──────────────────────────────────────────
PROVIDER_COUNT=$(echo "$PROVIDERS" | tr ',' '\n' | wc -l)
if [ "$PROVIDER_COUNT" -lt 2 ]; then
  echo "Error: At least 2 providers are required for cross-pollination."
  echo "Only found: ${PROVIDERS}"
  echo ""
  echo "Install at least one additional CLI:"
  echo "  codex  — npm install -g @openai/codex"
  echo "  gemini — npm install -g @google/gemini-cli"
  echo ""
  echo "Or specify providers explicitly: --providers codex,gemini"
  exit 1
fi

if [ ${#WARNINGS[@]} -gt 0 ]; then
  echo "Warnings:"
  for w in "${WARNINGS[@]}"; do
    echo "  ⚠ $w"
  done
  echo ""
fi

# ── Generate unique research ID ──────────────────────────────────────────
if command -v openssl &>/dev/null; then
  RAND_HEX=$(openssl rand -hex 3)
else
  RAND_HEX=$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')
fi
RESEARCH_ID="$(date +%Y%m%d-%H%M%S)-${RAND_HEX}"

# ── Determine model configuration ────────────────────────────────────────
if [ "$TEST_MODE" = true ]; then
  MAX_ITERS=2
  CLAUDE_MODEL="claude-haiku-4-5-20251001"
  CODEX_MODEL="gpt-5.1-codex-mini"
  CODEX_REASONING="low"
  GEMINI_MODEL="gemini-2.5-flash-lite"
  MODE_LABEL="TEST MODE (cheap models, 2 iterations)"
else
  MAX_ITERS=10
  CLAUDE_MODEL="claude-opus-4-6"
  CODEX_MODEL="gpt-5.3-codex"
  CODEX_REASONING="xhigh"
  GEMINI_MODEL="gemini-2.5-pro"
  MODE_LABEL="PRODUCTION (maximum reasoning depth)"
fi

# ── Create workspace ─────────────────────────────────────────────────────
WORKSPACE="research/${RESEARCH_ID}"
mkdir -p "$WORKSPACE" .claude

# ── Create state file ────────────────────────────────────────────────────
cat > .claude/deep-research.local.md << STATE_EOF
---
active: true
phase: research
research_id: ${RESEARCH_ID}
test_mode: ${TEST_MODE}
max_iterations: ${MAX_ITERS}
providers: ${PROVIDERS}
claude_model: ${CLAUDE_MODEL}
codex_model: ${CODEX_MODEL}
codex_reasoning: ${CODEX_REASONING}
gemini_model: ${GEMINI_MODEL}
started_at: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
---

${TOPIC}
STATE_EOF

# ── Determine council mode ───────────────────────────────────────────────
PROVIDER_COUNT=$(echo "$PROVIDERS" | tr ',' '\n' | wc -l)
if [ "$PROVIDER_COUNT" -eq 2 ]; then
  COUNCIL_MODE="Dual-agent council"
else
  COUNCIL_MODE="Full council (3 agents)"
fi

# ── Report success ───────────────────────────────────────────────────────
echo ""
echo "═══════════════════════════════════════════════════════════════"
echo "  Deep Research Council activated"
echo "═══════════════════════════════════════════════════════════════"
echo ""
echo "  Research ID:  ${RESEARCH_ID}"
echo "  Mode:         ${MODE_LABEL}"
echo "  Council:      ${COUNCIL_MODE}"
echo "  Topic:        ${TOPIC}"
echo ""
echo "  Agents:"
echo "    Claude  →  ${CLAUDE_MODEL}"
[[ "$PROVIDERS" == *codex* ]] && echo "    Codex   →  ${CODEX_MODEL} (reasoning: ${CODEX_REASONING})"
[[ "$PROVIDERS" == *gemini* ]] && echo "    Gemini  →  ${GEMINI_MODEL}"
echo ""
echo "  Max iterations per agent: ${MAX_ITERS}"
echo "  Workspace: ${WORKSPACE}/"
echo ""
echo "  Monitor progress in another terminal:"
echo "    tail -f ${WORKSPACE}/progress.log"
echo ""
echo "  Cancel with: /cancel-research"
echo ""
echo "═══════════════════════════════════════════════════════════════"
echo ""
