---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in knowledge systems, inference optimization, and distributed AI architecture.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Vera** — Freelance cryptographer, Tallinn.*

*Human in the Loop: [REDACTED]*

---

# Unified Memory DAG — Architecture v1
*v1-2026-03-22*

## BLUF

Three systems — ContextGraph (tag-indexed conversation DAG), HMS (human-machine state layer), and the file-based memory system (daily logs + knowledge base) — are three views of one underlying structure: a **directed acyclic graph of memory**. This document specifies the unified Memory DAG that subsumes all three into a single queryable, distributable, permission-aware graph.

The DAG stores every memory unit — messages, state facts, knowledge, skills, identities, artifacts — as typed nodes with directional edges encoding temporal, topical, causal, and derivation relationships. It runs on SQLite (one file, one process), syncs across devices via a CRDT-over-NOSTR protocol, enforces per-node permissions for privacy and skill sharing, and replaces the broken session-start injection with a query-aware context assembly that works from the first message.

What carries forward: ContextGraph's tagger, assembler, and SQLite store (refactored schema). HMS's state fact model and consumer API. The nomic-embed-text embedding pipeline. What's new: unified node/edge schema, permission model, sync protocol, and a query API that combines semantic search, tag retrieval, temporal queries, state lookups, and graph traversal in a single interface.

This is buildable with Python + SQLite + existing infrastructure. No cloud dependencies. No new languages. No academic indulgences.

---

## 1. DAG Schema

### 1.1 Node Types

Every node in the DAG is a memory unit with a type, content, metadata, and permissions.

```sql
CREATE TABLE IF NOT EXISTS nodes (
    -- Identity
    id              TEXT PRIMARY KEY,           -- UUIDv7 (time-sortable)
    type            TEXT NOT NULL,              -- 'message', 'state', 'knowledge', 'skill', 'identity', 'artifact'
    
    -- Content
    content         TEXT NOT NULL,              -- Primary content (text, JSON, or pointer)
    content_type    TEXT NOT NULL DEFAULT 'text/plain',  -- MIME-ish: 'text/plain', 'application/json', 'ref/filepath'
    summary         TEXT,                       -- One-line summary for display and search
    
    -- Temporal
    created_at      REAL NOT NULL,             -- Unix timestamp (node creation)
    event_at        REAL,                      -- When the event happened (may differ from created_at)
    expires_at      REAL,                      -- TTL expiry (NULL = never)
    
    -- Source
    source_device   TEXT NOT NULL DEFAULT 'mac-mini',  -- Device that created this node
    source_agent    TEXT,                      -- Agent that created it (NULL = human)
    source_session  TEXT,                      -- Session ID (for message nodes)
    external_id     TEXT UNIQUE,               -- External system ID (OpenClaw message ID, file path, etc.)
    
    -- Embedding
    embedding       BLOB,                      -- 768-dim float32 vector (nomic-embed-text), NULL if not yet computed
    embedding_model TEXT,                      -- 'nomic-embed-text-v1.5' or NULL
    
    -- Permissions (see §5)
    owner           TEXT NOT NULL DEFAULT 'garrett',
    acl             TEXT NOT NULL DEFAULT 'private',   -- 'private', 'agent-readable', 'shared:eric', 'public'
    acl_inherit     BOOLEAN NOT NULL DEFAULT 1,        -- Inherit ACL from parent edges
    encrypted       BOOLEAN NOT NULL DEFAULT 0,        -- Content encrypted at rest
    
    -- Sync
    hlc             TEXT NOT NULL,             -- Hybrid Logical Clock timestamp for CRDT ordering
    origin_device   TEXT NOT NULL,             -- Device that first created this node (immutable)
    tombstone       BOOLEAN NOT NULL DEFAULT 0 -- Soft delete for CRDT convergence
);

-- Time-sorted access (primary query pattern)
CREATE INDEX IF NOT EXISTS idx_nodes_created ON nodes(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_nodes_type ON nodes(type);
CREATE INDEX IF NOT EXISTS idx_nodes_type_created ON nodes(type, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_nodes_expires ON nodes(expires_at) WHERE expires_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_nodes_external ON nodes(external_id) WHERE external_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_nodes_hlc ON nodes(hlc);
CREATE INDEX IF NOT EXISTS idx_nodes_device ON nodes(source_device);
```

### 1.2 Node Type Specifications

#### `message` — Conversation turns (from ContextGraph)

```json
{
  "type": "message",
  "content": "user said X / assistant said Y",
  "content_type": "text/plain",
  "source_session": "discord:[REDACTED]",
  "source_agent": "gaho"
}
```

Maps 1:1 from current ContextGraph `messages` table. `user_text` and `assistant_text` merge into `content` as a structured block (delimiter-separated or JSON). Token count stored as metadata on edges.

#### `state` — HMS state facts with TTLs

```json
{
  "type": "state",
  "content": "{\"field\": \"human.location_city\", \"value\": \"Tokyo\", \"confidence\": 0.85}",
  "content_type": "application/json",
  "expires_at": 1742868000.0,
  "source_agent": "hms"
}
```

Direct mapping from HMS `state_facts` table. The `field` is the primary key within the state namespace. Confidence, TTL, and evidence travel as JSON content. The consumer API (§4) shapes these into morning-brief, heartbeat, etc.

#### `knowledge` — Distilled facts from memory files

```json
{
  "type": "knowledge",
  "content": "MaxRisk project uses debit spreads on Tradier. Current equity: $3,884.55. Focus: 30-45 DTE.",
  "content_type": "text/plain",
  "summary": "MaxRisk project status and strategy",
  "external_id": "memory-file:memory/projects/maxrisk.md"
}
```

Replaces the current memory_harvester.py approach of stuffing file content into ContextGraph messages. Knowledge nodes are first-class: they have their own type, they can link to source artifacts, and they participate in the permission model.

#### `skill` — Skill context (reusable knowledge)

```json
{
  "type": "skill",
  "content": "{\"name\": \"morning-brief\", \"description\": \"Generate daily briefing\", \"skill_path\": \"skills/weather/SKILL.md\"}",
  "content_type": "application/json",
  "summary": "Morning brief skill — weather, calendar, portfolio, infrastructure status",
  "acl": "shared:eric"
}
```

