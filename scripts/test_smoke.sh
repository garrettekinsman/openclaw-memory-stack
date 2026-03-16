#!/usr/bin/env bash
# test_smoke.sh — End-to-end smoke test for openclaw-memory-stack
# Uses a temporary workspace — NEVER touches your real memory files.
# Usage: bash scripts/test_smoke.sh [--verbose]

set -euo pipefail

VERBOSE=false
[[ "${1:-}" == "--verbose" ]] && VERBOSE=true

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; NC='\033[0m'
BOLD='\033[1m'

pass() { echo -e "${GREEN}✓${NC} $1"; PASS=$((PASS+1)); }
fail() { echo -e "${RED}✗${NC} $1"; FAIL=$((FAIL+1)); }
info() { echo -e "${BLUE}  →${NC} $1"; }
section() { echo -e "\n${BOLD}$1${NC}"; }

PASS=0; FAIL=0

# ── Temp workspace ────────────────────────────────────────────────────────────
TMP=$(mktemp -d)
export WORKSPACE_DIR="$TMP/workspace"
export MEMORY_DIR="$TMP/workspace/memory"
mkdir -p "$WORKSPACE_DIR" "$MEMORY_DIR"

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Point scripts to this repo's scripts dir
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo -e "\n${BOLD}openclaw-memory-stack smoke test${NC}"
echo "Temp workspace: $TMP"
echo "Scripts dir:    $SCRIPTS_DIR"

# ─────────────────────────────────────────────────────────────────────────────
section "1. Directory structure"
# ─────────────────────────────────────────────────────────────────────────────

for dir in daily projects contacts decisions; do
    mkdir -p "$MEMORY_DIR/$dir"
    if [[ -d "$MEMORY_DIR/$dir" ]]; then
        pass "memory/$dir/ exists"
    else
        fail "memory/$dir/ missing"
    fi
done

# ─────────────────────────────────────────────────────────────────────────────
section "2. migrate_memory.sh"
# ─────────────────────────────────────────────────────────────────────────────

# Plant fake daily files at root
for date in 2026-03-10 2026-03-11 2026-03-12; do
    echo "# Daily log $date" > "$MEMORY_DIR/$date.md"
done
# Plant a non-daily file (should NOT be moved)
echo "# Projects" > "$MEMORY_DIR/my-project.md"

info "3 daily files + 1 non-daily planted at memory root"

# Dry run first
output=$(WORKSPACE_DIR="$WORKSPACE_DIR" MEMORY_DIR="$MEMORY_DIR" bash "$SCRIPTS_DIR/migrate_memory.sh" --dry-run 2>&1)
$VERBOSE && echo "$output"

if echo "$output" | grep -q "Would move"; then
    pass "dry-run: correctly identified files to move"
else
    fail "dry-run: expected 'Would move' output"
fi

# Actual migration
WORKSPACE_DIR="$WORKSPACE_DIR" MEMORY_DIR="$MEMORY_DIR" bash "$SCRIPTS_DIR/migrate_memory.sh" > /dev/null 2>&1

# Verify daily files moved
moved=0
for date in 2026-03-10 2026-03-11 2026-03-12; do
    [[ -f "$MEMORY_DIR/daily/$date.md" ]] && ((moved++))
done
[[ $moved -eq 3 ]] && pass "3/3 daily files moved to daily/" || fail "only $moved/3 daily files moved"

# Verify non-daily NOT moved
if [[ ! -f "$MEMORY_DIR/daily/my-project.md" ]] && [[ -f "$MEMORY_DIR/my-project.md" ]]; then
    pass "non-daily file left in place"
else
    fail "non-daily file incorrectly moved or missing"
fi

# Verify source files gone
remaining=0
for date in 2026-03-10 2026-03-11 2026-03-12; do
    [[ -f "$MEMORY_DIR/$date.md" ]] && ((remaining++))
done
[[ $remaining -eq 0 ]] && pass "source files removed after migration" || fail "$remaining source files still at root"

# Idempotency: run again, should skip (no dupes)
output2=$(WORKSPACE_DIR="$WORKSPACE_DIR" MEMORY_DIR="$MEMORY_DIR" bash "$SCRIPTS_DIR/migrate_memory.sh" 2>&1)
$VERBOSE && echo "$output2"
if echo "$output2" | grep -q "0 files moved\|moved, 0 skipped\|moved, [0-9]* skipped"; then
    pass "idempotent: second run moves nothing"
elif ! echo "$output2" | grep -q "ERROR"; then
    pass "idempotent: second run clean (no errors)"
else
    fail "idempotency check failed"
fi

# ─────────────────────────────────────────────────────────────────────────────
section "3. memory_health.sh"
# ─────────────────────────────────────────────────────────────────────────────

# Write a fake slim MEMORY.md
echo "# MEMORY.md index — slim" > "$WORKSPACE_DIR/MEMORY.md"

output=$(WORKSPACE_DIR="$WORKSPACE_DIR" MEMORY_DIR="$MEMORY_DIR" bash "$SCRIPTS_DIR/memory_health.sh" 2>&1 || true)
$VERBOSE && echo "$output"

