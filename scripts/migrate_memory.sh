#!/usr/bin/env bash
# migrate_memory.sh — One-shot migration of daily files to daily/ subdirectory
# Author: Agent: Vera (reviewed by Agent: Mei)
# Date: 2026-03-16

set -euo pipefail

# Configuration
WORKSPACE_DIR="${WORKSPACE_DIR:-$HOME/.openclaw/workspace}"
MEMORY_DIR="${MEMORY_DIR:-$WORKSPACE_DIR/memory}"
DAILY_DIR="$MEMORY_DIR/daily"

# Colors (if terminal supports them)
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    BLUE='\033[0;34m'
    NC='\033[0m' # No Color
else
    RED='' GREEN='' YELLOW='' BLUE='' NC=''
fi

# Flags
DRY_RUN=false

usage() {
    echo "Usage: $0 [--dry-run]"
    echo ""
    echo "Migrate daily log files from memory/ to memory/daily/"
    echo ""
    echo "Options:"
    echo "  --dry-run    Show what would be moved without doing it"
    echo "  -h, --help   Show this help message"
    exit 0
}

log_ok() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_dry() { echo -e "${BLUE}[DRY RUN]${NC} $1"; }

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            log_error "Unknown option: $1"
            usage
            ;;
    esac
done

# Verify memory directory exists
if [[ ! -d "$MEMORY_DIR" ]]; then
    log_error "Memory directory not found: $MEMORY_DIR"
    exit 1
fi

# Create daily directory if needed
if [[ ! -d "$DAILY_DIR" ]]; then
    if $DRY_RUN; then
        log_dry "Would create: $DAILY_DIR"
    else
        mkdir -p "$DAILY_DIR"
        log_ok "Created: $DAILY_DIR"
    fi
fi

# Find all YYYY-MM-DD.md files at memory root (strict regex, no auto-archive)
# Pattern: exactly 4 digits, dash, 2 digits, dash, 2 digits, .md
moved=0
skipped=0
errors=0

cd "$MEMORY_DIR"

for file in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md; do
    # Check if glob matched anything
    [[ -e "$file" ]] || continue
    
    # Double-check it's not an auto-archive (shouldn't match glob, but be safe)
    if [[ "$file" == *-auto-archive.md ]]; then
        continue
    fi
    
    dest="$DAILY_DIR/$file"
    
    # Safety: don't overwrite existing files
    if [[ -e "$dest" ]]; then
        log_warn "Skipping (already exists): $file"
        ((skipped++))
        continue
    fi
    
    if $DRY_RUN; then
        log_dry "Would move: $file -> daily/$file"
    else
        if mv "$file" "$dest"; then
            ((moved++))
        else
            log_error "Failed to move: $file"
            ((errors++))
        fi
    fi
done

# Summary
echo ""
if $DRY_RUN; then
    # Count files that would be moved
    count=0
    for file in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md; do
        [[ -e "$file" ]] || continue
        [[ "$file" == *-auto-archive.md ]] && continue
        dest="$DAILY_DIR/$file"
        [[ -e "$dest" ]] && continue
        ((count++))
    done
    log_info "$count files would be moved, $skipped would be skipped"
else
    log_info "$moved files moved, $skipped skipped"
    if [[ $errors -gt 0 ]]; then
        log_error "$errors errors occurred"
        exit 1
    fi
fi

exit 0
