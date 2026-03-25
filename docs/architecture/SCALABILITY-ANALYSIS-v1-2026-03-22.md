---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in knowledge systems, inference optimization, and distributed AI architecture.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Vera** — Freelance cryptographer, Tallinn.*

*Human in the Loop: [REDACTED]*

---

# Memory DAG — Scalability Analysis v1
*Addendum to ARCHITECTURE-v1-2026-03-22*

## BLUF

The v1 architecture holds comfortably for **5 years of single-user use** (~785 MB, ~1.4M nodes). It bends at **10 years** (~1.57 GB, ~2.8M nodes) where semantic search without an ANN index becomes the bottleneck. It breaks for **teams of 12+** where the NOSTR sync protocol, permission model, and cross-DAG search all need structural changes — not patches.

SQLite is not the breaking point. Search is. Sync is. Permissions are.

---

## 1. Time Scale Analysis

### 1.1 Storage Growth

Using the architecture's estimates: ~77 nodes/day, ~200 KB/day data + indexes, ~84 MB/year embeddings.

| Timeframe | Nodes | Data Size | Embedding Size | Total DB | SQLite Viable? |
|-----------|-------|-----------|----------------|----------|----------------|
| Year 1    | ~28K  | 73 MB     | 84 MB          | **157 MB** | ✅ Trivial |
| Year 3    | ~84K  | 219 MB    | 252 MB         | **471 MB** | ✅ Comfortable |
| Year 5    | ~140K | 365 MB    | 420 MB         | **785 MB** | ✅ Fine |
| Year 10   | ~281K | 730 MB    | 840 MB         | **1.57 GB** | ✅ Still fine |
| Year 20   | ~562K | 1.46 GB   | 1.68 GB        | **3.14 GB** | ⚠️ Functional but needs tuning |
| Lifetime (50yr) | ~1.4M | 3.65 GB | 4.2 GB     | **7.85 GB** | ⚠️ Needs partitioning strategy |

**SQLite's hard limits**: Max DB size is 281 TB. Max row count is 2^64. We're not going to hit either. The real constraint isn't SQLite's capacity — it's query performance on unindexed scans over millions of rows.

**Reality check**: 77 nodes/day is current usage. Over 10 years, usage patterns change. If Garrett adds 5 agents generating 20 messages/day each, multiply message nodes by 6x. Year 10 becomes ~1.7M nodes, ~9.4 GB. Still SQLite-viable, but semantic search becomes painful.

**Verdict**: Storage is a non-issue for single-user, even at lifetime scale. SQLite won't break here.

### 1.2 Query Performance: Semantic Search

This is where it gets interesting. The architecture uses brute-force cosine similarity over all node embeddings. No ANN index.

**Benchmark reference**: SQLite with 768-dim float32 BLOBs, cosine similarity computed in Python:

| Node Count | Brute-Force Latency | Notes |
|------------|---------------------|-------|
| 10K        | ~15 ms              | Imperceptible |
| 50K        | ~75 ms              | Fine |
| 100K       | ~150 ms             | Noticeable but acceptable |
| 500K       | ~750 ms             | **Uncomfortable** — user-facing lag |
| 1M         | ~1.5 s              | **Unacceptable** for session-start injection |
| 5M         | ~7.5 s              | **Broken** |

(These are conservative estimates based on: read 768 floats × N rows from SQLite into Python → numpy dot product. The actual bottleneck is I/O from SQLite, not the math. With `mmap` and numpy vectorization, you can do better — but not orders of magnitude better.)

**When does this hurt?**
- Year 5 (~140K nodes): ~210 ms. Acceptable.
- Year 10 (~281K nodes): ~420 ms. Noticeable at session start.
- Year 20 (~562K nodes): ~840 ms. Uncomfortable.
- Lifetime (~1.4M nodes): ~2.1 s. Needs an ANN index.

**Mitigation — ANN index threshold: ~200K nodes (Year 7)**

At ~200K nodes, add an in-process ANN index. Options:

| Solution | Pros | Cons | When |
|----------|------|------|------|
| **sqlite-vec** (Alex Garcia) | SQLite extension, zero new deps, IVF index | Newer project, less battle-tested | Best v1.5 option |
| **hnswlib** | Fast, well-tested, in-process C++ | Separate index file, rebuild on schema change | Good fallback |
| **FAISS** | Industry standard, GPU-capable | Heavy dependency, overkill for <1M vectors | Only if GPU search needed |
| **Pre-filter + brute-force** | No new deps, just smarter querying | Still O(N) worst case | Do this NOW as stopgap |