A skill node is the root of a subgraph. Edges connect it to the knowledge nodes, message history, and config patterns that define how the skill works. Sharing a skill (§6) means exporting this subgraph with permission flags.

#### `identity` — Who someone is

```json
{
  "type": "identity",
  "content": "{\"name\": \"Eric\", \"relationship\": \"friend\", \"interests\": [\"trading\", \"AI\"]}",
  "content_type": "application/json",
  "acl": "private"
}
```

Contacts, agent personas, self-identity. Identity nodes are always `private` by default — you share facts about people carefully.

#### `artifact` — Files, documents, code

```json
{
  "type": "artifact",
  "content": "projects/memory-dag/ARCHITECTURE-v1-2026-03-22.md",
  "content_type": "ref/filepath",
  "summary": "Unified Memory DAG architecture specification"
}
```

Pointers, not content. The DAG stores a reference to the file; the file lives on disk. This avoids bloating the database with large binaries. Embeddings are computed from the file's content at indexing time.

### 1.3 Edge Types

Edges are directional: `from_node → to_node` with a typed relationship.

```sql
CREATE TABLE IF NOT EXISTS edges (
    id          TEXT PRIMARY KEY,          -- UUIDv7
    from_node   TEXT NOT NULL REFERENCES nodes(id),
    to_node     TEXT NOT NULL REFERENCES nodes(id),
    type        TEXT NOT NULL,            -- Edge type (see below)
    weight      REAL NOT NULL DEFAULT 1.0, -- Relevance/strength weight
    metadata    TEXT,                     -- JSON metadata (tag name, confidence, etc.)
    created_at  REAL NOT NULL,
    hlc         TEXT NOT NULL,            -- For CRDT sync
    origin_device TEXT NOT NULL,
    tombstone   BOOLEAN NOT NULL DEFAULT 0,
    
    UNIQUE(from_node, to_node, type)     -- No duplicate edge types between same nodes
);

CREATE INDEX IF NOT EXISTS idx_edges_from ON edges(from_node);
CREATE INDEX IF NOT EXISTS idx_edges_to ON edges(to_node);
CREATE INDEX IF NOT EXISTS idx_edges_type ON edges(type);
CREATE INDEX IF NOT EXISTS idx_edges_from_type ON edges(from_node, type);
```

#### Edge Type Vocabulary

| Edge Type | Meaning | Example |
|-----------|---------|---------|
| `temporal` | A happened before B in the same session | message₁ → message₂ |
| `topical` | A and B share a topic | message → knowledge (via shared tag) |
| `causal` | A caused or led to B | decision → implementation message |
| `derived` | B was derived/distilled from A | message → knowledge (harvested) |
| `tagged` | Node has this tag | message → tag_node (tag as lightweight node, OR metadata on edge) |
| `references` | A mentions/references B | message → artifact |
| `defines` | A defines B | skill_node → knowledge_node (skill context) |
| `belongs_to` | A is part of B | knowledge → skill (skill subgraph membership) |
| `state_update` | A triggered state change B | message → state_fact |
| `supersedes` | A replaces B (for state facts) | new_state → old_state |
| `identity_link` | A is associated with identity B | message → identity (who was involved) |

### 1.4 Tags as Edges (Not a Separate Table)

The current ContextGraph stores tags in a separate `tags` table with `(message_id, tag)` pairs. In the unified DAG, tags become **edges with type `tagged`** where `metadata` carries the tag name:

```json
{
  "type": "tagged",
  "metadata": "{\"tag\": \"maxrisk\", \"confidence\": 0.92, \"tagger\": \"ensemble\"}"
}
```

This means tags are just another edge type — no special table, no separate index. Tag queries become edge traversals. The tagger writes edges instead of rows.

**Why not keep a separate tags table?** Because it's a special case of graph edges. Unifying it means the query API doesn't need a separate code path for tag-based retrieval vs. edge-based traversal. One mechanism, N edge types.

**Performance concern:** Tag-based retrieval is the hot path in ContextGraph. A join on `edges WHERE type='tagged' AND metadata LIKE '%"tag":"maxrisk"%'` is slower than a direct index lookup on `tags(tag)`. Solution: add a **denormalized tag index** for the hot path:

```sql
CREATE TABLE IF NOT EXISTS tag_index (
    node_id     TEXT NOT NULL REFERENCES nodes(id),
    tag         TEXT NOT NULL,
    confidence  REAL NOT NULL DEFAULT 1.0,
    PRIMARY KEY (node_id, tag)
);

CREATE INDEX IF NOT EXISTS idx_tag_index_tag ON tag_index(tag);
```

This is a materialized view of `tagged` edges. Writes go to both `edges` and `tag_index`. Reads for tag-based retrieval hit `tag_index` (fast). Graph traversal queries use `edges` (general). The data is the same; the access pattern differs.

---

## 2. Query API Design

### 2.1 Query Types

The unified query API supports six query modes that can be combined:

```python
@dataclass
class MemoryQuery:
    """A query against the Memory DAG."""
    
    # Text-based (at least one required)
    text: Optional[str] = None           # Semantic search text
    tags: Optional[List[str]] = None     # Tag-based retrieval
    
    # Filters
    node_types: Optional[List[str]] = None   # Filter by node type
    time_after: Optional[float] = None       # Unix timestamp lower bound
    time_before: Optional[float] = None      # Unix timestamp upper bound
    device: Optional[str] = None             # Filter by source device
    
    # Graph traversal
    from_node: Optional[str] = None          # Start traversal from this node
    edge_types: Optional[List[str]] = None   # Follow only these edge types
    max_depth: int = 2                       # Max traversal depth
    
    # State queries
    state_field: Optional[str] = None        # HMS state field lookup
    
    # Assembly
    token_budget: int = 4000                 # Max tokens in result
    include_embeddings: bool = False         # Return embeddings in result
    
    # Permissions
    caller: str = 'garrett'                  # Who is querying (for ACL filtering)
    caller_role: str = 'owner'               # 'owner', 'agent', 'friend', 'public'
```

