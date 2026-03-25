---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in knowledge systems, inference optimization, and distributed AI architecture.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Vera** — Freelance cryptographer, Tallinn.*
*Coordinated by **Agent: Gaho** — OpenClaw primary assistant.*

*Human in the Loop: [REDACTED]*

---

# OpenClaw Memory System — Full Architecture
## ContextGraph + MemoryGraph Canonical Reference
*v1-2026-03-22*

> This document supersedes all previous memory architecture docs. It is the single reference for Rich, GladOS, Garrett, and all agents.

---

## BLUF

OpenClaw's memory has two layers: **ContextGraph** (conversational context — exists, works, needs plumbing) and **MemoryGraph** (persistent knowledge — new, separate, built on top). They share no schema. They serve different purposes. They query through a unified API.

ContextGraph stores 2,885 messages across 234 sessions with 157 tags. Its assembler (3-layer budget: sticky 30% / recency 25% / topic 45% with IDF filtering) delivers 14.6 additional topically-relevant messages per query in 294 fewer tokens than sliding windows. **Don't redesign it.**

What's broken: (1) sessions start with 24h-stale context because the bootstrap hook was never wired (~50 lines of TypeScript), (2) there's no knowledge layer — "how do I use the 3D printer?" retrieves random daily log fragments instead of consolidated knowledge, (3) permissions are enforced by LLM convention, not code.

The fix is phased: wire the bootstrap hook + real-time ingest first (~250 lines), build MemoryGraph second (separate SQLite DB, ~1,200 lines), add permissions and HMS integration third. Total estimated build: ~8 agent sessions, ~400K tokens, ~2 hours compute + 45 min Garrett review.

---

## Table of Contents