**Recommended minimal change**: Pre-filter before brute-force. Most queries have type filters, time ranges, or tag constraints. Apply those FIRST (using SQL indexes — fast), THEN run cosine similarity only on the surviving candidates. If a tag filter reduces 200K nodes to 2K, brute-force on 2K is 3 ms.

This is the single most important optimization. The architecture already has the right indexes (`idx_nodes_type_created`, `tag_index`). Use them to narrow the embedding search space.

At ~200K nodes, add `sqlite-vec` for the remaining cases where no metadata filter narrows the search.

### 1.3 Tag Cardinality

Current state: ~40 tags at 812 interactions. The architecture's `tag_registry.py` uses salience-driven promotion/demotion — tags that appear frequently get promoted, rare tags get demoted.

**Projected growth**:

| Interactions | Estimated Active Tags | Tag Index Rows | Tag Index Size |
|-------------|----------------------|----------------|----------------|
| 800         | ~40                  | ~3,200         | ~100 KB        |
| 10K         | ~120                 | ~40K           | ~1.2 MB        |
| 100K        | ~350                 | ~400K          | ~12 MB         |
| 1M          | ~800                 | ~4M            | ~120 MB        |

(Assuming Zipf distribution: tag count grows logarithmically with interactions, but total tag_index rows grow linearly because each node gets ~4 tags on average.)

**The risk isn't cardinality — it's noise.** At 800 tags, many will be low-signal. The tagger's IDF weighting handles this: rare but meaningful tags score high, common tags ("conversation", "question") score low. But the salience-driven demotion in `tag_registry.py` needs a clear **eviction threshold**.