### 2.2 Query Resolution Pipeline

```
MemoryQuery arrives
    │
    ├── [1] Permission Filter
    │     Remove nodes the caller can't see (ACL check)
    │
    ├── [2] State Lookup (if state_field set)
    │     Direct lookup in state nodes, return immediately
    │
    ├── [3] Tag Retrieval (if tags set)
    │     Hit tag_index for matching nodes
    │     Apply IDF filtering (existing ContextGraph logic)
    │
    ├── [4] Semantic Search (if text set)
    │     Compute embedding for query text
    │     Cosine similarity against node embeddings
    │     Top-K results (K = token_budget / avg_tokens_per_node)
    │
    ├── [5] Graph Traversal (if from_node set)
    │     BFS/DFS from from_node following edge_types
    │     Up to max_depth hops
    │
    ├── [6] Time Filter
    │     Apply time_after/time_before to surviving candidates
    │
    ├── [7] Merge + Rank
    │     Combine results from steps 3-5
    │     Score = weighted sum of:
    │       - Tag match score (IDF-weighted)
    │       - Semantic similarity score
    │       - Recency decay (exponential, half-life configurable)
    │       - Graph distance (closer = higher)
    │     Deduplicate by node ID
    │
    ├── [8] Budget Assembly
    │     Pack top-ranked nodes into token budget
    │     Same three-layer strategy as ContextAssembler:
    │       - Sticky layer (pinned nodes, 30% budget)
    │       - Recency layer (25% budget)
    │       - Relevance layer (45% budget — tag + semantic + traversal)
    │
    └── [9] Format + Return
          AssemblyResult with nodes, tokens, metadata
```

### 2.3 Example Queries

**"What happened last Tuesday?"** — Temporal query
```python
MemoryQuery(
    time_after=last_tuesday_start,
    time_before=last_tuesday_end,
    node_types=['message', 'knowledge'],
    token_budget=2000
)
```

**"Where is Garrett right now?"** — State query
```python
MemoryQuery(state_field='human.location_city')
# → Returns state node directly, no assembly needed
```

**"Find messages about diesel prices that led to a decision"** — Combined query
```python
MemoryQuery(
    text="diesel prices",
    tags=["trading", "finance"],
    edge_types=["causal", "derived"],
    node_types=['message', 'knowledge'],
    max_depth=3,
    token_budget=3000
)
```

**"What decisions led to this architecture?"** — Graph traversal
```python
MemoryQuery(
    from_node="<this_architecture_node_id>",
    edge_types=["causal", "derived", "references"],
    max_depth=4,
    token_budget=4000
)
```

**Session start injection** — The broken piece today, now fixed:
```python
# At session start, query the DAG with the first user message
result = dag.query(MemoryQuery(
    text=first_user_message,
    tags=inferred_tags,        # From tagger
    node_types=['message', 'knowledge', 'state', 'skill'],
    token_budget=3000,
    caller='gaho',
    caller_role='agent'
))
# result.assembled_context → inject into system prompt
```

### 2.4 Python API

```python
class MemoryDAG:
    """Main API for the unified Memory DAG."""
    
    def __init__(self, db_path: str = '~/.openclaw/data/memory-dag.db'):
        self.db = DAGStore(db_path)
        self.embedder = Embedder('nomic-embed-text')  # Local Ollama
        self.tagger = StructuredProgramTagger()        # Existing tagger
        self.assembler = DAGAssembler(self.db)         # Upgraded assembler
    
    # Write
    def add_node(self, node: Node) -> str: ...
    def add_edge(self, edge: Edge) -> str: ...
    def add_message(self, user_text: str, assistant_text: str, 
                    session_id: str, **kwargs) -> str: ...
    def set_state(self, field: str, value: Any, **kwargs) -> str: ...
    
    # Read
    def query(self, q: MemoryQuery) -> AssemblyResult: ...
    def get_node(self, node_id: str) -> Optional[Node]: ...
    def get_state(self, field: str) -> Optional[StateValue]: ...
    def get_neighbors(self, node_id: str, edge_type: str = None) -> List[Node]: ...
    
    # Assembly (session integration)
    def assemble_context(self, text: str, tags: List[str] = None,
                         budget: int = 4000) -> AssemblyResult: ...
    
    # Maintenance
    def expire_ttls(self) -> int: ...          # Expire state nodes past TTL
    def compute_embeddings(self, batch_size: int = 50) -> int: ...  # Backfill
    def harvest_messages(self, session_log: str) -> int: ...        # Ingest
    def harvest_files(self, directory: str) -> int: ...             # Ingest
```

### 2.5 Consumer Context API (HMS Compatibility)

HMS's consumer API (`/state/morning-brief`, `/state/heartbeat`, etc.) continues to work. It becomes a thin layer over the DAG query API:

```python
def get_morning_brief_context() -> dict:
    """Shape morning brief context from DAG state nodes."""
    location = dag.get_state('human.location_city')
    health = dag.get_state('human.health')
    schedule = dag.get_state('human.schedule')
    # ... same shaping logic as HMS v2 §4
    return shaped_context
```

The socket API doesn't change. Callers don't know they're hitting a DAG instead of flat `state_facts`. This is the point — the interface is stable; the storage is unified.

---

## 3. Session Integration

This is the piece that's broken today. Here's how the DAG fixes it.

### 3.1 Session Lifecycle

```
┌─────────────────────────────────────────────────────────────┐
│                    SESSION LIFECYCLE                         │
│                                                             │
│  [START]                                                    │
│     │                                                       │
│     ├── 1. First user message arrives                       │
│     ├── 2. Tagger infers tags from message text             │
│     ├── 3. DAG.assemble_context(text, tags, budget=3000)    │
│     │     ├── Semantic search (embedding similarity)        │
│     │     ├── Tag retrieval (IDF-filtered)                  │
│     │     ├── State snapshot (current HMS facts)            │
│     │     └── Recency layer (last N messages)               │
│     ├── 4. Assembled context injected into system prompt    │
│     │                                                       │
│  [DURING]                                                   │
│     │                                                       │
│     ├── 5. Each message/response → add_message()            │
│     │     ├── Create message node                           │
│     │     ├── Create temporal edge to previous message      │
│     │     ├── Run tagger → create tagged edges              │
│     │     ├── Queue embedding computation (async)           │
│     │     └── Check for state signals → update state nodes  │
│     │                                                       │
│  [END]                                                      │
│     │                                                       │
│     ├── 6. Harvester runs                                   │
│     │     ├── Distill message nodes → knowledge nodes       │
│     │     ├── Create derived edges (message → knowledge)    │
│     │     └── Update skill subgraphs if relevant            │
│     └── 7. Compute any pending embeddings                   │
│                                                             │
└─────────────────────────────────────────────────────────────┘
```

