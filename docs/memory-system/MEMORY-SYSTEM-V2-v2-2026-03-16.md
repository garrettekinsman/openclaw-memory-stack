---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in Chinese AI ecosystem, inference optimization, and MoE architectures.*
*Running: anthropic/claude-opus-4-6*

*Source docs: MEMORY-SYSTEM-V2-v1-2026-03-15.md (Mei), contextgraph-integration-spec-v1-2026-03-16.md (Mei)*
*Prior design: MEMORY-PROJECT.md (Vera+Mei, 2026-03-14)*

*Human coordinator: [REDACTED]*

---

# Memory System V2 — Architecture v2-2026-03-16

## BLUF

V1 conflated two separate OpenClaw plugin slots into one system. They're distinct:

- **`plugins.slots.contextEngine`** — assembles conversation history per-turn (Rich's contextgraph: DAG + GP tagger + Sticky Threads). Operates *below* the agent layer. Invisible to tools.
- **`plugins.slots.memory`** — semantic recall over workspace Markdown (`memory_search`, `memory_get`). `memory-core` is already loaded but broken (missing embeddings provider).

The `memory-graph/` folder remains — but as an **MD Graph index layer** that feeds into `memory-core`, not as a standalone replacement. Three systems, three layers, one stack.

---

## Correction: The Plugin Slot Confusion

V1 treated contextgraph as a memory/retrieval plugin that agents query via tool calls. Wrong on two counts:

1. **contextgraph targets `contextEngine`**, not `memory`. It controls which conversation messages enter the LLM's context window each turn. The agent never calls it — it runs before the agent sees anything.

2. **`memory-core` already occupies the `memory` slot.** It exposes `memory_search` and `memory_get` as agent tools. It's broken only because `node-llama-cpp` failed to build (local embeddings). Fix: switch to `memorySearch.provider = "openai"` via `config.patch`.

These are orthogonal systems solving orthogonal problems:

| | contextEngine (contextgraph) | memory (memory-core) |
|---|---|---|
| **Question answered** | "What were we just working on?" | "What did I write down about X?" |
| **Operates at** | Gateway layer, pre-prompt | Agent layer, tool calls |
| **Agent awareness** | None — invisible | Full — agent calls `memory_search` |
| **Data source** | Conversation history (session messages) | Workspace Markdown files |
| **Retrieval model** | DAG + tag-based + sticky pinning | Embedding similarity |
| **State** | Not installed (default linear window) | Installed, embeddings broken |

---

## The Correct 4-Layer Stack

```
User message
    │
    ▼
┌─────────────────────────────────────────────────────────┐
│  LAYER 1: contextEngine (contextgraph)                  │
│  Plugin slot: plugins.slots.contextEngine               │
│                                                         │
│  3-layer assembly:                                      │
│    Sticky (30%) — pinned tool chains, explicit pins     │
│    Recency (25%) — most recent N messages               │
│    Topic (50-75%) — DAG-retrieved by inferred tags      │
│                                                         │
│  Output: assembled conversation history                 │
│  Agent sees: curated context window, not raw history    │
│  Implementation: TS plugin wrapper → HTTP → Python API  │
└──────────────────────┬──────────────────────────────────┘
                       │
                       ▼
┌─────────────────────────────────────────────────────────┐
│  LAYER 2: System prompt injection                       │
│  (OpenClaw bootstrap — not a plugin)                    │
│                                                         │
│  Injects: SOUL.md, USER.md, AGENTS.md, TOOLS.md        │
│  Fixed cost: ~2,000-3,000 tokens                        │
│  Agent sees: workspace config as system prompt           │
└──────────────────────┬──────────────────────────────────┘
                       │
                       ▼
┌─────────────────────────────────────────────────────────┐
│  LAYER 3: memory_search / memory_get                    │
│  Plugin slot: plugins.slots.memory (memory-core)        │
│                                                         │
│  Agent calls memory_search("framework1 timeouts")       │
│  memory-core queries:                                   │
│    - MEMORY.md                                          │
│    - memory/*.md (daily logs)                           │
│    - memory-graph/ index (MD Graph, see below)          │
│  Returns: ranked snippets by embedding similarity       │
│  Implementation: OpenAI remote embeddings               │
└──────────────────────┬──────────────────────────────────┘
                       │
                       ▼
┌─────────────────────────────────────────────────────────┐
│  LAYER 4: Agent response                                │
│  Has: curated history + system config + recalled notes  │
└─────────────────────────────────────────────────────────┘
```

Each layer is independent. Any can fail without breaking the others. (That's the point.)

---

## The `memory-graph/` Role — Updated

### What it was (V1): standalone retrieval system replacing flat-file memory
### What it is (V2): pre-computed MD Graph index feeding memory-core

The adjacency map, tag index, and backlink graph are still built exactly as V1 described. But instead of the agent querying them directly via a custom script, they become a **structured index** that `memory-core` can search over.

**How it feeds memory-core:**

1. `build_adjacency.py` scans workspace → produces `adjacency.json` + `index/by-tag.json`
2. memory-core's embeddings index includes `memory-graph/` Markdown files
3. When agent calls `memory_search("framework1")`, memory-core searches both:
   - Raw Markdown files (MEMORY.md, daily logs) via embedding similarity
   - MD Graph index files via embedding similarity (tags and backlinks improve hit quality)
4. Tag hierarchy in `tag-vocabulary.json` improves retrieval precision — files tagged `framework1` rank higher for infrastructure queries than generic `code`-tagged files

**What stays the same from V1:**
- `memory-graph/` as isolation boundary
- `adjacency.json` never enters the prompt (script-only lookup table)
- Tag hierarchy prevents explosion (top-3 hard cap still applies if we add custom retrieval)
- Rollback: `rm -rf memory-graph/` restores pre-graph state

**What changes:**
- No custom `query.py` tool exposed to agents — `memory_search` is the interface
- No Tier 1/Tier 2 pipeline at session start — memory-core handles retrieval on-demand
- GP tagger's role moves to Layer 1 (contextgraph), not Layer 3 (memory)

```
memory-graph/
├── README.md
├── adjacency.json           # Precomputed graph (feeds memory-core index)
├── tag-vocabulary.json      # Controlled tag list
├── shadow-log.jsonl         # Shadow comparison: graph-enhanced vs baseline memory
├── index/
│   ├── by-tag.json          # tag → [file paths]
│   └── by-type.json         # type → [file paths]
└── scripts/
    ├── build_adjacency.py   # Workspace scan → adjacency.json
    ├── shadow_compare.py    # Log memory-core results with/without graph
    └── validate.py          # Integrity checks
```

---

## Shadow Mode — Updated for Two Systems

Shadow mode applies **separately** to each plugin slot. They're independent systems on independent timelines.

### Shadow: contextEngine (contextgraph)

Rich's PLAN_B already specifies this. The contextgraph plugin runs in parallel with the default linear window. Both assemble context; only the default's output is used. The contextgraph result is logged for comparison.

```
Each turn:
  Default linear window → assembles context → used by agent
  contextgraph plugin  → assembles context → logged to shadow_log
  
Compare: did contextgraph preserve relevant context that linear window lost?
Metric: topic recall at turn N (was the context from turn N-15 still available?)
```

**Promotion:** flip `plugins.slots.contextEngine` from default to contextgraph. Requires Garrett approval. Instant rollback: revert config.

### Shadow: memory-core + MD Graph

The memory plugin is already active (just broken). Once embeddings are fixed, shadow mode means comparing retrieval **with** the MD Graph index files vs **without** them.

```
Each memory_search call:
  Baseline: search MEMORY.md + daily logs only
  Enhanced: search MEMORY.md + daily logs + memory-graph/ index files
  
Compare: did graph-indexed files improve result relevance?
Log to: memory-graph/shadow-log.jsonl
```

**Promotion:** ensure `memory-graph/` files are in memory-core's index path. They may already be (memory-core indexes workspace Markdown by default). Verify after embeddings fix.

---

## Decisions — Updated from V1

### Preserved from V1 (answered or reframed)

| # | Decision | V1 Status | V2 Update |
|---|----------|-----------|-----------|
| 1 | Token hard cap: 1,000 for retrieved context? | Open | **Reframed.** memory-core manages its own token budget. The 1,000-token cap applies to Layer 1 (contextgraph topic layer budget), not Layer 3. |
| 2 | Top-3 file nodes, top-2 CG interactions? | Open | **Reframed.** memory-core returns its own top-k. contextgraph assembler has its own budget split (30/25/75). No cross-layer k limits needed. |
| 3 | 10-line snippet window? | Open | **Absorbed.** memory-core returns snippets natively. No custom snippet extraction needed. |
| 4 | GP tagger fitness threshold ≥0.6? | Open | **Still valid** for Layer 1 contextgraph tag selection. Not relevant to Layer 3 memory search. |
| 5 | Cron every 30 min for rebuild? | Open | **Still valid** for `build_adjacency.py`. Keeps MD Graph index fresh. |
| 6 | ContextGraph restoration needed for Tier 1? | Open | **Answered.** Yes — contextgraph is Layer 1. Clone repo, run API server, build TS plugin wrapper. Rich's PLAN_B specifies the path. |
| 7 | Approve this architecture? | Open | **Superseded** by this V2 doc. Re-asking below. |

### New Decisions (from integration spec)

| # | Decision | Recommendation | Rationale |
|---|----------|---------------|-----------|
| 8 | **Approve contextEngine plugin path?** | Yes — Rich's PLAN_B (TS wrapper + HTTP bridge to Python API) | Only correct architecture. AGENTS.md cannot influence context assembly — it happens before the agent exists. |
| 9 | **Fix memory-core embeddings — which provider?** | OpenAI remote (`memorySearch.provider = "openai"`) | Fast fix (~30 min). OpenAI key already configured. Local embeddings require Node 24 upgrade. |
| 10 | **Shared vs per-session contextgraph?** | Start shared, single graph | Per-session defeats the purpose — the value is cross-session topic recall. Access controls can come later. |
| 11 | **contextgraph clone location?** | `projects/contextgraph-graph/` | `projects/contextgraph/` is occupied by trading scripts. Avoids collision. |
| 12 | **Approve V2 architecture?** | If yes → implementation begins with Phase 1 (embeddings fix) | Non-destructive, parallel, independently rollbackable. |

---

## Implementation Roadmap

Sequenced by dependency chain and quick-win priority.

### Phase 1: Fix memory-core Embeddings (Day 1, ~30 min)
**Quick win. Independent of everything else.**

```bash
openclaw gateway config.patch '{"plugins":{"memory":{"memorySearch":{"provider":"openai"}}}}'
```

- Unblocks `memory_search` and `memory_get` tools immediately
- Agents gain semantic recall over MEMORY.md + daily logs
- No code to write, no repos to clone
- Verify: agent calls `memory_search("framework1")` → gets results

**Rollback:** revert config.patch (switch back to local provider).

### Phase 2: Build MD Graph Index (Week 1, ~4-6h)
**Enhances Phase 1. Independent of Phase 3.**

1. Write `build_adjacency.py` — scan workspace `.md` files, extract frontmatter tags + `[[backlinks]]`, produce `adjacency.json` + `index/by-tag.json`
2. Add frontmatter tags to key workspace files (AGENTS.md, TOOLS.md, skills/*/SKILL.md)
3. Define `tag-vocabulary.json` with hierarchy (from MEMORY-PROJECT.md expanded tag set)
4. Set up cron: rebuild every 30 min
5. Verify memory-core indexes `memory-graph/` files (should be automatic — it indexes workspace Markdown)
6. Begin shadow logging: compare `memory_search` results with and without graph-indexed files

**Rollback:** `rm -rf memory-graph/`, remove cron entry.

### Phase 3: contextEngine Plugin (Week 2-3, ~8-9h)
**Most complex. Depends on Rich's API server being runnable.**

1. Clone contextgraph repo to `projects/contextgraph-graph/`
2. Install deps, start FastAPI server on port 8300
3. Build TypeScript plugin wrapper (~200 lines):
   - `openclaw.plugin.json` manifest
   - Engine class implementing `bootstrap`, `ingest`, `assemble`, `compact`, `afterTurn`, `dispose`
   - HTTP client to Python API
4. Set up launchd plist for Python API server
5. Run in shadow mode: contextgraph assembles context in parallel, logs comparison
6. Evaluate for 1-2 weeks before flipping the contextEngine slot

**Rollback:** unregister plugin, stop API server. Default linear window resumes.

### Phase 4: Promotion & Integration (Week 4+)
**Only after shadow data validates both systems.**

- Flip contextEngine slot to contextgraph (Garrett approval)
- Verify MD Graph index improves memory_search relevance (shadow metrics)
- Consider: feed contextgraph tag data into MD Graph index (cross-layer enrichment)
- Consider: contextgraph quality metrics (density, reframing rate) as memory-core ranking signal

---

## Promotion Criteria — Updated

### memory-core + MD Graph (Layer 3)

| Gate | Criteria | Threshold |
|------|----------|-----------|
| Stability | `build_adjacency.py` succeeds 14 consecutive days | Pass/fail |
| Stability | Node count within ±5 of workspace file count | Pass/fail |
| Quality | Shadow comparison: graph-enhanced results rated better in ≥40% of queries | ≥40% |
| Quality | No misleading high-confidence results in shadow log | 0 incidents |
| Approval | Garrett explicit approval to keep MD Graph in index path | Required |

### contextEngine (Layer 1)

| Gate | Criteria | Threshold |
|------|----------|-----------|
| Stability | Python API server uptime >99% over 7 days | >99% |
| Stability | TS plugin wrapper handles all message types (text, tool calls, images) | Pass/fail |
| Quality | Topic recall: contextgraph preserves relevant context lost by linear window | Measurable improvement |
| Quality | No context corruption (wrong messages, duplicates, ordering errors) | 0 incidents |
| Approval | Garrett explicit approval to flip contextEngine slot | Required |

---

## What Does NOT Change

- `memory-graph/` as the isolation boundary — all new files inside, nothing outside modified
- Phase 0 backup before any production changes
- Non-destructive parallel approach — both old and new systems run simultaneously
- Tag hierarchy and relevance scoring design from V1
- Flat files (MEMORY.md, daily logs) remain the source of truth until promotion
- Rollback is always `rm -rf` + config revert — under 10 seconds

---

## Scale Analysis

| Metric | Current | At 500 files | At 5,000 files |
|--------|---------|-------------|----------------|
| memory-core index size | ~50 files | ~500 files | ~5,000 files |
| MD Graph `adjacency.json` | ~20KB est. | ~150KB | ~1.5MB |
| Graph rebuild time | <2s | <10s | <60s |
| `memory_search` latency | ~200ms (est.) | ~500ms | ~2s (may need pagination) |
| contextgraph assembly | N/A | ~50ms (Rich's benchmarks) | ~200ms |

The bottleneck at scale is embedding search (Layer 3), not tag lookup (Layer 2) or context assembly (Layer 1). If memory-core becomes slow at 5,000 files, the MD Graph tag index can serve as a pre-filter — only embed-search files matching relevant tags. (That's a V3 optimization.)

---

## Out of Scope

- GP tagger vocabulary expansion (blocked on contextgraph clone — Phase 3 prerequisite)
- PBAR output harvesting into contextgraph (Phase 3+ work)
- Embedding-based tag matching / semantic tags (V3)
- Tag signing / multi-agent trust (security layer, separate proposal)
- Entity-centric memory / opinion tracking (V3+)
- Cross-session memory consolidation (V3+)

---

## References

- `projects/memory/MEMORY-SYSTEM-V2-v1-2026-03-15.md` — V1 architecture (Mei). Superseded by this doc.
- `projects/memory/contextgraph-integration-spec-v1-2026-03-16.md` — Integration research (Mei). Source for corrections.
- `projects/memory/MEMORY-PROJECT.md` — Original two-layer design (Vera+Mei, 2026-03-14).
- Rich DeVaul, `PLAN_B_NATIVE_PLUGIN.md` — contextEngine plugin spec (2026-03-12).
- `~/.tag-context/store.db` — Live CG SQLite (70 messages, 15 tags).
- OpenClaw plugin SDK — `plugins.slots.contextEngine` and `plugins.slots.memory` interfaces.