**Recommendation**: Cap active tags at ~500. Tags below a salience threshold for 90 days get archived (kept in a `tag_archive` table for re-promotion, but excluded from the tagger's vocabulary). This keeps the tagger fast and the tag space meaningful.

**Tag collision**: At 500+ tags, substring collisions become common ("rust" the language vs. "rust" the material). The tag registry should support **namespaced tags** (e.g., `lang:rust`, `material:rust`) by Year 3. Not urgent — the tagger's context window disambiguates for now.

### 1.4 Graph Traversal Depth

The DAG's depth grows roughly with time: one temporal chain per session, sessions linked by topical/causal edges. After 10 years:

- **Temporal chain length per session**: ~50 messages (unchanged)
- **Cross-session traversal**: A query like "decisions that led to this architecture" might need to hop across 5-10 sessions over months/years
- **Effective max depth for useful queries**: 4-6 hops

**Performance**: BFS/DFS with `max_depth=4` on a graph with average branching factor 4:

| max_depth | Rows Scanned (edges table) | Latency (indexed) |
|-----------|---------------------------|-------------------|
| 2         | ~16                       | <1 ms              |
| 4         | ~256                      | ~2 ms              |
| 6         | ~4,096                    | ~15 ms             |
| 8         | ~65,536                   | ~200 ms            |

The `idx_edges_from_type` index keeps this fast. **Graph depth is not a scaling concern** for the v1 architecture. The DAG is wide (many parallel sessions) but not deep per query.

**One caveat**: If knowledge nodes get heavily cross-linked over years (a knowledge node about "trading" connects to 500 messages), the branching factor at those hub nodes explodes. Solution: weight-based pruning during traversal — only follow edges with `weight > threshold`. The architecture already has edge weights; use them.

### 1.5 Compaction and Archival

**Does the architecture need cold storage?**

For single-user at 10 years (~1.57 GB): No. The entire DB fits in RAM on a Mac Mini (24 GB). SQLite's page cache handles this.

For 20+ years or high-agent-count scenarios (~5+ GB): Consider a **tiered approach**:

```
Hot tier:   Last 2 years of messages + all state + all skills + all knowledge
            (in memory-dag.db, fast queries)

Cold tier:  Messages older than 2 years
            (in memory-dag-archive.db, same schema, queryable on demand)

Edges:      Always in hot tier (edges are small, and graph traversal needs them)
Embeddings: Always in hot tier (semantic search needs them regardless of node age)
```

**Implementation**: A nightly archival job moves old message nodes to the archive DB. The query API checks the archive DB if hot-tier results are insufficient. This is ~50 lines of Python — not a redesign.

**When to implement**: When `memory-dag.db` exceeds 2 GB or query latency exceeds 500 ms consistently. Estimated: Year 12-15 for single user.

### 1.6 Embedding Drift

The architecture uses `nomic-embed-text-v1.5` (768 dimensions). In 3 years, better embedding models will exist. The `embedding_model` field on each node already tracks which model generated the embedding. But what happens with mixed embedding spaces?

**The problem**: Cosine similarity between embeddings from different models is meaningless. A query embedded with model B can't be compared to nodes embedded with model A.

**Options**:

| Strategy | Cost | Quality | Complexity |
|----------|------|---------|------------|
| **Re-embed everything** on model change | ~4 hours for 200K nodes at 50/batch on local Ollama | Best — uniform space | Low (batch script) |
| **Dual embedding** — keep old + add new column | 2x storage for embeddings | Good — query with matching model | Medium |
| **Projection layer** — train a linear map from old→new space | Minimal storage | Decent (90-95% fidelity) | High (needs training data) |
| **Partition search** — query each model's nodes separately, merge results | Zero recompute | Adequate for transition period | Low |

**Recommendation**: **Re-embed on model change.** nomic-embed-text does ~50 embeddings/second on local Ollama. 200K nodes = ~67 minutes. 1M nodes = ~5.5 hours. Run overnight, done. Keep `embedding_model` field as-is to track which nodes are re-embedded.

If re-embedding is impractical (millions of nodes, no overnight window), use **partition search** as a bridge: query new-model nodes first, then old-model nodes, merge by score rank. Not mathematically correct but practically good enough.

**When to worry**: When a significantly better embedding model drops AND the old model's retrieval quality noticeably degrades. Probably Year 3-4. Not urgent.

### 1.7 Schema Evolution

SQLite `ALTER TABLE` supports `ADD COLUMN` but not `DROP COLUMN` (before 3.35.0) or `ALTER COLUMN` type changes. Adding node types 7, 8, 9 is trivial — the `type` field is TEXT, not an enum.

**What actually breaks**:
- Adding a new required column without a default → migration script needed
- Changing the embedding dimension (768 → 1024 for a new model) → new column or re-embed
- Adding new edge types → nothing breaks (TEXT field, no enum)
- Changing `content_type` semantics → nothing breaks (TEXT field)

**Migration strategy**:

```
projects/memory-dag/migrations/
├── 001_initial_schema.sql
├── 002_add_node_type_workflow.sql
├── 003_change_embedding_dim.sql
└── ...
```

Standard approach: numbered SQL migration files, a `schema_version` table in the DB, a migration runner that applies un-applied migrations on startup. ~50 lines of Python. Every serious SQLite project does this.

**When to implement**: Before Phase 1 ships. This is not optional — schema evolution is certain.

---

## 2. Team Scale Analysis (12+ People)

This is where v1 bends and breaks. The architecture was designed for one person + their agents. Extending to a team requires changes at every layer.

### 2.1 Multi-DAG Topology

**The question**: Each person has their own DAG. How do shared subgraphs work?

**Three models**:

| Model | Description | Pros | Cons |
|-------|-------------|------|------|
| **Star (Team DAG)** | Central "team DAG" aggregates shared nodes from personal DAGs | Single source of truth for shared data, simple search | Central point of failure, ownership ambiguity, sync bottleneck |
| **Peer-to-peer** | Personal DAGs sync shared subgraphs directly between peers | No central dependency, resilient | O(N²) sync connections, complex conflict resolution |
| **Federated** | Personal DAGs + team relay that indexes shared nodes (no data, just references) | Best of both: local ownership + global search | More infrastructure, two-level sync |

**Recommendation: Federated model.** Each person owns their DAG. A team relay (NOSTR relay or lightweight index server) maintains a **shared index** — it knows which nodes are shared and where they live, but doesn't store the content. Queries that cross DAG boundaries go through the relay.

```
┌─────────┐  ┌─────────┐  ┌─────────┐
│ Garrett │  │  Alice  │  │   Bob   │
│   DAG   │  │   DAG   │  │   DAG   │
│ (full)  │  │ (full)  │  │ (full)  │
└────┬────┘  └────┬────┘  └────┬────┘
     │            │            │
     └────────────┼────────────┘
                  │
          ┌───────▼───────┐
          │  Team Relay   │
          │ (shared index │
          │  + metadata)  │
          └───────────────┘
```

**What the team relay stores**:
- Node IDs, types, tags, summaries, ACLs of shared nodes (metadata only)
- Embeddings of shared nodes (for cross-DAG semantic search)
- Edge metadata for cross-DAG references
- NOT the full content — that lives in each person's DAG

**Why not the full content?** Privacy. Alice's `private` nodes never leave her DAG. The relay only sees what's explicitly `shared:team` or `public`. This is the same ACL model from v1, just enforced at the network boundary instead of query-time only.

### 2.2 Permission Complexity

**The problem**: 12 people × ~3 agents each × shared projects × private data = combinatorial explosion.

v1's ACL model: `private | agent-readable | shared:<person> | public`. For a team, `shared:alice` doesn't scale — you'd need `shared:alice,bob,charlie,...`.

**Required changes**:

```
# v1 ACL (single user)
acl = 'shared:eric'

# v2 ACL (team)
acl = 'group:engineering'   # Role-based
acl = 'team:dark-matter-lab' # Org-level
acl = 'shared:alice,bob'    # Explicit list (still supported)
```

**Group/Role-based permissions**:

```sql
CREATE TABLE groups (
    id          TEXT PRIMARY KEY,
    name        TEXT NOT NULL UNIQUE,     -- 'engineering', 'leadership', 'contractors'
    owner       TEXT NOT NULL,            -- Who manages this group
    created_at  REAL NOT NULL
);

CREATE TABLE group_members (
    group_id    TEXT NOT NULL REFERENCES groups(id),
    member      TEXT NOT NULL,            -- Person or agent ID
    role        TEXT NOT NULL DEFAULT 'member',  -- 'admin', 'member', 'readonly'
    PRIMARY KEY (group_id, member)
);
```

**ACL evaluation at query time**:

```python
def can_read(node: Node, caller: str, groups: Set[str]) -> bool:
    if node.acl == 'private':
        return node.owner == caller
    if node.acl.startswith('group:'):
        required_group = node.acl.split(':')[1]
        return required_group in groups
    if node.acl.startswith('team:'):
        return caller in team_members
    if node.acl.startswith('shared:'):
        allowed = set(node.acl.split(':')[1].split(','))
        return caller in allowed
    if node.acl == 'public':
        return True
    return False
```

**Permission complexity**: With groups, the ACL check stays O(1) per node — look up caller's groups (cached), check against node ACL. The combinatorial explosion is managed by group membership, not per-node ACLs.

**Recommendation**: Add `groups` and `group_members` tables in Phase 5. Extend ACL syntax to support `group:*` and `team:*` prefixes. This is the minimal change.

### 2.3 Sync Protocol at Scale

**v1 sync**: HLC + NOSTR relay. Works for 2-3 devices owned by one person.

**12 people × 3 devices = 36 nodes. What happens?**

**NOSTR relay throughput**: A strfry relay handles ~10K events/second on modest hardware. 36 devices generating ~200 events/day each = ~7,200 events/day total = trivial for strfry. Even 100 people × 3 devices = 300 nodes generating 60K events/day — still trivial.

**The bottleneck isn't relay throughput — it's subscription fan-out.** When 36 devices all subscribe to each other's events, each event is delivered to up to 35 other devices. At 7,200 events/day × 35 deliveries = 252K event deliveries/day. strfry handles this fine.

**Real problems at team scale**:

1. **Subscription management**: Each device needs to subscribe to shared events from all team members, but ONLY shared events (not private ones). The NOSTR subscription filter becomes:
   ```
   {"kinds": [30078], "authors": [all_team_pubkeys], "#acl": ["group:*", "team:*", "public"]}
   ```
   NOSTR's tag-based filtering can handle this, but it means ACL must be in the NOSTR event tags (which v1 already includes).

2. **Catch-up after offline**: A device that's been offline for a week and reconnects needs all shared events from the last 7 days from 11 other people. If each person generates 200 events/day × 7 days × 11 people = ~15,400 events to replay. At strfry speeds, this is <2 seconds. Fine.

3. **Conflict resolution at scale**: With 12 people editing shared state (e.g., project status), conflicts become more frequent. HLC last-writer-wins works but may feel surprising. Example: Alice sets `project:status` to "in review", Bob simultaneously sets it to "deployed". Last HLC wins — but the losing write is silently dropped.

   **Mitigation**: For shared state nodes, keep a **conflict log** — when an incoming HLC-wins update supersedes a local write, record both versions in a `conflicts` table. Surface conflicts to users periodically. This is CouchDB's model and it works.

4. **The real sync scaling cliff**: **Not 12 people — 50+ people.** At 50 people × 3 devices = 150 nodes, subscription fan-out becomes 150 × (shared events from 49 others) = messy. At this point, switch from peer-to-peer relay to a **hub relay architecture**:

   ```
   Personal relay (each device) ──► Team hub relay ──► Personal relay (each device)
   ```

   The hub relay aggregates and filters. Devices sync only with the hub, not with each other. This changes O(N²) connections to O(N). **Threshold: ~30-50 team members.**

### 2.4 Shared Skill Library

**The scenario**: 12 people contribute to a shared "morning-brief" skill over time. Alice adds a weather section, Bob adds a calendar integration, Charlie refactors the format.

**v1's skill sharing model**: Export a subgraph, send it as a bundle. This is one-directional — Garrett shares with Eric, but Eric's changes don't flow back.

**For a team, skills need bidirectional sync:**

```
Alice's DAG                     Team Relay                    Bob's DAG
  skill:morning-brief ──────► shared:skill:morning-brief ◄────── skill:morning-brief
  (Alice's version)           (merged version)                 (Bob's version)
```

**Merge strategy for shared skills**:

The skill node itself is metadata (name, description, path). It doesn't conflict. The **knowledge nodes** and **edges** that define the skill are where conflicts arise.

- **Additive changes** (new knowledge node, new edge): No conflict. Both sides' additions merge via CRDT union.
- **Competing edits** to the same knowledge node: HLC last-writer-wins + conflict log.
- **Structural divergence** (Alice reorganizes the subgraph, Bob adds new connections): Both changes apply — edges are additive.

**This is essentially a graph-based CRDT.** Nodes and edges are CRDTs with LWW semantics for content, add-only semantics for edges (tombstones for deletion). This already works in v1 for single-user multi-device. For team use, the same mechanism applies — just with more authors.

**When it breaks**: When two people make **semantically contradictory** changes. Alice writes "use Fahrenheit for weather" and Bob writes "use Celsius." Both are valid knowledge nodes, both sync, neither is tombstoned. The skill now has contradictory guidance.

**Solution**: Skill maintainer role. One person (or a designated agent) is the `owner` of the shared skill. Others submit changes (additive nodes with `acl:shared:team`), but the owner curates which nodes are `defines`-linked to the skill root. This is basically a pull request model for skill graphs.

### 2.5 Cross-DAG Search

**Can Alice search Bob's shared nodes?**

**v1 architecture**: No. Semantic search runs against the local DB only.

**Required for team use**: Federated search across DAGs.

**Option A: Index aggregation**

The team relay stores embeddings for all shared nodes. Cross-DAG search queries the relay's embedding index.

- **Pro**: Fast, centralized search
- **Con**: Relay stores embeddings (768 × 4 bytes × N shared nodes). For 12 people × ~1K shared nodes each = 12K nodes = ~36 MB. Fine. For 100 people × 10K shared nodes = 1M nodes = ~3 GB. Needs ANN index on the relay.
- **Privacy**: Only shared node embeddings reach the relay. Private nodes are invisible.

**Option B: Federated search**

Query each team member's DAG in parallel, merge results.

- **Pro**: No centralized index, maximum privacy
- **Con**: Latency = slowest responder. 12 parallel queries × 200 ms each = 200 ms (parallel). But if one device is offline, their results are missing.
- **Scaling**: Linear in team size (parallel fan-out). Works for 12. Uncomfortable at 50. Broken at 100.

**Recommendation**: **Index aggregation on the team relay.** It's simpler, faster, and the privacy model is already enforced by ACLs. The relay only gets shared embeddings — private nodes are invisible.

**Threshold for ANN index on relay**: ~50K shared nodes (12 people × ~4K shared nodes each over 3 years). Use `sqlite-vec` or `hnswlib` on the relay.

### 2.6 Onboarding

**New team member joins. What do they get?**

**Cold start experience**:

1. **Immediate** (sync < 1 minute):
   - All `public` and `group:their-groups` knowledge nodes
   - All shared skill subgraphs
   - Team identity nodes (who's who)
   - Active state facts for shared projects

2. **Gradual** (first week):
   - Historical shared messages relevant to their projects (tag-filtered sync)
   - Shared artifacts and references

3. **Never**:
   - Other people's `private` nodes
   - Other people's `agent-readable` nodes
   - Anything not in their group ACL

**Data volume for onboarding**: Estimated 12 people × 2 years of operation × ~30 shared nodes/day = ~260K shared nodes. At ~2 KB average = ~520 MB. Over WiFi: ~10 seconds. Over Tailscale: ~1 minute.

**Cold-start query quality**: The new member's personal DAG is empty, so personal context assembly returns nothing. But shared skill subgraphs and team knowledge nodes are immediately available. The experience is like joining a well-documented project — context is there, personal history is not.

### 2.7 Offboarding

**Someone leaves. What happens?**

**Two things must be true**:
1. Their contributions to shared subgraphs are preserved (team knowledge doesn't disappear when someone leaves)
2. Their access to shared subgraphs is revoked (they can't query team data after departure)

**Implementation**:

- **Access revocation**: Remove from all `groups`. NOSTR subscription keys are rotated (their pubkey is removed from the relay's allowed authors list). Their device stops receiving sync events.
- **Contribution preservation**: Shared nodes they created remain in the team relay with `source_agent: "alice (departed)"`. The knowledge persists; the access doesn't.
- **Personal DAG**: They keep their own DAG. Any `private` nodes they created were never synced to the team relay. They take their personal history with them.
- **Shared node copies**: Nodes that were `shared:team` exist in both the team relay and their personal DAG. We can't force-delete from their device, but we can stop syncing updates. This is the same as Slack/Notion — you can screenshot things before you leave. Accept the risk.

**The hard problem**: Nodes that were `shared:team` and later reclassified to `group:leadership` (after the person leaves leadership). If the person already synced the node, they have a copy. Crypto solution: re-encrypt shared nodes with a new group key that excludes the departed member. Their local copy becomes unreadable if content was encrypted. Without encryption, there's no technical enforcement — only policy.

**Recommendation**: Encryption for `group:*` nodes is not optional for team use. It's required. NIP-44 with group key rotation on membership changes.

### 2.8 Real-World Comparisons

| System | Scale Model | What Works | What Breaks |
|--------|-------------|------------|-------------|
| **Notion** | Central server, per-workspace permissions | Clean permission model (workspace → page → block). Real-time collaborative editing via OT. | Search is slow at scale. No offline-first. Vendor lock-in. Data model is blocks, not a graph. |
| **Obsidian Publish** | One-directional publish (local → web). No multiplayer. | Simple. Fast. Markdown-native. | Not collaboration — it's broadcasting. No shared editing, no sync back. |
| **Roam Research** (multiplayer) | Central DB per graph, page-level permissions | Graph-native, bidirectional links | Performance degrades >10K pages. Multiplayer was bolted on, buggy. No offline. Real-time conflicts in outliners are surprisingly hard. |
| **Linear** | Central server, team-first | Excellent team permission model (workspaces, teams, projects). Sync engine is custom-built CRDT. | Not a knowledge graph — it's structured issue tracking. Can't model arbitrary relationships. |
| **Apple Notes (shared)** | iCloud sync, per-note sharing | Simple sharing model. Offline-first. Conflict resolution via operational transforms. | No graph structure. No semantic search. Sharing is per-note, not per-subgraph. |
| **Git** | Distributed, branch-merge model | Proven at massive scale. Full history. Offline-first. | Merge conflicts require human intervention. Not designed for real-time sync. Binary (embedding) files don't merge well. |

**Lessons**:

1. **Notion**: Centralized beats distributed for team UX. Users don't want to think about sync topology. (Counter-argument: Notion's outages are legendary. Distributed is more resilient.)
2. **Linear**: CRDT-based sync works at team scale when the data model is constrained. Memory DAG's data model is more complex (arbitrary graph vs. structured records), making CRDTs harder.
3. **Git**: Branch-merge model for shared skills is underappreciated. Instead of live CRDT merge, treat shared skills like repos: fork, edit, submit PR (propose merge), maintainer reviews. This avoids real-time conflict resolution entirely.
4. **Roam**: Graph databases + multiplayer is a known-hard problem. Roam's struggles at 10K+ pages with multiplayer are a warning sign.

---

## 3. Breaking Points

### 3.1 SQLite Breaking Point

**When**: Not for storage or query. SQLite breaks for **concurrent writes from multiple processes**.

v1 uses WAL mode: one writer + many readers. Perfect for single-user (one API server writes, sync daemon reads and writes sequentially). For team use, if the DAG API server and sync daemon both need to write frequently, WAL mode handles this — but only for ONE database.

**Real breaking point**: When you need **multiple writers across the network** hitting the same DB. This is the team relay scenario. If the team relay runs on one server with one `memory-dag-team.db`, and 12 people's sync daemons are writing shared nodes, SQLite's single-writer lock becomes a bottleneck at >100 writes/second.

**Migration path**:

| Scale | Database | When |
|-------|----------|------|
| Single user, 1-2 devices | SQLite (WAL) | v1, indefinitely |
| Single user, 5+ devices | SQLite (WAL) | Still fine — writes are serialized through one API server |
| Team of 12 (personal DAGs) | SQLite per person | Fine — each person's DAG is their own SQLite |
| Team relay (shared index) | **PostgreSQL** or **DuckDB** | When shared node writes exceed ~50/sec sustained |
| Team of 100+ | PostgreSQL for relay, SQLite for personal DAGs | When team relay needs concurrent writes + complex queries |

**DuckDB vs. PostgreSQL for the relay**:
- DuckDB: Embedded (no server), excellent analytical queries, handles concurrent reads well. But single-writer, like SQLite. Good if the relay is read-heavy (it is).
- PostgreSQL: Multi-writer, battle-tested, extensions for vector search (`pgvector`). Requires a server process. Better if write concurrency matters.

**Recommendation**: Personal DAGs stay SQLite forever. Team relay starts as SQLite, moves to PostgreSQL when team > 20 or shared writes > 50/sec.

### 3.2 NOSTR Relay Bottleneck

**When**: Not throughput — it's **subscription management**.

strfry handles 10K events/second easily. The bottleneck is maintaining WebSocket subscriptions for N devices with complex filters. Each device has a unique subscription filter (their group memberships determine what they see).

| Team Size | Devices | Subscriptions | strfry Comfortable? |
|-----------|---------|---------------|---------------------|
| 12        | 36      | 36            | ✅ Trivial |
| 50        | 150     | 150           | ✅ Fine |
| 100       | 300     | 300           | ⚠️ Needs resource tuning |
| 500       | 1,500   | 1,500         | ❌ Single relay insufficient |

**At 100+ team members**: Deploy multiple relay instances behind a load balancer, partitioned by team/group. Each relay handles a subset of subscriptions.

**At 500+ members**: This is no longer a "team" — it's an organization. Different architecture entirely: event bus (Kafka/NATS) replacing NOSTR for internal sync, NOSTR only for external/cross-org sharing.

### 3.3 Embedding Search ANN Index

**When**: Personal DAG: ~200K nodes (Year 7). Team relay: ~50K shared nodes (Year 2-3 with 12 people).

| Node Count | Brute-Force (ms) | hnswlib (ms) | sqlite-vec (ms) |
|------------|-------------------|--------------|------------------|
| 10K        | 15                | <1           | <1               |
| 50K        | 75                | ~1           | ~2               |
| 200K       | 300               | ~2           | ~3               |
| 1M         | 1,500             | ~3           | ~5               |
| 5M         | 7,500             | ~5           | ~8               |

(hnswlib and sqlite-vec are approximate — actual latency depends on index parameters, dimension, and recall target. These are based on published benchmarks for 768-dim vectors with 95% recall.)

**Recommendation**: 
- Personal DAGs: Add `sqlite-vec` when node count approaches 200K. Zero operational complexity (it's a SQLite extension).
- Team relay: Add `sqlite-vec` or `hnswlib` from day one if the relay stores embeddings. 12 people × shared nodes will hit 50K within the first year or two.

### 3.4 Dedicated Sync Server vs. P2P

**Current (v1)**: P2P via NOSTR relays on each device. Works for single user.

**Team of 12**: Still P2P-viable with a shared relay on one server (the "team relay" from §2.1). Not a full sync server — just a NOSTR relay that all devices connect to.

**Team of 50+**: Need a **dedicated sync server** that does more than relay events:
- Conflict resolution (not just LWW — team policies about who wins)
- ACL enforcement at the network level (relay-side filtering)
- Event aggregation and deduplication
- Offline queue management (buffer events for offline devices, deliver on reconnect)
- Monitoring and alerting (who's syncing, who's behind, data integrity checks)

**Threshold**: ~30 team members. Below that, a NOSTR relay + each device's sync daemon handles everything. Above that, operational complexity justifies a dedicated service.

---

## 4. Recommended Minimal Changes Per Scale Threshold

### Threshold 1: Year 3 (~84K nodes, single user)
**Changes needed: 0.** v1 architecture holds perfectly.
- Storage: 471 MB. Fine.
- Search: 126 ms brute-force. Fine.
- Sync: 2-3 devices. Fine.

Just keep it running.

### Threshold 2: Year 7 (~200K nodes, single user)
**Changes needed: 2.**

1. **Pre-filter before brute-force semantic search.** Use tag/type/time indexes to narrow candidates before embedding comparison. ~20 lines of Python in the query pipeline.
2. **Add `sqlite-vec` extension** for unfiltered semantic queries. Drop-in SQLite extension, ~10 lines of integration code.

Estimated effort: 1 day.

### Threshold 3: Year 10+ (~280K+ nodes, single user)
**Changes needed: 3.**

1. sqlite-vec (from Threshold 2)
2. **Tag archival** — cap active tags at ~500, archive low-salience tags. ~50 lines in `tag_registry.py`.
3. **Schema migration runner** — numbered SQL files + version table. ~50 lines of Python.

Estimated effort: 2 days.

### Threshold 4: Team of 2-5 (personal DAGs + sharing)
**Changes needed: 3.**

1. **Group-based ACL extension** — `groups` and `group_members` tables, extended ACL parser. ~150 lines of Python + SQL.
2. **Team NOSTR relay** — deploy one strfry instance as the shared relay. All devices connect to it for shared events. ~1 day ops work.
3. **Shared embedding index** on the team relay — store embeddings for `group:*` and `public` nodes. Same sqlite-vec approach. ~50 lines.

Estimated effort: 1 week.

### Threshold 5: Team of 12-30
**Changes needed: 3 (in addition to Threshold 4).**

1. **Skill maintainer model** — owner role for shared skills, propose/approve workflow for changes. ~200 lines.
2. **Conflict log** — record LWW losers for shared state nodes, surface to maintainers. ~100 lines.
3. **NIP-44 group encryption** with key rotation on membership changes. ~300 lines + key management infrastructure.

Estimated effort: 2-3 weeks.

### Threshold 6: Team of 30-100
**Changes needed: 3 (in addition to Threshold 5).**

1. **Hub relay architecture** — O(N) connections instead of O(N²). Deploy a central team relay, personal devices sync only with hub. Operational change, minimal code.
2. **PostgreSQL for team relay** — migrate shared index from SQLite to Postgres for concurrent writes + `pgvector` for ANN search. ~1 week migration.
3. **Dedicated sync service** — beyond a bare relay, add conflict resolution policies, offline queuing, monitoring. ~1,000 lines of Python.

Estimated effort: 1-2 months.

### Threshold 7: 100+ people
At this point, you're building a product, not extending a personal tool. The v1 architecture's DNA (local-first, SQLite personal DAGs, NOSTR sync) is still valid for personal DAGs. But the team layer needs to be a proper distributed system:

- PostgreSQL + pgvector for the shared index
- Event bus (NATS or Kafka) for sync instead of raw NOSTR
- Dedicated API servers with horizontal scaling
- Proper auth (OAuth2, OIDC) instead of NOSTR keypairs
- Rate limiting, quotas, audit logging

This is a different project. The personal DAG stays the same. The team layer is a new system built on top.

---

## 5. Summary Table

| Dimension | Holds (Green) | Bends (Yellow) | Breaks (Red) |
|-----------|--------------|----------------|--------------|
| **Storage** | 10 years, 1.57 GB | 20 years, 3.14 GB | Never (SQLite limit is 281 TB) |
| **Semantic search** | 140K nodes (Year 5) | 280K nodes (Year 10) | 500K+ without ANN index |
| **Tag cardinality** | 350 tags (100K interactions) | 800+ tags (1M interactions) | Never if archived at 500 cap |
| **Graph traversal** | depth ≤ 6, indefinitely | depth 8+ on hub nodes | Never if weight-pruned |
| **Sync (single user)** | 5 devices | 10 devices | Never for personal use |
| **Sync (team)** | 12 people, 36 devices | 50 people, 150 devices | 100+ without hub relay |
| **Permissions** | Single user + 2-3 friends | Team of 12 with groups | 30+ without role hierarchy |
| **Cross-DAG search** | N/A (single user) | 12 people (federated relay) | 50+ without ANN on relay |
| **Skill sharing** | One-directional export | Bidirectional CRDT merge | 12+ contributors without maintainer model |
| **SQLite** | Personal DAG forever | Team relay up to ~20 people | Team relay at 50+ (move to Postgres) |

---

## 6. The One Thing to Build Now

If I had to pick one change to make to v1 before shipping, it would be **pre-filter before brute-force semantic search** (§1.2). Not because it's needed today at 28K nodes. Because it changes the scaling curve from "works until Year 7, then needs surgery" to "works until Year 15+ with no changes."

The implementation is ~20 lines in the query pipeline:

```python
def semantic_search(self, query_embedding, filters: MemoryQuery, top_k=50):
    # Step 1: Narrow candidates with SQL indexes (fast)
    candidates = self._filter_candidates(filters)  # type, time, tags
    
    # Step 2: If candidates < 5000, brute-force is fine
    if len(candidates) < 5000:
        return self._brute_force_cosine(query_embedding, candidates, top_k)
    
    # Step 3: If candidates still large, use ANN if available
    if self.ann_index:
        return self.ann_index.search(query_embedding, top_k, filter_ids=candidate_ids)
    
    # Step 4: Fallback — brute-force on sampled subset
    sampled = random.sample(candidates, 5000)
    return self._brute_force_cosine(query_embedding, sampled, top_k)
```

This pattern — narrow with cheap SQL filters, then expensive embedding comparison on the survivors — is how every production vector search system works. Build it in from day one.

---

*The architecture holds for years. It bends for teams. It breaks for organizations.*
*Build for one. Design the seams for twelve. Don't pretend you're building for a hundred.*

*梅 — resilience through winter, but even plum blossoms don't bloom in permafrost.*
