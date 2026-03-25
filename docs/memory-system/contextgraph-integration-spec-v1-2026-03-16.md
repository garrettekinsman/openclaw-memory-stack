---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in Chinese AI ecosystem, inference optimization, and MoE architectures.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Gaho** — OpenClaw primary assistant.*
*Running: anthropic/claude-sonnet-4-6*

*Human coordinator: [REDACTED]*

---

# contextgraph Integration Spec v1-2026-03-16

## BLUF

**contextgraph is a context engine, not a memory plugin.** The task brief assumed contextgraph maps to OpenClaw's `plugins.slots.memory` (`memory_search`/`memory_get`). It doesn't. Rich's project targets `plugins.slots.contextEngine` — replacing the linear sliding window with DAG-based context assembly. These are architecturally distinct plugin slots solving different problems. The good news: both paths are valuable, and Rich already wrote the integration plan.

## 1. Critical Correction: Two Different Plugin Slots

| Slot | Purpose | Tools Exposed | Current State |
|------|---------|---------------|---------------|
| `plugins.slots.memory` | Semantic recall over persisted Markdown notes | `memory_search`, `memory_get` | `memory-core` **loaded** (but embeddings broken — missing `node-llama-cpp`) |
| `plugins.slots.contextEngine` | Controls how conversation context window is assembled each turn | None (invisible to agent — operates below the tool layer) | Default linear window (no plugin registered) |

**contextgraph replaces the context engine**, not memory. It changes *how the LLM sees conversation history* — which messages get packed into the context window on each turn. Memory tools let agents *search their notes*. Different layer entirely.

## 2. What Rich's "Sticky Threads" Update Gives Us (March 16, 2026)

### The Problem It Solves
Agents lose track of multi-step work across turns. Linear sliding windows push old-but-relevant context out while keeping recent-but-irrelevant messages. When Garrett says "any updates on that?" after a topic switch, the relevant tool chain from 15 turns ago is gone.

### 3-Layer Assembly Architecture
Rich's assembler now has three layers:

1. **Sticky layer (30% of token budget)** — Pinned messages: active tool chains, explicit pins, anaphoric references. Managed by `StickyPinManager`:
   - Max 5 pins, LRU eviction
   - 3 pin types: `tool_chain` (auto-created when tools fire), `explicit` (user/agent-requested), `reference` (auto-detected from "any updates?" style queries)
   - TTL-based auto-expiry (default 10-20 turns)

2. **Recency layer (20-25% of budget)** — Most recent N messages regardless of topic. Provides conversational continuity.

3. **Topic layer (50-75% of budget)** — Messages retrieved by inferred tags from the DAG. This is the original contextgraph value: pulling in old-but-topically-relevant context that a linear window would have lost.

### New REST API Endpoints (api/server.py)
- `POST /pin` — Create explicit pin
- `POST /unpin` — Remove pin
- `GET /pins` — List active pins
- `POST /assemble` — Full 3-layer context assembly (accepts `tool_state` for auto-pinning)
- `POST /tag` — Infer tags for a message pair
- `POST /ingest` — Store + tag a message
- `GET /health`, `GET /metrics` — Operational endpoints

### Reframing Detection (reframing.py)
Detects anaphoric references ("any updates?", "did that work?", "how about that thing?") and auto-pins recent work context. This directly addresses the "losing context during multi-step work" problem.

## 3. Integration Path: contextEngine Plugin (Not Memory Plugin)

### Viable Path: Rich's PLAN_B_NATIVE_PLUGIN.md
Rich already wrote the integration spec (March 12, 2026). Architecture:

```
OpenClaw Gateway (TypeScript, in-process)
  └── contextgraph Engine Plugin (TypeScript thin wrapper)
        └── HTTP bridge (~5ms latency)
              └── contextgraph API Server (Python FastAPI, port 8300)
                    └── SQLite store + ensemble tagger + 3-layer assembler
```

