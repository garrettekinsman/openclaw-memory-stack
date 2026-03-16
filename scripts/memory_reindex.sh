#!/usr/bin/env bash
# memory_reindex.sh — Trigger embedding reindex after migration
# Author: Agent: Mei (production version)
# Date: 2026-03-16

set -euo pipefail

# Configuration
WORKSPACE_DIR="${WORKSPACE_DIR:-$HOME/.openclaw/workspace}"
MEMORY_DIR="${MEMORY_DIR:-$WORKSPACE_DIR/memory}"
OLLAMA_URL="${OLLAMA_URL:-http://127.0.0.1:11434}"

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
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }

# Check Ollama is responding
echo "Checking Ollama at $OLLAMA_URL..."

if ! curl -s --max-time 5 "$OLLAMA_URL/api/tags" > /dev/null 2>&1; then
    log_error "Ollama not responding at $OLLAMA_URL"
    echo ""
    echo "Troubleshooting:"
    echo "  1. Check if Ollama is running: ollama ps"
    echo "  2. Check the URL: curl $OLLAMA_URL/api/tags"
    exit 1
fi
log_ok "Ollama responding at $OLLAMA_URL"

# Check nomic-embed-text is available
if ! curl -s --max-time 5 "$OLLAMA_URL/api/tags" | grep -q "nomic-embed-text"; then
    log_warn "nomic-embed-text model not found"
    echo "  Pull it with: ollama pull nomic-embed-text"
else
    # Test actual embedding call
    response=$(curl -s --max-time 10 "$OLLAMA_URL/api/embeddings" \
        -d '{"model":"nomic-embed-text","prompt":"test"}' 2>/dev/null || echo "")
    
    if echo "$response" | grep -q "embedding"; then
        log_ok "nomic-embed-text model responding"
    else
        log_warn "nomic-embed-text not responding to embedding requests"
    fi
fi

# Count .md files in memory
if [[ ! -d "$MEMORY_DIR" ]]; then
    log_error "Memory directory not found: $MEMORY_DIR"
    exit 1
fi

file_count=$(find "$MEMORY_DIR" -name "*.md" -type f | wc -l | tr -d ' ')
log_info "Found $file_count .md files in memory/"

# Try to trigger reindex
echo ""
if command -v openclaw &> /dev/null; then
    # Note: the command is 'memory index', not 'memory reindex'
    if openclaw memory index --help &> /dev/null 2>&1; then
        log_info "Triggering: openclaw memory index --force"
        if openclaw memory index --force 2>&1; then
            log_ok "Reindex triggered successfully"
        else
            log_warn "Reindex command returned non-zero exit"
        fi
    else
        log_warn "openclaw memory index command not available"
        echo ""
        echo "Manual reindex options:"
        echo "  1. Wait for next heartbeat (auto-reindex)"
        echo "  2. Check openclaw memory --help for available commands"
    fi
else
    log_warn "openclaw CLI not found in PATH"
    echo ""
    echo "Manual reindex:"
    echo "  The embedding index will auto-update on next memory access."
    echo "  Or run: openclaw memory index --force (when CLI is available)"
fi

echo ""
log_ok "Reindex check complete"
exit 0
