#!/usr/bin/env bash
# AI code review using zclaude (Z.AI API + Claude CLI)
# Called from pre-commit hook. Reviews staged changes and decides allow/block.

# Skip if SKIP_AI_REVIEW is set
if [ "${SKIP_AI_REVIEW:-}" = "1" ]; then
  exit 0
fi

# Get staged diff
DIFF=$(git diff --cached --diff-algorithm=minimal)

if [ -z "$DIFF" ]; then
  exit 0
fi

# Truncate massive diffs
MAX_CHARS=15000
if [ ${#DIFF} -gt $MAX_CHARS ]; then
  DIFF="${DIFF:0:$MAX_CHARS}
... (truncated, diff too large)"
fi

# Write diff to temp file to avoid shell escaping issues
TMPFILE=$(mktemp)
trap "rm -f $TMPFILE" EXIT

cat > "$TMPFILE" <<'PROMPT_HEAD'
You are a strict code review gate for a pre-commit hook.
Review the staged git diff. Return ONLY valid JSON, no markdown, no code fences.

JSON format:
{"allow":BOOLEAN,"risk":"low|medium|high","issues":[{"severity":"error|warning|info","file":"PATH","description":"TEXT"}],"summary":"TEXT"}

BLOCKING RULES (allow=false):
- ANY severity "error" issue MUST set allow=false
- SQL injection, command injection, XSS, path traversal = error, allow=false
- Hardcoded secrets, passwords, API keys = error, allow=false
- Data loss risks (rm -rf, DROP TABLE, unguarded deletes) = error, allow=false
- Obvious logic bugs that will crash at runtime = error, allow=false
- If risk is "high", allow MUST be false

PASSING RULES (allow=true):
- No error-level issues found
- Only warnings/info (style, naming, minor improvements)

Staged diff:
PROMPT_HEAD

echo "$DIFF" >> "$TMPFILE"

PROMPT=$(cat "$TMPFILE")

echo "🔍 AI reviewing staged changes..."

# zclaude env vars (Z.AI API)
export ANTHROPIC_AUTH_TOKEN="${ANTHROPIC_AUTH_TOKEN:?Set ANTHROPIC_AUTH_TOKEN env var}"
export ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL:-https://api.z.ai/api/anthropic}"
export API_TIMEOUT_MS="${API_TIMEOUT_MS:-120000}"
export ANTHROPIC_DEFAULT_SONNET_MODEL="${ANTHROPIC_DEFAULT_SONNET_MODEL:-GLM-4.7}"

RESPONSE=$(claude -p "$PROMPT" \
  --model sonnet \
  --output-format json \
  --no-session-persistence \
  --no-chrome \
  --system-prompt "You are a code review bot. Return only valid JSON." \
  2>&1)

if [ $? -ne 0 ]; then
  echo "⚠️  AI review failed. Allowing commit."
  exit 0
fi

# Parse JSON - claude --output-format json wraps in .result (string)
RESULT=$(echo "$RESPONSE" | jq -r '.result // empty' 2>/dev/null)

# Strip markdown code fences if present (```json ... ```)
RESULT=$(echo "$RESULT" | sed 's/^```json//;s/^```//;s/```$//' | sed '/^$/d')

# Try parsing .result as JSON string
ALLOW=$(echo "$RESULT" | jq -r '.allow // true' 2>/dev/null)
RISK=$(echo "$RESULT" | jq -r '.risk // "unknown"' 2>/dev/null)
SUMMARY=$(echo "$RESULT" | jq -r '.summary // "No summary"' 2>/dev/null)
ISSUES=$(echo "$RESULT" | jq -r '.issues // []' 2>/dev/null)

# Fallback: result might not be valid JSON (just text)
if [ "$ALLOW" = "" ] || [ "$ALLOW" = "null" ]; then
  echo "⚠️  Could not parse AI response. Allowing commit."
  echo "   Raw: $RESULT"
  exit 0
fi

# Override: if risk=high or any error-level issues exist, force block
ERROR_COUNT=$(echo "$ISSUES" | jq '[.[] | select(.severity == "error")] | length' 2>/dev/null || echo "0")
if [ "$RISK" = "high" ] || [ "$ERROR_COUNT" -gt 0 ]; then
  ALLOW="false"
fi

# Display
echo ""
if [ "$ALLOW" = "true" ]; then
  echo "✅ AI Review: PASSED (risk: $RISK)"
else
  echo "❌ AI Review: BLOCKED (risk: $RISK)"
fi
echo "   $SUMMARY"

ISSUE_COUNT=$(echo "$ISSUES" | jq 'length' 2>/dev/null || echo "0")
if [ "$ISSUE_COUNT" -gt 0 ]; then
  echo ""
  echo "   Issues:"
  echo "$ISSUES" | jq -r '.[] | "   [\(.severity)] \(.file): \(.description)"' 2>/dev/null
fi
echo ""

if [ "$ALLOW" = "false" ]; then
  echo "Commit blocked by AI review."
  echo "  Skip AI review: SKIP_AI_REVIEW=1 git commit ..."
  echo "  Skip all hooks: git commit --no-verify"
  echo ""
  exit 1
fi

exit 0