1. [Part 1: ContextGraph (Conversational Context)](#part-1-contextgraph-conversational-context)
2. [Part 2: MemoryGraph (Persistent Knowledge)](#part-2-memorygraph-persistent-knowledge)
3. [Part 3: HMS Integration](#part-3-hms-integration)
4. [Part 4: Permission Model](#part-4-permission-model)
5. [Part 5: Distributed/Mesh (Future)](#part-5-distributedmesh-future)
6. [Part 6: Scaling](#part-6-scaling)
7. [Part 7: Implementation Plan](#part-7-implementation-plan)

---

## Part 1: ContextGraph (Conversational Context)

### What It Is

A tag-indexed message store with multi-layer context assembly. Every message/response pair is tagged with contextual labels. Context assembly pulls from three layers packed to a token budget. It runs as a Python API server (`localhost:8300`) backed by SQLite (`~/.tag-context/store.db`), with an OpenClaw plugin (`plugin/index.ts`) providing runtime toggle and comparison logging.

### What Stays (Preserve These — PBAR Score: 30/40)

**The Assembler** (`assembler.py`, 156 lines) — 3-layer budget strategy:

```
Sticky layer  (30% budget) → Pinned messages, tool chains
Recency layer (25% budget) → Most recent messages regardless of topic
Topic layer   (45% budget) → Tag-retrieved messages, IDF-filtered, deduped
```

The IDF filtering (skip tags in >30% of corpus) prevents common tags from blowing the budget. The "always include first recency message" rule (lines 101-107) prevents empty recency layers on large turns. The fallback (take bottom-half frequency tags if all high-frequency) handles small corpus gracefully. **Validated across 812 interactions: 14.6 topic-retrieved messages per query, 294 fewer tokens than linear windows, 1.5% reframing rate (target <5%).** Carry forward as-is.

**The Store** (`store.py`, 268 lines) — simple, correct, thread-safe:

```sql
CREATE TABLE IF NOT EXISTS messages (
    id              TEXT PRIMARY KEY,
    session_id      TEXT NOT NULL,
    user_id         TEXT NOT NULL,
    timestamp       REAL NOT NULL,
    user_text       TEXT NOT NULL,
    assistant_text  TEXT NOT NULL,
    token_count     INTEGER NOT NULL DEFAULT 0,
    external_id     TEXT              -- OpenClaw message ID for dedup
);
CREATE INDEX IF NOT EXISTS idx_messages_timestamp ON messages(timestamp DESC);

CREATE TABLE IF NOT EXISTS tags (
    message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    tag        TEXT NOT NULL,
    PRIMARY KEY (message_id, tag)
);
CREATE INDEX IF NOT EXISTS idx_tags_tag ON tags(tag);
```

Thread-local SQLite connections (`threading.local()`), WAL mode, bulk tag fetching (`_fetch_tags_bulk`) to avoid N+1 queries, `external_id` for OpenClaw message deduplication. Production stats: 2,885 messages, 157 unique tags, store.db ~116 MB. Query latency for `get_by_tag(tag, limit=20)` is sub-millisecond.

**The Tagger** (`tagger.py`, 41 CORE_TAGS) — rule-based with entity matching and text pattern detection. The ensemble (`ensemble.py`) combines multiple taggers with confidence weighting. The GP tagger (`gp_tagger.py`) adds evolved rules. Deterministic, debuggable, fast — no LLM calls in the tagging path. Tags are added incrementally via idempotent `add_tags()`.

**The Quality System** (`quality.py`) — two proxy signals for tagger fitness: context density (fraction of assembled context from tag retrieval) and reframing frequency (how often users fight to re-establish context). This is the feedback loop that makes the tagger improvable over time.

**The Plugin** (`plugin/index.ts`) — toggle-based safety via `graph-mode.json`. When off, transparent pass-through. When on, routes through Python API. Fallback always available.

**The Nightly Pipeline** — 2 AM cron: `memory_harvester.py` → replay → Gemma retag → `update_memory_dynamic.py`. Reliable, idempotent. **Keep as consistency check even after real-time ingest ships.**

### What Changes

#### 1. Real-Time Ingest (Every Turn, Not Nightly)

Currently, new information enters ContextGraph only via the 2 AM nightly cron. This means every session between 3 PM and 2 AM the next day operates on stale context. **This is the #1 problem** (PBAR Generation 5, Branch D score: 32/40).

**Fix**: Write to `store.db` on every message turn. The `live_ingest.py` script exists. The plugin calls the Python API's `/ingest` endpoint after each turn:

```python
# api/server.py — add endpoint
@app.post("/ingest")
async def ingest(request: IngestRequest):
    """Ingest a message/response pair in real-time."""
    features = extract_features(request.user_text, request.assistant_text)
    tags = assign_tags(features, request.user_text, request.assistant_text)
    msg = Message.new(
        session_id=request.session_id,
        user_id=request.user_id or "garrett",
        timestamp=time.time(),
        user_text=request.user_text,
        assistant_text=request.assistant_text,
        tags=tags,
        external_id=request.external_id,
    )
    store.add_message(msg)
    return {"id": msg.id, "tags": tags}
```

**Impact**: Sessions within the same day see each other's context immediately. The nightly cron remains as a consistency check and retag pass.

#### 2. Real-Time Summarization

After every N turns (configurable, default 10), summarize the conversation segment using `gpt-oss:20b` via Ollama on Framework1 (`http://<FRAMEWORK1_TAILSCALE>:11434/api/generate`). Store the summary as a **summary node** — a special message with `session_id` = original session and `external_id` = `summary:{session_id}:{segment}`.

```python
# Summary node schema addition — uses existing messages table
# Summaries are just messages with a convention:
#   user_text = "[SUMMARY] Session {session_id}, turns {start}-{end}"
#   assistant_text = <the summary text>
#   tags = union of all tags from summarized turns + "summary"
#   external_id = "summary:{session_id}:{segment_number}"
```

No schema change needed. Summaries are messages that the assembler can retrieve like any other. The `summary` tag lets the assembler prioritize them — a summary of 10 turns is more token-efficient than retrieving all 10.

**Summarization trigger**: After `/ingest` writes the Nth message in a session, queue a summarization job:

```python
async def maybe_summarize(session_id: str, turn_count: int):
    if turn_count % SUMMARIZE_EVERY != 0:
        return
    recent = store.get_recent_by_session(SUMMARIZE_EVERY, session_id)
    prompt = build_summary_prompt(recent)
    summary = await ollama_generate(
        model="gpt-oss:20b",
        prompt=prompt,
        endpoint="http://<FRAMEWORK1_TAILSCALE>:11434/api/generate"
    )
    # Store as summary node
    all_tags = set()
    for msg in recent:
        all_tags.update(msg.tags)
    all_tags.add("summary")
    store.add_message(Message.new(
        session_id=session_id,
        user_id="system",
        timestamp=time.time(),
        user_text=f"[SUMMARY] Session {session_id}, turns {turn_count - SUMMARIZE_EVERY + 1}-{turn_count}",
        assistant_text=summary,
        tags=list(all_tags),
        external_id=f"summary:{session_id}:{turn_count // SUMMARIZE_EVERY}",
    ))
```

**Cost**: gpt-oss:20b is free (local). Latency ~5-10s per summary. Runs async — doesn't block the conversation.

#### 3. Bootstrap Hook

The single highest-value change. `assemble_for_session(query)` called at session start. **The Python API endpoint exists** (`context_injector.py`). What's missing is ~50 lines of TypeScript in the OpenClaw plugin's bootstrap path.

**Python side** (add to existing API server at `localhost:8300`):

```python
@app.post("/bootstrap")
async def bootstrap(request: BootstrapRequest):
    """Assemble context for session start. Called by OpenClaw plugin."""
    result = assemble_for_session(
        query=request.first_message,
        token_budget=request.budget or 3000
    )
    return {
        "context": result["context_block"],
        "tokens": result["tokens"],
        "sources": result["message_count"],
        "tags": result["tags"],
    }
```

**TypeScript side** (in plugin's bootstrap hook):

```typescript
async bootstrap(messages: AgentMessage[]): Promise<BootstrapResult> {
    if (!readGraphMode()) return { context: '' };
    const firstMsg = messages[0]?.content || '';
    try {
        const resp = await fetch('http://localhost:8300/bootstrap', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ first_message: firstMsg, budget: 3000 }),
        });
        const data = await resp.json();
        return { context: data?.context || '' };
    } catch {
        return { context: '' }; // Graceful fallback
    }
}
```

**Question for Rich**: Where in the OpenClaw session lifecycle should this be called? The Python HTTP endpoint is ready. We need the TypeScript hook location.

### ContextGraph API Summary

| Endpoint | Method | Purpose |
|----------|--------|---------|
| `/health` | GET | Service up? Message count, engine name |
| `/quality` | GET | Retrieval health: zero_return_rate, tag_entropy, alerts |
| `/assemble` | POST | Assemble context for a query (existing) |
| `/bootstrap` | POST | **NEW** — Session-start context assembly |
| `/ingest` | POST | **NEW** — Real-time message ingest |
| `/compare` | POST | Comparison logging (graph vs. linear) |
| `/comparison-log` | GET | Retrieve comparison log |

### What ContextGraph Is NOT

Let's be precise (from the honest assessment in `current-architecture-limitations-v1`):

| Claim | Reality |
|---|---|
| "Tag-based DAG" | Flat table + tag index. No edges, no traversal. |
| "Semantic retrieval" | Keyword/tag match only. No embeddings in the hot path. |
| "Context graph" | Assembly policy with recency+topic layers. The policy is good. |

The "DAG" is `SELECT * FROM messages WHERE tag IN (?)` with a smart budget allocation on top. The **assembly policy** (recency + topic + IDF filtering + deduplication) is the valuable piece. It could run on any store. That's fine — it works. Don't over-scope it.

---

## Part 2: MemoryGraph (Persistent Knowledge)

### What It Is

A **separate** graph of durable knowledge extracted from conversations. Not raw conversations — distilled, typed, persistent facts.

### Why Separate from ContextGraph

Conversations are noisy and temporal. Knowledge is distilled and persistent. "How to use the Bambu P1S" is knowledge, not a conversation. Mixing them in one store means:

- "How do I use the 3D printer?" retrieves random daily log mentions of the printer (ContextGraph behavior today) instead of consolidated printer knowledge
- Financial decisions are mixed with casual chat
- State facts (location, health) live alongside message fragments

MemoryGraph stores **what we know**. ContextGraph stores **what was said**. They're queried together at session start but live in separate databases.

### The Printer Example (Why This Matters)

**Today** (ContextGraph only):
```
Query: "how do I use the 3D printer?"
Tags inferred: [hardware, local-compute]  (no "printer" tag exists)
Topic layer: retrieves messages tagged [hardware] — random mentions of
  Framework1 GPU, Mac Mini specs, and one mention of "P1S nozzle clog"
Result: Irrelevant context. User has to re-explain the printer setup.
```

**With MemoryGraph**:
```
Query: "how do I use the 3D printer?"
MemoryGraph lookup: skill node "bambu-p1s-printer"
  → IP: <REDACTED>, Serial: <REDACTED>, Access Code: <REDACTED>
  → Nozzle: 0.4mm, Build plate: 256×256×256mm, AMS: yes
  → Protocol: MQTT over TLS (port 8883, user "bblp")
  → Slicer: OrcaSlicer CLI
  → Camera: bambulabs_api (Python 3.12)
  → derived-from: 3 conversation sessions, TOOLS.md entry
Result: Consolidated, actionable knowledge. No re-explanation needed.
```

### Node Types

| Type | Purpose | Example |
|------|---------|---------|
| `skill` | Reusable procedural knowledge | "How to use the Bambu P1S", "Morning brief generation" |
| `decision` | A choice that was made with rationale | "Chose SQLite over Postgres for memory store" |
| `contact` | Person or entity with relationship context | "Eric — friend, trading partner" |
| `state` | HMS state facts with TTLs (from GhostEngine) | "human.location_city = Long Beach" |
| `artifact` | Pointer to a file, document, or code | "projects/memory-dag/ARCHITECTURE-v1.md" |
| `identity` | Agent or human identity context | "Agent: Vera — cryptographer, Tallinn" |

### Edge Types (4 for v1 — Only Mechanically Determinable)

The PBAR analysis (Gen 5, Branch C score: 34/40) found that 11 edge types is over-scoped. Determining `causal` vs. `topical` requires semantic understanding no rule-based tagger can provide. Start with 4:

| Edge Type | Meaning | How Determined |
|-----------|---------|----------------|
| `temporal` | A happened before B in the same session | Mechanical — session-order based |
| `derived-from` | B was extracted/distilled from A | Mechanical — harvester creates this |
| `supersedes` | A replaces B (for state facts, updated knowledge) | Mechanical — same `field` or `external_id` |
| `tagged-with` | Node carries this tag | Mechanical — from tagger output |

Add `causal`, `topical`, `references` when there's an LLM-in-the-loop that can infer them. Don't pretend rules can determine causality.

### Schema (Separate SQLite DB: `~/.openclaw/data/memorygraph.db`)

```sql
-- ============================================================
-- MEMORYGRAPH SCHEMA — Persistent Knowledge Store
-- Separate from ContextGraph's ~/.tag-context/store.db
-- ============================================================

CREATE TABLE IF NOT EXISTS nodes (
    id              TEXT PRIMARY KEY,           -- UUIDv7 (time-sortable)
    type            TEXT NOT NULL,              -- 'skill', 'decision', 'contact', 'state', 'artifact', 'identity'
    content         TEXT NOT NULL,              -- Primary content (text or JSON)
    content_type    TEXT NOT NULL DEFAULT 'text/plain',
    summary         TEXT,                       -- One-line summary for display/search
    
    -- Temporal
    created_at      REAL NOT NULL,
    updated_at      REAL NOT NULL,
    expires_at      REAL,                       -- TTL expiry (NULL = never)
    
    -- Source
    source_agent    TEXT,                       -- Agent that created it (NULL = human)
    source_session  TEXT,                       -- Session ID where extracted
    external_id     TEXT UNIQUE,                -- Dedup key (e.g., "skill:bambu-p1s", "hms:human.location_city")
    
    -- Embedding
    embedding       BLOB,                       -- 768-dim float32 vector (nomic-embed-text)
    embedding_model TEXT,                       -- 'nomic-embed-text-v1.5'
    
    -- Permissions (see Part 4)
    owner           TEXT NOT NULL DEFAULT 'garrett',
    acl             TEXT NOT NULL DEFAULT 'private'
);

CREATE INDEX IF NOT EXISTS idx_nodes_type ON nodes(type);
CREATE INDEX IF NOT EXISTS idx_nodes_type_created ON nodes(type, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_nodes_external ON nodes(external_id) WHERE external_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_nodes_expires ON nodes(expires_at) WHERE expires_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_nodes_updated ON nodes(updated_at DESC);

CREATE TABLE IF NOT EXISTS edges (
    id          TEXT PRIMARY KEY,
    from_node   TEXT NOT NULL REFERENCES nodes(id),
    to_node     TEXT NOT NULL REFERENCES nodes(id),
    type        TEXT NOT NULL,                 -- 'temporal', 'derived-from', 'supersedes', 'tagged-with'
    weight      REAL NOT NULL DEFAULT 1.0,
    metadata    TEXT,                          -- JSON (tag name, confidence, etc.)
    created_at  REAL NOT NULL,
    UNIQUE(from_node, to_node, type)
);

CREATE INDEX IF NOT EXISTS idx_edges_from ON edges(from_node);
CREATE INDEX IF NOT EXISTS idx_edges_to ON edges(to_node);
CREATE INDEX IF NOT EXISTS idx_edges_type ON edges(type);
CREATE INDEX IF NOT EXISTS idx_edges_from_type ON edges(from_node, type);

-- Denormalized tag index for hot-path tag retrieval
-- (Same pattern as ContextGraph's tags table — proven fast)
CREATE TABLE IF NOT EXISTS tag_index (
    node_id     TEXT NOT NULL REFERENCES nodes(id),
    tag         TEXT NOT NULL,
    confidence  REAL NOT NULL DEFAULT 1.0,
    PRIMARY KEY (node_id, tag)
);
CREATE INDEX IF NOT EXISTS idx_tag_index_tag ON tag_index(tag);

-- Schema versioning
CREATE TABLE IF NOT EXISTS schema_version (
    version     INTEGER PRIMARY KEY,
    applied_at  REAL NOT NULL DEFAULT (unixepoch())
);

-- Access audit log
CREATE TABLE IF NOT EXISTS access_log (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    ts                  REAL NOT NULL DEFAULT (unixepoch()),
    caller              TEXT NOT NULL,
    query_text          TEXT,
    results_returned    INTEGER NOT NULL,
    results_denied      INTEGER NOT NULL,
    denied_scopes       TEXT              -- JSON array
);
```

### Knowledge Extraction Pipeline

How conversations become knowledge nodes:

```
Conversation happens (ContextGraph stores messages)
    │
    ├── [Real-time] After every N turns, summarize via gpt-oss:20b
    │     → Summary stored as ContextGraph message (not MemoryGraph)
    │
    ├── [Nightly] Harvester reviews day's conversations
    │     │
    │     ├── Identify durable knowledge:
    │     │   - Tool/skill instructions (how-to, config, setup)
    │     │   - Decisions with rationale
    │     │   - New contacts or relationship updates
    │     │   - Project status changes
    │     │
    │     ├── Extract → create MemoryGraph node
    │     │   type: skill|decision|contact|artifact
    │     │   content: distilled knowledge (not raw conversation)
    │     │   summary: one-line description
    │     │   tags: from tagger + inferred
    │     │
    │     └── Create edges:
    │         derived-from → source ContextGraph message IDs
    │         supersedes → previous version of same knowledge (if exists)
    │         tagged-with → tags
    │
    └── [On-demand] Explicit extraction:
          User says "remember this" or agent creates a skill doc
          → Direct write to MemoryGraph with human confirmation
```

**Extraction trigger**: Nightly harvester (2 AM cron, alongside existing ContextGraph harvester). The harvester calls gpt-oss:20b on Framework1 to identify extractable knowledge from the day's conversations:

```python
EXTRACTION_PROMPT = """Review these conversation segments. Identify any durable knowledge worth preserving:
- Tool/skill instructions (how to use something, configs, setup steps)
- Decisions made (what was chosen, why, what was rejected)
- New contacts or relationship facts
- Project status updates

For each piece of knowledge, output JSON:
{"type": "skill|decision|contact|artifact", "summary": "one-line", "content": "distilled knowledge", "tags": ["tag1", "tag2"]}

If nothing is worth extracting, output: {"extract": false}

Conversations:
{conversation_segments}"""
```

**What's durable vs. ephemeral**: The model decides, but with guardrails:
- **Durable**: Config values, IP addresses, access codes, API endpoints, tool usage patterns, decisions with rationale, contact info
- **Ephemeral**: Greetings, small talk, debugging steps that resolved, status checks with no new info
- **Edge case**: The model errs on the side of NOT extracting. Better to miss a knowledge node than to pollute MemoryGraph with noise. The source conversations remain in ContextGraph forever.

### Query API

MemoryGraph and ContextGraph are queried through a **unified query endpoint** that hits both stores:

```python
@app.post("/query")
async def unified_query(request: QueryRequest):
    """Query both ContextGraph and MemoryGraph, merge results."""
    
    results = []
    
    # 1. MemoryGraph: search knowledge nodes
    if request.include_knowledge != False:
        mg_results = memorygraph.search(
            text=request.text,
            tags=request.tags,
            node_types=request.node_types,  # e.g., ['skill', 'decision']
            limit=request.mg_limit or 10,
            caller=request.caller or 'garrett',
        )
        results.extend(mg_results)
    
    # 2. ContextGraph: assemble conversational context
    if request.include_conversations != False:
        cg_result = assembler.assemble(
            incoming_text=request.text,
            inferred_tags=request.tags or infer_tags(request.text),
            pinned_message_ids=request.pinned_ids,
        )
        results.extend(format_cg_results(cg_result))
    
    # 3. Merge, deduplicate, pack to budget
    merged = merge_and_rank(results, budget=request.budget or 3000)
    
    return {
        "context": format_context_block(merged),
        "tokens": merged.total_tokens,
        "knowledge_nodes": merged.knowledge_count,
        "conversation_messages": merged.message_count,
        "tags": merged.tags_used,
    }
```

**MemoryGraph search internals**:

```python
class MemoryGraphStore:
    def search(self, text=None, tags=None, node_types=None, 
               limit=10, caller='garrett'):
        """Search MemoryGraph nodes by text, tags, and/or type."""
        conn = self._conn()
        candidates = []
        
        # Tag-based retrieval (fast path via tag_index)
        if tags:
            for tag in tags:
                rows = conn.execute(
                    """SELECT n.* FROM nodes n
                       INNER JOIN tag_index t ON n.id = t.node_id
                       WHERE t.tag = ? AND n.expires_at IS NULL OR n.expires_at > ?
                       ORDER BY n.updated_at DESC LIMIT ?""",
                    (tag, time.time(), limit)
                ).fetchall()
                candidates.extend(rows)
        
        # Semantic search (if text provided and embeddings exist)
        if text:
            query_embedding = compute_embedding(text)
            # Pre-filter by type, then brute-force cosine on survivors
            type_filter = f"AND type IN ({','.join('?' * len(node_types))})" if node_types else ""
            rows = conn.execute(
                f"SELECT * FROM nodes WHERE embedding IS NOT NULL {type_filter}",
                node_types or []
            ).fetchall()
            scored = [(row, cosine_similarity(query_embedding, row['embedding'])) for row in rows]
            scored.sort(key=lambda x: x[1], reverse=True)
            candidates.extend([r for r, s in scored[:limit] if s > 0.5])
        
        # Deduplicate, apply ACL filter, return
        seen = set()
        results = []
        for row in candidates:
            if row['id'] in seen:
                continue
            if not self._check_acl(row, caller):
                continue
            seen.add(row['id'])
            results.append(row)
        
        return results[:limit]
```

---

## Part 3: HMS Integration

### How HMS Folds Into MemoryGraph

HMS v2 (`ARCHITECTURE-v2-2026-03-20.md`) defines a unified daemon (殻 — The Shell) with GhostEngine (human state) and ShellEngine (machine state). HMS state facts become `state` nodes in MemoryGraph.

### State Nodes

HMS's `state_facts` table maps directly to MemoryGraph nodes:

```python
# HMS state fact → MemoryGraph state node
def hms_fact_to_node(fact: StateFact) -> Node:
    return Node(
        type='state',
        content=json.dumps({
            'field': fact.field,
            'value': fact.value,
            'confidence': fact.confidence,
            'source': fact.source,
            'evidence': fact.evidence,
        }),
        content_type='application/json',
        summary=f"{fact.field} = {fact.value}",
        expires_at=fact.expires_at,
        external_id=f"hms:{fact.field}",
        acl='agent-readable',
    )
```

### Ghost (Human State) → State Nodes with TTLs

| HMS Field | MemoryGraph Node | TTL | Source |
|-----------|-----------------|-----|--------|
| `human.location_city` | `state` node, `external_id=hms:human.location_city` | 0 (home) / 7d (travel) | StateExtractor |
| `human.health` | `state` node | 1-3 days | StateExtractor |
| `human.energy` | `state` node | 12h-1d | Inferred from health |
| `human.schedule` | `state` node | 12h-3d | StateExtractor |
| `human.focus_area` | `state` node | 7d | StateExtractor |
| `human.environment` | `state` node | 12h | StateExtractor |

State nodes use `supersedes` edges: when `human.location_city` changes from "Long Beach" to "Tokyo", a new state node is created with a `supersedes` edge to the old one. The old node gets `expires_at = now`. This preserves history while keeping queries fast (just get the non-expired node for a given `external_id`).

### Shell (Machine State) → State Nodes from Health Probes

ShellEngine's 60-second health probes write machine state as `state` nodes:

| HMS Field | MemoryGraph Node | TTL | Source |
|-----------|-----------------|-----|--------|
| `machine.active_device` | `state` node | 0 | Probe |
| `machine.network_type` | `state` node | 0 | Probe |
| Framework1 status | `state` node | 0 | 60s probe |
| Loaded models | `state` node | 0 | 60s probe |

Machine state nodes have `ttl_seconds = 0` (managed by probe, not by expiry).

### Consumer API Pattern Preserved

The consumer API pattern from HMS v2 is preserved. `get_state("morning-brief")` queries MemoryGraph's state nodes:

```python
def get_morning_brief_context() -> dict:
    """Shape morning brief context from MemoryGraph state nodes."""
    mg = MemoryGraphStore()
    
    location = mg.get_state_value('human.location_city')     # → "Long Beach"
    health = mg.get_state_value('human.health')               # → "nominal"
    schedule = mg.get_state_value('human.schedule')            # → "open"
    focus = mg.get_state_value('human.focus_area')             # → None
    framework1 = mg.get_state_value('machine.framework1.status')  # → "healthy"
    
    # Same shaping logic as HMS v2 §4
    is_traveling = location != "Long Beach"
    brief_depth = "compact" if health in ("sick", "jet-lagged") else "full"
    
    return {
        "location": location,
        "is_traveling": is_traveling,
        "brief_depth": brief_depth,
        "health": health,
        "schedule": schedule,
        "focus_area": focus,
        "framework1_up": framework1 == "healthy",
        # ... same shape as HMS v2
    }

# Helper — direct state value lookup
def get_state_value(self, field: str) -> Optional[Any]:
    """Get current value for an HMS state field."""
    row = self._conn().execute(
        """SELECT content FROM nodes 
           WHERE type = 'state' AND external_id = ?
             AND (expires_at IS NULL OR expires_at > ?)
           ORDER BY updated_at DESC LIMIT 1""",
        (f"hms:{field}", time.time())
    ).fetchone()
    if row:
        data = json.loads(row['content'])
        return data.get('value')
    return None
```

The socket API at `~/.openclaw/data/hms.sock` continues to work — it calls MemoryGraph instead of the old `state_facts` table. Callers don't know the storage changed.

### What Stays in HMS's Own DB

The ShellEngine tables (dispatches, cloud_exits, node_health, model_issues) stay in `hms.db`. These are operational telemetry, not knowledge. They don't belong in MemoryGraph.

Only `state_facts` migrates to MemoryGraph. The consumer_cache can stay in HMS (it's a performance cache, not persistent state).

---

## Part 4: Permission Model

### The Problem

AGENTS.md says "Sub-agents are READ-ONLY on memory files." Nothing enforces this. Any sub-agent can `sqlite3 store.db "SELECT * FROM messages"` and read financial data, health signals, portfolio positions. (PBAR Generation 5, Branch C score: 34/40 — highest scoring branch.)

### Day 1: Personal Deployment (Garrett + His Agents)

#### Principals

| Principal | Role | Access Scope |
|-----------|------|-------------|
| Garrett | `owner` | Everything. Full read/write. |
| Gaho (main session) | `main-agent` | All private + agent-readable. Write via sanitizer. |
| Vera, Mei, GARRO (sub-agents) | `sub-agent` | Read-only, scope-limited. No finance/health unless granted. |
| PBAR loop agents | `ephemeral` | Read-only, research tags only. No personal data. |

#### Per-Node ACLs

| ACL Value | Who Can Read | Who Can Write |
|-----------|-------------|---------------|
| `private` | Garrett + main agent | Garrett only |
| `agent-readable` | Garrett + all his agents | Main agent only |
| `shared:<person>` | Garrett + named person | Garrett only |
| `public` | Anyone | Garrett only |

#### Tag-Based Scope Rules

Rather than per-node ACLs on thousands of messages, use **tag-based scope groups**:

| Scope Group | Tags | Default Access |
|-------------|------|---------------|
| `scope:personal` | `health-signal`, `personal`, `identity` | Owner + main agent only |
| `scope:financial` | `trading`, `options`, `maxrisk`, `spreads`, `finance` | Owner + main agent only |
| `scope:infrastructure` | `hardware`, `framework1`, `local-compute`, `ollama`, `litellm` | Owner + main agent + sysadmin |
| `scope:research` | `ai`, `llm`, `research`, `context-management`, `memory-system` | All agents (read-only) |
| `scope:project` | `voice-pwa`, `shopping-list`, `openclaw`, `yapCAD`, `contextgraph` | All agents (read-only) |

#### Capability Tokens

Agents present a scoped, time-limited token to the API. No token → no data.

```python
@dataclass
class CapabilityToken:
    token_id: str                    # UUIDv4
    caller: str                      # 'garrett', 'gaho', 'vera', 'mei'
    role: str                        # 'owner', 'main-agent', 'sub-agent'
    issued_at: float
    expires_at: float                # Default: 1 hour
    allowed_scopes: list[str]        # ['research', 'project', 'infrastructure']
    denied_scopes: list[str]         # ['personal', 'financial'] — always wins
    max_results: int                 # Query result cap
    session_id: str                  # OpenClaw session that requested the token
    purpose: str                     # "PBAR research loop", "morning brief", etc.
```

**Token issuance**:

```python
ROLE_DEFAULTS = {
    'owner':      {'allowed': ['*'], 'denied': [],                        'max': 1000},
    'main-agent': {'allowed': ['*'], 'denied': [],                        'max': 500},
    'sub-agent':  {'allowed': ['research', 'project'], 'denied': ['personal', 'financial'], 'max': 100},
    'ephemeral':  {'allowed': ['research'],            'denied': ['personal', 'financial', 'infrastructure'], 'max': 50},
}
```

**Query-time enforcement**:

```python
def filter_by_capability(nodes: list, token: CapabilityToken) -> list:
    if token.expires_at < time.time():
        raise PermissionError(f"Token {token.token_id} expired")
    result = []
    for node in nodes:
        node_scopes = classify_scopes(node.tags)
        if any(s in token.denied_scopes for s in node_scopes):
            continue
        if '*' not in token.allowed_scopes:
            if not any(s in token.allowed_scopes for s in node_scopes):
                continue
        result.append(node)
    return result[:token.max_results]
```

**Escalation**: Sub-agents cannot escalate to financial/personal data directly. They return to the orchestrator (main agent) and say "I need financial data for this task." The orchestrator queries with its own token and passes sanitized results down.

#### Audit Log

Every query logged: caller, query text, results returned, results denied, denied scopes. Stored in MemoryGraph's `access_log` table.

### Day 100: Team Deployment (12+ People)

Extend the ACL model with groups:

```sql
CREATE TABLE groups (
    id      TEXT PRIMARY KEY,
    name    TEXT NOT NULL UNIQUE,     -- 'engineering', 'leadership'
    owner   TEXT NOT NULL
);

CREATE TABLE group_members (
    group_id TEXT NOT NULL REFERENCES groups(id),
    member   TEXT NOT NULL,
    role     TEXT NOT NULL DEFAULT 'member',
    PRIMARY KEY (group_id, member)
);
```

ACL syntax extends: `group:engineering`, `team:dark-matter-lab`. Token issuance becomes group-aware — allowed scopes are the union of all group scope rules, denied scopes override.

**Offboarding**: Remove from groups → token issuance fails. Contributions preserved with `source_agent` attribution. Rotate group encryption keys if encryption is enabled.

---

## Part 5: Distributed/Mesh (Future)

> This section is the vision, not the build plan. Keep brief.

### HLC Sync

When multi-device sync ships (not before Phase 5), every MemoryGraph node and edge carries a Hybrid Logical Clock timestamp. HLC combines physical clock + logical counter for total ordering without coordination.

```python
@dataclass
class HLC:
    wall: int       # Physical time in milliseconds
    counter: int    # Logical counter for same-millisecond ordering
    node_id: str    # Device identifier for tiebreaking
```

**Conflict resolution**: State nodes → last-writer-wins by HLC. Knowledge nodes → last-writer-wins. Edges → additive (union merge). Tombstones propagate.

### NOSTR Transport

NOSTR `kind:30078` (parameterized replaceable events) for sync transport. Each MemoryGraph node → one NOSTR event. Each edge → one NOSTR event. Signed with Garrett's NOSTR keypair. Relays are local (strfry on Tailscale) — zero external propagation by default.

**Why NOSTR**: Self-describing signed events, replaceable events model state facts naturally, works over Tailscale, no central broker.

### Partial Replicas

| Device | What Syncs |
|--------|-----------|
| Mac Mini | Full replica (authoritative) |
| Framework1 | State + skills + active task messages |
| iPhone | State + skills + last 100 messages + knowledge |

### Skill Sharing via Subgraph Export

Export a skill subgraph (BFS from skill node, following `derived-from` and `tagged-with` edges, max depth 3). Filter out `private` nodes. Re-ACL as `shared:<person>`. Package as NOSTR event bundle. Transfer via DM or relay subscription.

---

## Part 6: Scaling

### Data from PBAR Scalability Analysis

| Scale | Status | DB Size | Notes |
|-------|--------|---------|-------|
| Single user, 5 years | ✅ Green | ~785 MB | SQLite trivial. Brute-force semantic search ~210ms. |
| Single user, 10 years | ✅ Green | ~1.57 GB | Semantic search ~420ms. Add pre-filter (see below). |
| Single user, 20 years | ⚠️ Yellow | ~3.14 GB | Needs ANN index (sqlite-vec). |
| Team of 12 | ✅ Works | Per-person SQLite | Group ACLs, hub NOSTR relay for shared index. |
| Team of 50+ | ⚠️ Relay → PostgreSQL | Shared index needs concurrent writes | Hub relay + pgvector for ANN search. |

### The One Optimization to Build Now

**Pre-filter before brute-force semantic search.** Most queries have type filters, time ranges, or tag constraints. Apply those first (SQL indexes — fast), then run cosine similarity only on survivors. If a tag filter reduces 200K nodes to 2K, brute-force on 2K is 3ms.

```python
def semantic_search(self, query_embedding, filters, top_k=50):
    candidates = self._filter_candidates(filters)  # type, time, tags — uses SQL indexes
    if len(candidates) < 5000:
        return self._brute_force_cosine(query_embedding, candidates, top_k)
    if self.ann_index:
        return self.ann_index.search(query_embedding, top_k, filter_ids=[c.id for c in candidates])
    sampled = random.sample(candidates, 5000)
    return self._brute_force_cosine(query_embedding, sampled, top_k)
```

This changes the scaling curve from "needs surgery at Year 7" to "works until Year 15+ with no changes." ~20 lines.

### Breaking Points and Migration Triggers

| Dimension | Holds | Bends | Breaks |
|-----------|-------|-------|--------|
| Storage | 10 years (1.57 GB) | 20 years (3.14 GB) | Never (SQLite limit is 281 TB) |
| Semantic search | 140K nodes (Yr 5) | 280K nodes (Yr 10) | 500K+ without ANN index |
| Tag cardinality | 350 tags (100K interactions) | 800+ tags | Cap at ~500, archive low-salience |
| Graph traversal | depth ≤ 6 | depth 8+ on hub nodes | Weight-pruned, never breaks |
| Sync (single user) | 5 devices | 10 devices | Never for personal use |
| Sync (team) | 12 people | 50 people | 100+ needs hub relay |
| SQLite | Personal DAG forever | Team relay up to ~20 | Team relay 50+ → PostgreSQL |

### Embedding Drift

When a better embedding model replaces nomic-embed-text: re-embed everything. At 50 embeddings/sec on local Ollama, 200K nodes = ~67 min. Run overnight. The `embedding_model` field tracks which model generated each embedding.

---

## Part 7: Implementation Plan

### Phasing Overview

```
Phase 1: Bootstrap Hook + Real-Time Ingest     ← Fix what's broken TODAY
Phase 2: MemoryGraph Core Schema + Extraction   ← Build the knowledge layer
Phase 3: Permission Layer                       ← Secure the data
Phase 4: HMS Integration                        ← Unify state into MemoryGraph
Phase 5: Embedding + Semantic Search            ← Upgrade retrieval quality
Phase 6: Distributed Sync (future)              ← Multi-device
```

---

### Phase 1: Bootstrap Hook + Real-Time Ingest

**Build**: TypeScript plugin hook calling `/bootstrap`, Python `/ingest` endpoint, real-time summarization trigger.

**Agent**: 1 Sonnet session (plugin TypeScript) + 1 Sonnet session (Python API endpoints)

**Estimate**: ~2 sessions, ~80K tokens, ~20 min compute + 15 min Rich review = **35 min total**

**Cost**: ~$0.24 input + $1.20 output = ~$1.44 (Sonnet)

**Dependencies**: None — can start now. Rich's input on bootstrap hook placement is nice-to-have, not blocking (we can use the HTTP proxy approach).

**Deliverables**:
- Modified `api/server.py` with `/bootstrap` and `/ingest` endpoints
- Modified `plugin/index.ts` with bootstrap hook calling `/bootstrap`
- `live_ingest.py` updated for real-time ingest path
- Summarization trigger in `/ingest` endpoint

**Rollback**: Revert plugin to previous version. Old nightly cron still runs. Zero data loss.

**Validation**: New session with `/graph on` gets query-aware context from first message within 30 seconds.

---

### Phase 2: MemoryGraph Core Schema + Extraction

**Build**: SQLite schema (`memorygraph.db`), `MemoryGraphStore` class, knowledge extraction pipeline, migration scripts for existing memory files.

**Agent**: 1 Sonnet session (schema + store) + 1 Sonnet session (extraction pipeline) + 1 local gpt-oss session (test extraction prompts)

**Estimate**: ~3 sessions, ~150K tokens, ~35 min compute + 15 min Garrett review = **50 min total**

**Cost**: ~$0.45 input + $2.25 output = ~$2.70 (Sonnet) + $0 (local)

**Dependencies**: Phase 1 (real-time ingest provides the data flow for extraction)

**Deliverables**:
- `projects/memory-dag/memorygraph_store.py` — SQLite schema + CRUD (~400 lines)
- `projects/memory-dag/knowledge_extractor.py` — extraction pipeline (~200 lines)
- `projects/memory-dag/scripts/migrate_memory_files.py` — migrate `memory/` → MemoryGraph (~150 lines)
- Unified `/query` endpoint on API server
- Test: "how do I use the printer?" returns skill node

**Rollback**: Delete `memorygraph.db`. ContextGraph continues to work alone.

---

### Phase 3: Permission Layer

**Build**: Capability tokens, token issuer, query-time ACL filter, audit logging.

**Agent**: 1 Sonnet session (permissions.py + integration)

**Estimate**: ~1 session, ~60K tokens, ~12 min compute + 15 min Garrett review = **27 min total**

**Cost**: ~$0.18 input + $0.90 output = ~$1.08 (Sonnet)

**Dependencies**: Phase 2 (MemoryGraph exists to apply permissions to)

**Deliverables**:
- `projects/memory-dag/permissions.py` — CapabilityToken, TokenIssuer, filter_by_capability (~200 lines)
- `access_log` table populated on every query
- Test: sub-agent token cannot see `finance` tagged nodes
- Test: main-agent token sees everything

**Rollback**: Remove permission checks from query pipeline. API works identically without them.

**Strategy**: Start in **logging-only mode** — log what WOULD be blocked, don't actually block. Switch to enforcing after 1 week of validation.

---

### Phase 4: HMS Integration

**Build**: State node migration from `hms.db`, consumer API wiring to MemoryGraph, ContextGraphWatcher thread.

**Agent**: 1 Sonnet session (migration + consumer API)

**Estimate**: ~1 session, ~60K tokens, ~12 min compute + 15 min Garrett review = **27 min total**

**Cost**: ~$0.18 input + $0.90 output = ~$1.08 (Sonnet)

**Dependencies**: Phase 2 (MemoryGraph schema exists)

**Deliverables**:
- `projects/memory-dag/scripts/migrate_hms.py` — migrate `state_facts` → MemoryGraph state nodes (~80 lines)
- Consumer context handlers (`get_morning_brief_context`, etc.) read from MemoryGraph
- `hms.sock` endpoints backed by MemoryGraph state nodes
- Existing ShellEngine tables stay in `hms.db` (operational telemetry, not knowledge)

**Rollback**: Point consumer handlers back to `hms.db` `state_facts` table. Symlink preserved for 30 days.

---

### Phase 5: Embedding + Semantic Search

**Build**: Embedding computation pipeline, pre-filter + brute-force search, optional sqlite-vec integration.

**Agent**: 1 Sonnet session (embedding pipeline + search)

**Estimate**: ~1 session, ~50K tokens, ~10 min compute + embedding backfill (~60 min on local Ollama) + 15 min Garrett review = **85 min total**

**Cost**: ~$0.15 input + $0.75 output = ~$0.90 (Sonnet) + $0 (local embedding)

**Dependencies**: Phase 2 (MemoryGraph nodes exist to embed)

**Deliverables**:
- Embedding computation on node creation (async, via Ollama `nomic-embed-text`)
- Backfill script for existing nodes (~3,000 nodes at 50/sec = ~60 seconds for ContextGraph, then MemoryGraph nodes)
- Pre-filter semantic search in query pipeline
- Test: "diesel prices" finds relevant knowledge even without exact tag match

**Rollback**: Set `embedding = NULL` on all nodes. Tag-based retrieval works without embeddings.

---

### Phase 6: Distributed Sync (Future — Not Scheduled)

**Build**: HLC module, NOSTR event serialization, strfry relay deployment, sync daemon.

**Estimate**: ~4 sessions, ~200K tokens, ~60 min compute + 30 min Garrett review = **90 min total**

**Cost**: ~$3 (Sonnet) or ~$15 (Opus for HLC correctness review)

**Dependencies**: Phase 3 (permissions needed before sync across devices)

**Trigger**: When a second device (Framework1 or iPhone) needs its own MemoryGraph replica. Not before.

**Deliverables**: HLC module, NOSTR sync daemon, partial replica filters, strfry deployment scripts.

---

### Total Build Estimate (Phases 1-5)

| Phase | Sessions | Tokens | Compute | Review | Wall Clock | Cost |
|-------|----------|--------|---------|--------|------------|------|
| 1: Bootstrap + Ingest | 2 | ~80K | 20 min | 15 min | 35 min | ~$1.44 |
| 2: MemoryGraph Core | 3 | ~150K | 35 min | 15 min | 50 min | ~$2.70 |
| 3: Permissions | 1 | ~60K | 12 min | 15 min | 27 min | ~$1.08 |
| 4: HMS Integration | 1 | ~60K | 12 min | 15 min | 27 min | ~$1.08 |
| 5: Embeddings | 1 | ~50K | 70 min | 15 min | 85 min | ~$0.90 |
| **Total** | **8** | **~400K** | **~149 min** | **75 min** | **~224 min** | **~$7.20** |

**Parallelism**: Phases 3 and 4 can run in parallel after Phase 2 completes. Phases 1 and 2 are sequential. With 2 parallel agents on Phases 3+4: total wall clock drops to ~197 min.

**All phases use Sonnet sub-agents.** No Opus needed — these are implementation tasks, not architecture decisions. (Architecture decisions are in this document.)

---

## File Layout

```
projects/memory-dag/
├── FULL-ARCHITECTURE-v1-2026-03-22.md      ← THIS DOCUMENT (canonical)
├── PBAR-architecture-comparison-v1-2026-03-22.md  ← PBAR scoring log
├── SCALABILITY-ANALYSIS-v1-2026-03-22.md   ← Scaling analysis
├── brief-for-rich-v1-2026-03-22.md         ← Summary for Rich
├── ARCHITECTURE-v1-2026-03-22.md           ← DAG long-term vision (superseded by this doc)
├── current-architecture-limitations-v1-2026-03-22.md  ← Honest assessment
│
├── memorygraph_store.py                     ← MemoryGraph SQLite schema + CRUD (Phase 2)
├── knowledge_extractor.py                   ← Knowledge extraction pipeline (Phase 2)
├── permissions.py                           ← Capability tokens + ACL enforcement (Phase 3)
│
├── scripts/
│   ├── migrate_memory_files.py              ← memory/ → MemoryGraph (Phase 2)
│   ├── migrate_hms.py                       ← state_facts → MemoryGraph (Phase 4)
│   └── backfill_embeddings.py               ← Compute embeddings for all nodes (Phase 5)
│
├── migrations/
│   ├── 001_initial_schema.sql               ← MemoryGraph schema
│   └── (numbered migrations as schema evolves)
│
└── tests/
    ├── test_memorygraph_store.py
    ├── test_knowledge_extractor.py
    └── test_permissions.py

projects/contextgraph-engine/                ← UNCHANGED (ContextGraph stays here)
├── store.py                                 ← Message store (no schema changes)
├── assembler.py                             ← Context assembly (no changes)
├── tagger.py                                ← Tag rules (add state signal tags)
├── api/server.py                            ← ADD /bootstrap, /ingest, /query endpoints
└── plugin/index.ts                          ← ADD bootstrap hook (~50 lines)

projects/hms/                                ← HMS daemon (ShellEngine stays)
├── hms.py                                   ← Unified daemon
└── hms.db                                   ← Operational telemetry (dispatches, health)

~/.openclaw/data/
├── memorygraph.db                           ← MemoryGraph SQLite (NEW)
├── hms.db                                   ← HMS operational data (stays)
└── hms.sock                                 ← HMS consumer API (reads from MemoryGraph)

~/.tag-context/
├── store.db                                 ← ContextGraph (UNCHANGED)
└── comparison-log.jsonl                     ← Comparison logging
```

---

## Open Questions for Rich

1. **Bootstrap hook placement** — Where in the OpenClaw session lifecycle should `assemble_for_session()` be called? The Python HTTP endpoint is ready at `localhost:8300/bootstrap`. We need the TypeScript hook location.

2. **Plugin vs. core memory provider** — Should context assembly be a plugin (current) or a core OpenClaw memory provider? Plugin is shippable now. Core provider avoids the HTTP hop.

3. **Permission integration** — Should capability tokens live in the MemoryGraph API layer or in OpenClaw's session/plugin boundary? The API layer is more granular (tag-scoped tokens). The plugin boundary is simpler (one check at session start).

---

## Design Decisions — Rationale

| Decision | Chosen | Alternative | Why |
|----------|--------|-------------|-----|
| Two DBs (ContextGraph + MemoryGraph) vs. one | **Two** | Unified memory-dag.db | Conversations are noisy/temporal, knowledge is distilled/persistent. Mixing them degrades both retrieval paths. ContextGraph schema is battle-tested — don't touch it. |
| Edge types: 4 vs. 11 | **4 for v1** | Full 11 | The other 7 require semantic inference rules can't provide. Add with LLM-in-the-loop. |
| Permission model: capability tokens vs. RBAC | **Capability tokens** | Role tables | More granular, auditable, time-limited. RBAC at team scale later. Aligned with industry direction (IBM, Auth0). |
| Sync protocol: NOSTR vs. file sync | **Defer** | Build now | One machine runs memory today. Build sync when there's a second device. |
| Embedding in ContextGraph hot path | **No (keep tags)** | Add embeddings | Tag retrieval is fast and proven. Embeddings go in MemoryGraph where knowledge nodes need semantic search. Don't mess with what works. |
| Summary storage | **ContextGraph messages with convention** | New table | No schema change needed. Summaries are messages the assembler can retrieve like any other. |

---

*Two systems. Separate concerns. Unified query.*

*ContextGraph knows what was said. MemoryGraph knows what we learned.*
*The assembler packs both into a token budget.*
*The permission layer ensures the right eyes see the right data.*

*梅 — resilience through winter. Build the plumbing before the cathedral.*