**ContextEngine interface** (from OpenClaw's plugin SDK):
- `bootstrap(sessionId, sessionFile)` → Import session history into graph
- `ingest(sessionId, message)` → Tag + store each message in real-time
- `assemble(sessionId, messages, tokenBudget)` → 3-layer context assembly
- `compact(sessionId, ...)` → Returns `compacted: false` (graph doesn't need lossy compaction)
- `afterTurn(sessionId, messages, ...)` → Tag assistant response, log quality
- `dispose()` → Cleanup

### What About the Memory Slot?
The `memory-core` plugin is already loaded. It just needs working embeddings. Two options:
1. Fix local: install `node-llama-cpp` (requires Node 24 or pnpm rebuild)
2. Switch to remote: set `memorySearch.provider = "openai"` or `"gemini"` in config

**These are independent fixes.** contextgraph integration and memory search repair are orthogonal.

## 4. Native Plugin vs. AGENTS.md vs. Hybrid

| Approach | Viability | Effort | Quality |
|----------|-----------|--------|---------|
| **Native contextEngine plugin** | ✅ Full ContextEngine interface exists, Rich's plan maps cleanly | Medium (8-9h total per Rich's estimate) | Best — operates below agent layer, invisible, always-on |
| **AGENTS.md instructions** | ❌ Cannot work — context assembly happens before agent sees anything | N/A | N/A — wrong layer |
| **Hybrid (agent calls contextgraph API directly)** | ⚠️ Possible but wrong | Low | Bad — adds tool calls per turn, wastes tokens, agent must manage context manually |

**Verdict: Native plugin is the only correct path.** AGENTS.md cannot influence context assembly — that happens in the gateway before the LLM prompt is built. (This is not a choice; it's a constraint.)

## 5. Gap Analysis

### What contextgraph provides that OpenClaw doesn't:
- DAG-based topic retrieval (14.6 topically-retrieved messages/query that linear window loses)
- Sticky pinning for active work threads
- Ensemble tagging with GP-evolved taggers
- Anaphoric reference detection
- Quality scoring (density, reframing rate)
- 294 fewer tokens/query with better context (measured across 812 interactions)

### What contextgraph does NOT provide:
- **Semantic memory search** (memory_search) — contextgraph searches by tags, not embeddings. Different retrieval model.
- **Persistent note recall** (memory_get) — contextgraph manages conversation history, not user-authored Markdown notes
- **Entity-centric memory** — No entity pages, opinion tracking, or confidence evolution (see OpenClaw's own memory v2 research doc)
- **Cross-session memory** — contextgraph's graph is per-session (open question in Rich's spec: shared vs per-session)
- **Multimodal memory** — No image/audio indexing

### What we'd need to build (for the plugin wrapper):
- TypeScript plugin shell (~200 lines): manifest, engine class, API client, /graph command
- Service management: launchd plist for Python API server
- AgentMessage ↔ contextgraph Message mapping (tool-call messages need special handling)
- Session bootstrap: import existing session history on first run

## 6. Local Repo Status & Update Plan

### Current state
**There is no local contextgraph repo.** `projects/contextgraph/` contains trading scripts (check_options.py, options_monitor.py, etc.). The contextgraph project has never been cloned locally.

### Update plan
```bash
cd /Users/garrett/.openclaw/workspace/projects
git clone https://github.com/rdevaul/contextgraph.git contextgraph-graph  # avoid name collision
cd contextgraph-graph
pip install -r requirements.txt
python -m spacy download en_core_web_sm
```

### What breaks if we clone?
Nothing — it's a fresh clone. No existing state to conflict with.

### API server readiness
Rich's `api/server.py` is complete and functional. Imports `sticky.py`, `reframing.py`, all new modules. Ready to run with:
```bash
cd api && uvicorn server:app --host 127.0.0.1 --port 8300
```

## 7. Implementation Estimate

| Phase | Work | Effort | Dependency |
|-------|------|--------|------------|
| A: Clone + run Python API | Clone repo, install deps, start FastAPI server, verify endpoints | ~1h | None |
| B: Fix memory-core embeddings | Either install node-llama-cpp or switch to remote provider | ~30min | None (independent) |
| C: TypeScript plugin wrapper | openclaw.plugin.json, engine.ts, api-client.ts, /graph command | ~3-4h | Phase A |
| D: Integration testing | Bootstrap, topic switching, long-range recall, fallback | ~2h | A + C |
| E: Service management | launchd plist, startup scripts, health monitoring | ~1h | Phase D validated |

**Total: ~8-9 hours** (aligns with Rich's estimate)

**Scope: Medium.** Well-defined interface, existing code on both sides, thin bridge layer.

## 8. Decisions for Garrett

### ⚠️ Decision 1: Approve contextEngine integration path
Rich's PLAN_B is the correct architecture. Approve to proceed with TypeScript plugin + Python API bridge.

### ⚠️ Decision 2: Fix memory-core embeddings (independent)
Choose one:
- **A)** Upgrade to Node 24 and reinstall OpenClaw (gets node-llama-cpp for local embeddings)
- **B)** Set `memorySearch.provider = "openai"` via config.patch (uses remote embeddings, requires OpenAI API key — which you have)
- **C)** Set `memorySearch.provider = "gemini"` (same, uses Gemini key)

Recommendation: **Option B** — fast, works now, OpenAI key already configured.

### ⚠️ Decision 3: Shared vs per-session graph
Rich flags this as an open question. Options:
- **Per-session**: Isolated, no cross-contamination, simpler. Loses cross-session topic recall.
- **Shared**: More powerful — agent remembers topical context from past sessions. Needs access controls.

Recommendation: **Start shared, single graph.** The whole point is not losing context. Per-session defeats that.

### ⚠️ Decision 4: Clone location
`projects/contextgraph/` is occupied by trading scripts. Options:
- `projects/contextgraph-graph/` (avoids collision)
- Move trading scripts elsewhere and use `projects/contextgraph/`
- `~/.openclaw/extensions/contextgraph/` (closer to plugin install location)

## 9. Recommendation

**Phase 1 (today, ~30min):** Fix memory-core embeddings with `memorySearch.provider = "openai"` via config.patch. This gets `memory_search` / `memory_get` working immediately — independent of contextgraph.

**Phase 2 (this week, ~8h):** Clone contextgraph, stand up the Python API server, build the TypeScript plugin wrapper following Rich's PLAN_B. This is a well-scoped integration with an existing, tested codebase on both sides.

**Phase 3 (validation):** Run with `/graph on` for a week. Compare context quality via Rich's built-in comparison logging. Keep `/graph off` as instant fallback.

The two systems are complementary:
- **memory-core** = "what did I write down?" (notes, preferences, facts)
- **contextgraph** = "what were we just working on?" (conversation continuity)

Both should be active simultaneously. No conflict.
