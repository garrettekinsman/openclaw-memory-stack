#!/usr/bin/env bash
# ensure_embedding_model.sh
# Ensures nomic-embed-text is available in Ollama for memory search.
# Run at boot or on any new machine that runs OpenClaw.
# Machine-agnostic: works on Mac Mini, Framework1, Mac Studio.

MODEL="nomic-embed-text:latest"
OLLAMA_URL="http://127.0.0.1:11434"

echo "[embeddings] Checking Ollama availability..."
if ! curl -sf "$OLLAMA_URL/api/tags" > /dev/null 2>&1; then
    echo "[embeddings] ERROR: Ollama not running at $OLLAMA_URL"
    exit 1
fi

echo "[embeddings] Checking for $MODEL..."
if ollama list 2>/dev/null | grep -q "nomic-embed-text"; then
    echo "[embeddings] $MODEL already present — nothing to do."
    exit 0
fi

echo "[embeddings] Pulling $MODEL (274MB)..."
ollama pull "$MODEL"
echo "[embeddings] Done. nomic-embed-text ready for memory search."
