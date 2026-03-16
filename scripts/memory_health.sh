#!/usr/bin/env bash
# memory_health.sh — Memory system health check for HEARTBEAT.md
# Author: Agent: Mei
# Date: 2026-03-16

set -euo pipefail

# Configuration
WORKSPACE_DIR="${WORKSPACE_DIR:-$HOME/.openclaw/workspace}"
MEMORY_DIR="${MEMORY_DIR:-$WORKSPACE_DIR/memory}"
MEMORY_MD="$WORKSPACE_DIR/MEMORY.md"
OLLAMA_URL="${OLLAMA_URL:-http://127.0.0.1:11434}"
MAX_MEMORY_MD_SIZE=5120  # 5KB warning threshold

# Colors
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    BLUE='\033[0;34m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' NC=''
fi

log_ok() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; issues=$((issues + 1)); }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; issues=$((issues + 1)); }
log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }

issues=0

echo "Memory System Health Check"
echo "=========================="
echo ""

# Verify memory directory exists
if [[ ! -d "$MEMORY_DIR" ]]; then
    log_error "Memory directory not found: $MEMORY_DIR"
    exit 1
fi

# Count files by directory
total=$(find "$MEMORY_DIR" -name "*.md" -type f | wc -l | tr -d ' ')
daily_count=0
projects_count=0
contacts_count=0
decisions_count=0
root_count=0

if [[ -d "$MEMORY_DIR/daily" ]]; then
    daily_count=$(find "$MEMORY_DIR/daily" -maxdepth 1 -name "*.md" -type f | wc -l | tr -d ' ')
fi
if [[ -d "$MEMORY_DIR/projects" ]]; then
    projects_count=$(find "$MEMORY_DIR/projects" -maxdepth 1 -name "*.md" -type f | wc -l | tr -d ' ')
fi
if [[ -d "$MEMORY_DIR/contacts" ]]; then
    contacts_count=$(find "$MEMORY_DIR/contacts" -maxdepth 1 -name "*.md" -type f | wc -l | tr -d ' ')
fi
if [[ -d "$MEMORY_DIR/decisions" ]]; then
    decisions_count=$(find "$MEMORY_DIR/decisions" -maxdepth 1 -name "*.md" -type f | wc -l | tr -d ' ')
fi
# Root level (excluding subdirs)
root_count=$(find "$MEMORY_DIR" -maxdepth 1 -name "*.md" -type f | wc -l | tr -d ' ')

echo "Total .md files: $total"
echo "  daily/: $daily_count"
echo "  projects/: $projects_count"
echo "  contacts/: $contacts_count"
echo "  decisions/: $decisions_count"
echo "  root: $root_count"
echo ""

# Check for unmigrated daily files at root
unmigrated=0
for file in "$MEMORY_DIR"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md; do
    [[ -e "$file" ]] || continue
    # Skip auto-archive files
    [[ "$file" == *-auto-archive.md ]] && continue
    ((unmigrated++))
done

if [[ $unmigrated -gt 0 ]]; then
    log_warn "$unmigrated unmigrated daily files at root"
    echo "  Run: ./migrate_memory.sh --dry-run"
else
    log_ok "No unmigrated daily files at root"
fi

# Check Ollama embedding model
if curl -s --max-time 3 "$OLLAMA_URL/api/tags" 2>/dev/null | grep -q "nomic-embed-text"; then
    log_ok "nomic-embed-text model available"
else
    log_warn "nomic-embed-text model not detected at $OLLAMA_URL"
fi

# Check MEMORY.md size (should stay slim)
if [[ -f "$MEMORY_MD" ]]; then
    size=$(wc -c < "$MEMORY_MD" | tr -d ' ')
    size_kb=$(awk "BEGIN {printf \"%.1f\", $size / 1024}")
    if [[ $size -gt $MAX_MEMORY_MD_SIZE ]]; then
        log_warn "MEMORY.md size: ${size_kb}KB (should be <5KB)"
    else
        log_ok "MEMORY.md size: ${size_kb}KB (slim)"
    fi
else
    log_info "MEMORY.md not found at workspace root"
fi

# Final status
echo ""
if [[ $issues -eq 0 ]]; then
    echo -e "${GREEN}Status: HEALTHY${NC}"
    exit 0
else
    echo -e "${YELLOW}Status: NEEDS ATTENTION ($issues issues)${NC}"
    exit 1
fi