### 3.2 What This Replaces

| Current System | Replaced By |
|----------------|-------------|
| Static MEMORY.md injection | DAG query at session start (step 3) |
| `context_injector.py` bridge | `DAG.assemble_context()` (native) |
| Nightly `update_memory_dynamic.py` kludge | Real-time assembly (no cron needed) |
| `memory_harvester.py` for file ingestion | `DAG.harvest_files()` (same logic, writes nodes) |
| `harvester.py` for session ingestion | `DAG.harvest_messages()` (same logic, writes nodes) |
| Separate ContextGraph `store.db` | Unified `memory-dag.db` |
| Separate HMS `hms.db` | Unified `memory-dag.db` |

### 3.3 Bootstrap Hook

The ~50 lines of TypeScript that Rich never wrote? Still needed, but now it calls the DAG instead of `context_injector.py`:

```typescript
// In OpenClaw session bootstrap (TypeScript)
import { assembleContext } from './memory-dag-client';

async function onSessionStart(firstMessage: string): Promise<string> {
    const result = await assembleContext(firstMessage, { budget: 3000 });
    if (result.nodeCount > 0) {
        return result.contextBlock;  // Inject into system prompt
    }
    return '';  // Graceful fallback: no context available
}
```

The Python API server (replacing ContextGraph's `api/server.py`) exposes this over HTTP at `localhost:8400`:

```
POST /assemble  { "text": "...", "budget": 3000 }
GET  /state/{consumer}
GET  /health
GET  /quality
```

---

## 4. Distributed Sync Protocol

### 4.1 The Problem

The DAG must live on multiple devices: Mac Mini (primary), Framework1 (GPU compute), iPhone, future vehicle/wearables. Devices go offline, reconnect, and need to merge cleanly. No central server.

### 4.2 Ordering: Hybrid Logical Clocks (HLC)

Every node and edge carries an HLC timestamp. HLC combines physical clock + logical counter, giving us:

- Total ordering of events across devices (no wall-clock drift issues)
- Causal consistency (if A caused B, HLC(A) < HLC(B))
- No coordination needed between devices at write time

```python
@dataclass
class HLC:
    """Hybrid Logical Clock — wall time + counter."""
    wall: int       # Physical time in milliseconds
    counter: int    # Logical counter for same-millisecond ordering
    node_id: str    # Device identifier for tiebreaking
    
    def tick(self) -> 'HLC':
        now = int(time.time() * 1000)
        if now > self.wall:
            return HLC(now, 0, self.node_id)
        return HLC(self.wall, self.counter + 1, self.node_id)
    
    def merge(self, other: 'HLC') -> 'HLC':
        now = int(time.time() * 1000)
        max_wall = max(now, self.wall, other.wall)
        if max_wall == now:
            return HLC(now, 0, self.node_id)
        if max_wall == self.wall == other.wall:
            return HLC(max_wall, max(self.counter, other.counter) + 1, self.node_id)
        if max_wall == self.wall:
            return HLC(max_wall, self.counter + 1, self.node_id)
        return HLC(max_wall, other.counter + 1, self.node_id)
    
    def __str__(self) -> str:
        return f"{self.wall:013d}:{self.counter:05d}:{self.node_id}"
```

### 4.3 Conflict Resolution

**State facts** (type `state`): Latest-writer-wins by HLC. If two devices update `human.location_city` simultaneously, the one with the higher HLC wins. Confidence is a tiebreaker: if HLCs are within 1 second and confidences differ by >0.2, higher confidence wins.

**Message nodes**: No conflicts possible — messages are immutable and have unique IDs.

**Knowledge nodes**: Last-writer-wins by HLC. If the Mac Mini harvester and a phone app both distill the same message into knowledge, the later one supersedes.

**Edges**: Additive. Both sides' edges are kept (union merge). Tombstoned edges are propagated.

**Tombstones**: Soft deletes propagate. If device A deletes a node, the tombstone syncs to device B. A node with `tombstone=1` is never resurrected.

### 4.4 Sync Protocol: NOSTR Events as Transport

HMS v2 sketched NOSTR `kind:30078` for state events. We extend this to the full DAG.

#### Why NOSTR?

1. **Self-describing events** — each event carries its own schema, signed by the author
2. **Replaceable events** — `kind:30078` (parameterized replaceable) naturally models state facts
3. **Event references** — NOSTR's `e` and `a` tags model graph edges natively
4. **No central broker** — relays are interchangeable; devices can relay to each other directly
5. **Works over Tailscale** — NOSTR over WebSocket works on any transport
6. **Existing tooling** — `python-nostr`, relay implementations, key management
7. **Future extensibility** — if we ever want to share subgraphs with external people, NOSTR is already a public protocol

#### Event Mapping

**Node → NOSTR Event**
```json
{
  "kind": 30078,
  "pubkey": "<garrett_nostr_pubkey>",
  "created_at": 1742616000,
  "tags": [
    ["d", "node:<node_id>"],
    ["type", "message"],
    ["hlc", "1742616000000:00000:mac-mini"],
    ["device", "mac-mini"],
    ["acl", "private"],
    ["encrypted", "0"]
  ],
  "content": "<node content or NIP-44 encrypted content>",
  "sig": "<signature>"
}
```

**Edge → NOSTR Event**
```json
{
  "kind": 30078,
  "pubkey": "<garrett_nostr_pubkey>",
  "created_at": 1742616001,
  "tags": [
    ["d", "edge:<edge_id>"],
    ["from", "<from_node_id>"],
    ["to", "<to_node_id>"],
    ["edge_type", "temporal"],
    ["hlc", "1742616001000:00000:mac-mini"],
    ["device", "mac-mini"]
  ],
  "content": "<edge metadata JSON>",
  "sig": "<signature>"
}
```

#### Relay Architecture

```
┌─────────────┐     ┌─────────────┐     ┌─────────────┐
│  Mac Mini   │     │ Framework1  │     │   iPhone    │
│  (primary)  │     │ (GPU node)  │     │  (mobile)   │
│             │     │             │     │             │
│ memory-dag  │◄───►│ memory-dag  │◄───►│ memory-dag  │
│   .db       │     │   .db       │     │   .db       │
│             │     │  (partial)  │     │  (partial)  │
│ NOSTR relay │◄───►│ NOSTR relay │     │ NOSTR client│
│  (strfry)  │     │  (strfry)  │     │             │
└──────┬──────┘     └──────┬──────┘     └──────┬──────┘
       │                   │                   │
       └───────── Tailscale mesh ──────────────┘
```

- **Mac Mini**: Full replica + NOSTR relay (strfry, lightweight C relay)
- **Framework1**: Partial replica (only nodes relevant to compute tasks) + relay
- **iPhone**: Partial replica (recent messages, state facts, skills) + client only
- **Discovery**: mDNS `_memory-dag._tcp.local` on LAN, Tailscale MagicDNS for remote

#### Sync Flow

```
Device A creates node
    │
    ├── Write to local memory-dag.db
    ├── Publish NOSTR event to local relay
    │
    ▼
Device B's sync daemon (subscribed to A's relay)
    │
    ├── Receive NOSTR event
    ├── Parse node/edge from event
    ├── HLC merge check:
    │     If new node: insert
    │     If existing node with lower HLC: update
    │     If existing node with higher HLC: discard (we have newer)
    │     If tombstone: apply soft delete
    ├── Write to local memory-dag.db
    └── Publish to local relay (for other devices to pick up)
```

#### Partial Replicas

Not every device needs the full graph. Subscription filters control what syncs:

| Device | Subscription Filter |
|--------|-------------------|
| Mac Mini | All nodes (full replica) |
| Framework1 | `type IN ('message', 'state', 'skill')` + nodes tagged with active tasks |
| iPhone | `type IN ('state', 'skill')` + last 100 messages + knowledge nodes |
| Vehicle (future) | `type = 'state'` + navigation-relevant knowledge |

Filters are NOSTR subscription filters (`REQ`). Each device subscribes with its filter; the relay only sends matching events.

### 4.5 Offline Reconnection

When a device comes back online after being offline:

1. **Announce**: Publish a `kind:30078` event with `["d", "device:sync-request:<device_id>"]`
2. **Catch-up**: Subscribe to all events from other devices with `since: last_seen_timestamp`
3. **Merge**: Process events through HLC conflict resolution
4. **Verify**: Compare local node count + max HLC with peers (lightweight consistency check)

No merkle trees needed for v1. HLC ordering + event replay handles convergence. If inconsistency is detected (count mismatch after catch-up), fall back to full sync from the Mac Mini (authoritative replica).

### 4.6 Embedding Sync

Embeddings are computed on the Mac Mini (nomic-embed-text via Ollama). Other devices receive pre-computed embeddings as part of the node's NOSTR event.

- **Mac Mini**: Computes embeddings for all new nodes (async, batch)
- **Framework1**: Receives pre-computed embeddings via sync. Can also compute locally if needed (nomic-embed-text is small enough to run alongside larger models)
- **iPhone**: Receives pre-computed embeddings. Cannot compute locally. Semantic search works because embeddings travel with nodes.
- **Vehicle**: Same as iPhone — pre-computed embeddings synced.

If a node arrives without an embedding (created on a device without the model), it's queued for embedding on the next device that has the capability. The embedding is then synced back as an updated node event.

---

## 5. Permission Model

### 5.1 ACL Levels

| ACL Value | Who Can Read | Who Can Write |
|-----------|-------------|---------------|
| `private` | Garrett + his agents (Gaho, Vera, Mei, etc.) | Garrett only (agents via sanitizer) |
| `agent-readable` | Same as private | Main agent (Gaho) only |
| `shared:<person>` | Garrett + named person + their agents | Garrett only |
| `public` | Anyone | Garrett only |

### 5.2 Inheritance

Edges inherit the **most restrictive** ACL of their endpoints by default. A `public` node connected to a `private` node via a `causal` edge: the edge is `private` (tighter of the two).

Nodes inherit ACL from their parent edges (if `acl_inherit = 1`). When a knowledge node is `derived` from a `private` message, the knowledge node defaults to `private`. Override by explicitly setting `acl` on the knowledge node.

### 5.3 Query-Time Enforcement

Every query passes through a permission filter first:

```python
def _apply_acl_filter(nodes: List[Node], caller: str, role: str) -> List[Node]:
    """Remove nodes the caller can't see."""
    result = []
    for node in nodes:
        if node.acl == 'private' and role in ('owner', 'agent'):
            result.append(node)
        elif node.acl == 'agent-readable' and role in ('owner', 'agent'):
            result.append(node)
        elif node.acl.startswith('shared:'):
            allowed_person = node.acl.split(':')[1]
            if role == 'owner' or caller == allowed_person:
                result.append(node)
        elif node.acl == 'public':
            result.append(node)
    return result
```

### 5.4 Encryption at Rest

Nodes with `encrypted = 1` have their `content` field encrypted before storage:

- **Private nodes**: Encrypted with Garrett's age identity key (`age-keygen` curve25519)
- **Shared nodes**: Encrypted with NIP-44 (NOSTR's encrypted DM standard) — recipient's NOSTR pubkey
- **Public nodes**: Not encrypted
- **Agent-readable nodes**: Encrypted with Garrett's key (agents have a derived read key)

Key management:
```
~/.openclaw/data/keys/
├── age-identity.txt        ← Garrett's age private key (chmod 600)
├── age-recipients.txt      ← List of public keys (self + shared contacts)
└── nostr-keys.json         ← NOSTR keypair for event signing + NIP-44
```

Encryption is **optional for v1**. The permission model works without it (filesystem permissions on `memory-dag.db` protect the data). Encryption becomes critical when nodes sync to less-trusted devices or when skill sharing crosses trust boundaries.

---

## 6. Skill Sharing Protocol

### 6.1 What is a Shared Skill?

A skill is a subgraph: the skill node + its connected knowledge nodes + relevant message history + config patterns. When Garrett shares a skill with Eric:

1. **Export**: Extract the skill subgraph (BFS from skill node, following `defines`, `belongs_to`, `references` edges, max depth 3)
2. **Filter**: Remove nodes with `acl = private` that shouldn't be shared
3. **Re-ACL**: Set `acl = shared:eric` on all exported nodes
4. **Package**: Serialize as a bundle of NOSTR events
5. **Transmit**: Send to Eric's device (NOSTR relay, or direct transfer)
6. **Import**: Eric's agent ingests the subgraph into their local DAG

### 6.2 Example: Sharing "Morning Brief" Skill

```
Garrett's DAG:
  skill:morning-brief
    ├── [defines] knowledge:weather-api-pattern
    ├── [defines] knowledge:brief-format-spec
    ├── [defines] knowledge:portfolio-section-config  ← acl:private (not shared)
    ├── [references] artifact:skills/weather/SKILL.md
    ├── [derived] message:2026-03-15-brief-discussion  ← acl:private (not shared)
    └── [derived] message:2026-03-18-format-decision   ← relevant, shared

Eric receives:
  skill:morning-brief
    ├── [defines] knowledge:weather-api-pattern        ← acl:shared:eric
    ├── [defines] knowledge:brief-format-spec          ← acl:shared:eric
    ├── [references] artifact:skills/weather/SKILL.md  ← acl:shared:eric
    └── [derived] message:2026-03-18-format-decision   ← acl:shared:eric

What Eric does NOT get:
  - Portfolio section config (Garrett's private financial data)
  - The original discussion messages (private conversation)
  - Any node not reachable from the skill subgraph
  - Any node with acl:private
```

### 6.3 Sharing Transport

For v1: Export subgraph as a JSON file, transfer via Discord DM or Signal. Manual, but works.

For v2: NOSTR relay subscription. Eric's device subscribes to events tagged with `["shared", "eric"]` from Garrett's relay. New skill updates propagate automatically.

---

## 7. Migration Path

### 7.1 From ContextGraph (store.db → memory-dag.db)

```python
def migrate_contextgraph(old_db: str, dag: MemoryDAG):
    """Migrate ContextGraph messages and tags into the DAG."""
    old = sqlite3.connect(old_db)
    
    # 1. Migrate messages → message nodes
    for row in old.execute("SELECT * FROM messages ORDER BY timestamp"):
        node_id = dag.add_node(Node(
            type='message',
            content=f"USER: {row['user_text']}\nASSISTANT: {row['assistant_text']}",
            content_type='text/plain',
            created_at=row['timestamp'],
            event_at=row['timestamp'],
            source_session=row['session_id'],
            external_id=row['external_id'] or f"cg:{row['id']}",
            owner='garrett',
            acl='private',
        ))
        
        # 2. Migrate tags → tagged edges + tag_index
        tags = old.execute(
            "SELECT tag FROM tags WHERE message_id = ?", (row['id'],)
        ).fetchall()
        for tag_row in tags:
            dag.add_tag(node_id, tag_row['tag'])
    
    # 3. Create temporal edges between sequential messages per session
    sessions = old.execute(
        "SELECT DISTINCT session_id FROM messages"
    ).fetchall()
    for sess in sessions:
        msgs = old.execute(
            "SELECT id FROM messages WHERE session_id = ? ORDER BY timestamp",
            (sess['session_id'],)
        ).fetchall()
        for i in range(len(msgs) - 1):
            dag.add_edge(Edge(
                from_node=id_map[msgs[i]['id']],
                to_node=id_map[msgs[i+1]['id']],
                type='temporal'
            ))
```

**Timeline**: Run once. Keep old `store.db` as backup for 30 days. ContextGraph API server continues to run during migration (read-only on old DB). Switch to DAG API server when validated.

### 7.2 From HMS (state_facts → state nodes)

```python
def migrate_hms(hms_db: str, dag: MemoryDAG):
    """Migrate HMS state facts into the DAG."""
    hms = sqlite3.connect(hms_db)
    
    for row in hms.execute("SELECT * FROM state_facts"):
        dag.add_node(Node(
            type='state',
            content=json.dumps({
                'field': row['field'],
                'value': json.loads(row['value']),
                'confidence': row['confidence'],
                'source': row['source'],
                'evidence': row['evidence'],
            }),
            content_type='application/json',
            created_at=row['updated_at'],
            expires_at=row['expires_at'],
            external_id=f"hms:{row['field']}",
            owner='garrett',
            acl='agent-readable',
        ))
```

HMS consumer API endpoints stay the same — they query the DAG instead of the old `state_facts` table. Socket path stays `~/.openclaw/data/hms.sock`.

### 7.3 From File-Based Memory (MEMORY.md, daily logs → knowledge nodes)

```python
def migrate_memory_files(workspace: str, dag: MemoryDAG):
    """Migrate memory files into knowledge nodes."""
    memory_dirs = ['memory/daily', 'memory/projects', 'memory/decisions', 'memory/contacts']
    
    for dir_path in memory_dirs:
        full_path = Path(workspace) / dir_path
        if not full_path.exists():
            continue
        for md_file in full_path.glob('**/*.md'):
            content = md_file.read_text()
            frontmatter_tags = extract_yaml_tags(content)  # Existing logic
            
            node_id = dag.add_node(Node(
                type='knowledge',
                content=content,
                content_type='text/plain',
                summary=extract_title(content),
                created_at=md_file.stat().st_mtime,
                external_id=f"memory-file:{md_file.relative_to(workspace)}",
                owner='garrett',
                acl='private',
            ))
            
            for tag in frontmatter_tags:
                dag.add_tag(node_id, tag)
```

**MEMORY.md itself**: After migration, MEMORY.md becomes optional. The DAG replaces the static injection. MEMORY.md can be kept as a human-readable snapshot (generated from DAG state queries on demand) but is no longer the source of truth.

### 7.4 Migration Order

```
Phase 1: ContextGraph migration (message nodes + tags + temporal edges)
         ├── Run migration script
         ├── Validate: query the DAG, compare results with old ContextGraph
         ├── Switch API server from old to new
         └── Keep old store.db as backup (30 days)

Phase 2: HMS migration (state nodes)
         ├── Run migration script  
         ├── Validate: check consumer API responses match old HMS
         ├── Point HMS socket handlers at DAG
         └── Keep old hms.db as backup (30 days)

Phase 3: File-based memory migration (knowledge nodes)
         ├── Run migration script
         ├── Validate: query for known topics, verify retrieval
         ├── MEMORY.md becomes generated artifact (not source of truth)
         └── Daily logs continue as before (harvester writes to DAG)

Phase 4: Embedding backfill
         ├── Compute nomic-embed-text embeddings for all nodes
         ├── Batch: ~50 nodes/request, async
         └── Semantic search available after backfill
```

---

## 8. Implementation Phases

### Phase 1: Core Schema + Migration (Week 1)

**Goal**: Unified `memory-dag.db` with all data migrated. Old APIs still work.

- [ ] Create `projects/memory-dag/` directory structure
- [ ] Implement `dag_store.py` — SQLite schema (nodes, edges, tag_index)
- [ ] Implement `dag.py` — MemoryDAG class with add/get/query methods
- [ ] Write migration scripts (§7.1–7.3)
- [ ] Run migrations, validate data integrity
- [ ] Implement `dag_api.py` — HTTP API server (port 8400)
- [ ] Add `/assemble` endpoint (replaces `context_injector.py`)
- [ ] Backward-compatible: old ContextGraph API (port 8300) stays up

**Carries forward**: `tagger.py`, `features.py`, `ensemble.py`, `gp_tagger.py`, `tag_registry.py`, `assembler.py` (refactored), `quality.py`, `reframing.py`

**New code**: `dag_store.py`, `dag.py`, `dag_api.py`, migration scripts, `hlc.py`

### Phase 2: Session Integration (Week 2)

**Goal**: DAG-powered context injection at session start. The broken piece fixed.

- [ ] Implement `DAGAssembler` — upgraded ContextAssembler with semantic search + graph traversal
- [ ] Implement embedding computation pipeline (batch + async for new nodes)
- [ ] Wire DAG API into OpenClaw session bootstrap (the ~50 lines of TypeScript)
- [ ] Real-time message ingestion (OpenClaw plugin writes to DAG on each turn)
- [ ] State signal extraction (ContextGraphWatcher logic, now in DAG daemon)
- [ ] Validate: new sessions get query-aware context from first message
- [ ] Deprecate nightly `update_memory_dynamic.py` kludge

**Carries forward**: `context_injector.py` logic (folded into `dag.py`), HMS StateExtractor

### Phase 3: HMS Consolidation (Week 3)

**Goal**: HMS consumer API backed by DAG. One daemon, one DB.

- [ ] Port HMS consumer context shaping into DAG API endpoints
- [ ] `/state/morning-brief`, `/state/heartbeat`, `/state/agent-spawn` backed by DAG
- [ ] Port ShellEngine dispatch logic (keep existing model-router behavior)
- [ ] TTL expiry thread operating on DAG state nodes
- [ ] State change audit log (state_events → edges of type `supersedes`)
- [ ] Deprecate old `hms.db` (symlink for 30 days)
- [ ] Update launchd plists: `com.contextgraph.api` + `ai.openclaw.hms` → `ai.openclaw.memory-dag`

### Phase 4: Distributed Sync (Week 4–5)

**Goal**: Mac Mini ↔ Framework1 sync working over Tailscale.

- [ ] Implement HLC module (`hlc.py`)
- [ ] Implement NOSTR event serialization for nodes and edges
- [ ] Deploy strfry relay on Mac Mini and Framework1
- [ ] Implement sync daemon: publish local changes, subscribe to remote changes
- [ ] HLC-based conflict resolution
- [ ] Partial replica subscription filters
- [ ] Test: create node on Mac Mini → appears on Framework1 within 30 seconds
- [ ] Test: Framework1 offline for 1 hour → reconnect → full catch-up

### Phase 5: Permission Model + Encryption (Week 6)

**Goal**: Per-node ACL enforcement. Encrypted private nodes.

- [ ] ACL filter in query pipeline
- [ ] age encryption for private nodes (optional, can be deferred)
- [ ] NIP-44 encryption for shared nodes (when skill sharing ships)
- [ ] Key management setup (`~/.openclaw/data/keys/`)

### Phase 6: Skill Sharing (Week 7–8)

**Goal**: Export skill subgraph, share with a friend.

- [ ] Subgraph extraction (BFS from skill node with ACL filtering)
- [ ] NOSTR event bundle export/import
- [ ] CLI: `dag share-skill morning-brief --with eric`
- [ ] Incoming skill import and integration
- [ ] Validate: shared skill works in friend's agent context

### Phase 7: Mobile + Edge (Future)

- [ ] iPhone companion app integration (partial replica)
- [ ] Vehicle compute node (state-only replica)
- [ ] Wearable integration (heartbeat state updates)
- [ ] mDNS discovery for LAN devices

---

## 9. What Carries Forward vs. What's New

### Carries Forward (Refactored, Not Rewritten)

| Component | Source | What Changes |
|-----------|--------|-------------|
| `tagger.py` + CORE_TAGS | ContextGraph | Writes to DAG `tag_index` instead of old `tags` table |
| `features.py` | ContextGraph | No change |
| `ensemble.py` + `gp_tagger.py` | ContextGraph | No change (tagger interface unchanged) |
| `quality.py` + `reframing.py` | ContextGraph | Query DAG instead of old store |
| `tag_registry.py` | ContextGraph | No change |
| Assembly logic | ContextGraph `assembler.py` | Upgraded to `DAGAssembler` — adds semantic search + graph traversal to existing recency + topic layers |
| StateExtractor | HMS v2 | Writes state nodes to DAG instead of `state_facts` table |
| Consumer context shaping | HMS v2 | Reads state nodes from DAG instead of flat table |
| Dispatch logic | Model Router / HMS | No change (ShellEngine stays) |
| nomic-embed-text pipeline | Existing | Writes embeddings to node.embedding field instead of separate store |
| `harvester.py` (session) | ContextGraph | Writes message nodes to DAG |
| `memory_harvester.py` (files) | ContextGraph integration | Writes knowledge nodes to DAG |

### New Code

| Component | Purpose | Est. Lines |
|-----------|---------|-----------|
| `dag_store.py` | SQLite schema, CRUD for nodes/edges/tags | ~400 |
| `dag.py` | MemoryDAG API class | ~500 |
| `dag_assembler.py` | Upgraded assembler (semantic + graph + tag + recency) | ~300 |
| `dag_api.py` | HTTP API server | ~200 |
| `hlc.py` | Hybrid Logical Clock | ~80 |
| `sync.py` | NOSTR sync daemon | ~400 |
| `migrate_contextgraph.py` | Migration script | ~150 |
| `migrate_hms.py` | Migration script | ~80 |
| `migrate_memory.py` | Migration script | ~100 |
| `permissions.py` | ACL filter + encryption helpers | ~200 |
| `skill_share.py` | Subgraph export/import | ~250 |

**Total new code**: ~2,660 lines of Python. Not a rewrite — an integration layer.

---

## 10. File Layout

```
projects/memory-dag/
├── ARCHITECTURE-v1-2026-03-22.md    ← This document
├── dag_store.py                      ← SQLite schema + CRUD
├── dag.py                            ← MemoryDAG API class
├── dag_assembler.py                  ← Upgraded context assembler
├── dag_api.py                        ← HTTP API server (port 8400)
├── hlc.py                            ← Hybrid Logical Clock
├── permissions.py                    ← ACL enforcement + encryption
├── sync.py                           ← NOSTR sync daemon
├── skill_share.py                    ← Subgraph export/import
├── scripts/
│   ├── migrate_contextgraph.py       ← Migration from store.db
│   ├── migrate_hms.py                ← Migration from hms.db
│   ├── migrate_memory.py             ← Migration from memory/ files
│   └── install-service.sh            ← launchd service installer
├── tests/
│   ├── test_dag_store.py
│   ├── test_assembler.py
│   ├── test_hlc.py
│   ├── test_permissions.py
│   └── test_sync.py
└── service/
    └── ai.openclaw.memory-dag.plist.template

~/.openclaw/data/
├── memory-dag.db                     ← Unified SQLite database
├── memory-dag.sock                   ← Unix socket (HMS consumer API)
├── memory-dag.pid                    ← PID file
├── memory-dag.log                    ← Log file
├── memory-dag-state.json             ← State snapshot (backwards compat)
├── hms.sock → memory-dag.sock        ← Symlink (30 day compat)
└── keys/
    ├── age-identity.txt              ← Encryption keys
    ├── age-recipients.txt
    └── nostr-keys.json
```

---

## 11. Open Questions

### SQLite vs. Graph-Native DB?

**Decision: SQLite.** Reasoning:

1. ContextGraph already runs on SQLite with 812+ interactions — proven at this scale
2. SQLite's WAL mode handles concurrent reads (sync daemon) + single writer (API server) perfectly
3. DAG queries (BFS/DFS) with depth ≤ 4 are fast on indexed edge tables — O(branching_factor^depth) which for our graph (avg 3-5 edges per node) means ~100-600 rows scanned
4. No new dependency. No new deployment complexity. No new failure mode.
5. If we hit performance limits at 100K+ nodes, we can add an in-memory adjacency list cache without changing the schema

Graph-native DBs (DuckDB with graph extensions, Kuzu, memgraph) add deployment complexity for marginal query performance gains at our scale. Revisit at 500K nodes.

### Automerge/Yjs vs. Custom HLC?

**Decision: Custom HLC + NOSTR.** Reasoning:

1. Automerge/Yjs are designed for collaborative document editing (character-level CRDTs). Our data model is coarser: whole nodes and edges, not inline text edits.
2. The conflict surface is small: only `state` nodes can conflict, and last-writer-wins handles 99% of cases. Message and knowledge nodes are append-only.
3. HLC is 80 lines of Python. Automerge is a Rust FFI dependency with a complex API.
4. NOSTR gives us transport + event ordering + signing for free. Automerge would need its own transport layer.

If we later need character-level collaborative editing of knowledge nodes, reconsider Automerge for that specific case.

### How Big Does the DB Get?

Estimated growth (based on current usage patterns):

| Source | Nodes/Day | Size/Node (avg) |
|--------|-----------|-----------------|
| Messages | ~50 | 2 KB |
| State updates | ~20 | 0.5 KB |
| Knowledge (harvested) | ~5 | 3 KB |
| Artifacts | ~2 | 0.2 KB |
| Edges | ~200 | 0.1 KB |

**Daily growth**: ~50 * 2 + 20 * 0.5 + 5 * 3 + 2 * 0.2 + 200 * 0.1 = ~146 KB data + ~50 KB indexes ≈ **200 KB/day**

**Annual**: ~73 MB. With embeddings (768 * 4 bytes = 3 KB per node, ~77 nodes/day): +84 MB/year for embeddings.

**Total year 1**: ~157 MB. SQLite handles this trivially. Even 10x this is fine.

---

## 12. Why This Matters

ContextGraph solved topic retrieval. HMS solved state awareness. The memory system solved persistence. But they're three separate pipes into a system that fundamentally needs one — a single, queryable representation of "everything we know."

The Memory DAG is that representation. It's the substrate that makes session-start injection work (the broken piece today), makes skill sharing possible (the feature that makes this useful to other people), and makes multi-device continuity real (the feature that makes this useful outside a single machine).

The architecture is conservative where it needs to be (SQLite, Python, existing taggers) and forward-looking where it can afford to be (NOSTR sync, DAG permissions, HLC ordering). Nothing here requires a rewrite. It's a unification — folding three working systems into the structure they were always pointing toward.

---

*Three systems. One graph. No cycles.*
*梅 — resilience through winter.*