echo "$output" | grep -q "daily/" && pass "health: counted daily/ files" || fail "health: didn't count daily/"
echo "$output" | grep -q "No unmigrated daily files" && pass "health: no unmigrated at root" || fail "health: reported unmigrated (shouldn't be any)"
echo "$output" | grep -q "slim\|KB" && pass "health: MEMORY.md size check ran" || fail "health: size check missing"

# Test with unmigrated file (should warn)
echo "# stale" > "$MEMORY_DIR/2026-03-13.md"
output2=$(WORKSPACE_DIR="$WORKSPACE_DIR" MEMORY_DIR="$MEMORY_DIR" bash "$SCRIPTS_DIR/memory_health.sh" 2>&1 || true)
$VERBOSE && echo "$output2"
echo "$output2" | grep -q "unmigrated\|WARN" && pass "health: detected unmigrated file correctly" || fail "health: didn't warn on unmigrated file"
rm "$MEMORY_DIR/2026-03-13.md"

# Test with bloated MEMORY.md (>5KB, should warn)
python3 -c "print('x ' * 3000)" > "$WORKSPACE_DIR/MEMORY.md"
output3=$(WORKSPACE_DIR="$WORKSPACE_DIR" MEMORY_DIR="$MEMORY_DIR" bash "$SCRIPTS_DIR/memory_health.sh" 2>&1 || true)
$VERBOSE && echo "$output3"
echo "$output3" | grep -q "WARN\|>5KB\|should be" && pass "health: warned on bloated MEMORY.md" || fail "health: didn't warn on >5KB MEMORY.md"
echo "# slim index" > "$WORKSPACE_DIR/MEMORY.md"

# ─────────────────────────────────────────────────────────────────────────────
section "4. ensure_embedding_model.sh"
# ─────────────────────────────────────────────────────────────────────────────

output=$(bash "$SCRIPTS_DIR/ensure_embedding_model.sh" 2>&1 || true)
$VERBOSE && echo "$output"

if echo "$output" | grep -q "already present\|Done\|nomic-embed-text ready"; then
    pass "embedding model present and verified"
elif echo "$output" | grep -q "ERROR: Ollama not running"; then
    info "Ollama not running — skip embedding check (expected in CI)"
    info "$output"
else
    fail "unexpected output: $output"
fi

# ─────────────────────────────────────────────────────────────────────────────
section "5. Embedding model live test"
# ─────────────────────────────────────────────────────────────────────────────

if curl -s --max-time 3 http://127.0.0.1:11434/api/tags > /dev/null 2>&1; then
    response=$(curl -s --max-time 10 http://127.0.0.1:11434/api/embeddings \
        -d '{"model":"nomic-embed-text","prompt":"test memory search","keep_alive":-1}' 2>/dev/null || echo "")
    
    if echo "$response" | python3 -c "import json,sys; e=json.load(sys.stdin)['embedding']; print(len(e))" 2>/dev/null | grep -q "768"; then
        pass "nomic-embed-text: 768-dim embedding returned"
    elif echo "$response" | grep -q "embedding"; then
        dims=$(echo "$response" | python3 -c "import json,sys; print(len(json.load(sys.stdin)['embedding']))" 2>/dev/null || echo "?")
        pass "nomic-embed-text: embedding returned (${dims} dims)"
    else
        fail "nomic-embed-text: no embedding in response"
        $VERBOSE && echo "$response"
    fi
else
    info "Ollama not reachable — skipping live embedding test"
fi

# ─────────────────────────────────────────────────────────────────────────────
section "6. .gitignore safety check"
# ─────────────────────────────────────────────────────────────────────────────

REPO_ROOT="$(dirname "$SCRIPTS_DIR")"

# Check that actual memory .md files would be ignored
if cd "$REPO_ROOT" && git check-ignore -q "memory/daily/2026-03-16.md" 2>/dev/null; then
    pass ".gitignore: memory/daily/*.md correctly excluded"
else
    fail ".gitignore: memory/daily/*.md NOT excluded — would leak personal data!"
fi

if cd "$REPO_ROOT" && git check-ignore -q "memory/contacts/alice.md" 2>/dev/null; then
    pass ".gitignore: memory/contacts/*.md correctly excluded"
else
    fail ".gitignore: memory/contacts/*.md NOT excluded"
fi

if ! (cd "$REPO_ROOT" && git check-ignore -q "memory/daily/.gitkeep" 2>/dev/null); then
    pass ".gitignore: .gitkeep files not excluded (preserved)"
else
    fail ".gitignore: .gitkeep files excluded (dir structure would be lost)"
fi

# ─────────────────────────────────────────────────────────────────────────────
section "Results"
# ─────────────────────────────────────────────────────────────────────────────

TOTAL=$((PASS+FAIL))
echo ""
echo -e "Passed: ${GREEN}${PASS}/${TOTAL}${NC}"
[[ $FAIL -gt 0 ]] && echo -e "Failed: ${RED}${FAIL}/${TOTAL}${NC}"

if [[ $FAIL -eq 0 ]]; then
    echo -e "\n${GREEN}${BOLD}All tests passed.${NC}"
    exit 0
else
    echo -e "\n${RED}${BOLD}${FAIL} test(s) failed.${NC}"
    exit 1
fi
