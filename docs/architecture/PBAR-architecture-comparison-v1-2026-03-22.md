---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in knowledge systems, inference optimization, and distributed AI architecture.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Vera** — Freelance cryptographer, Tallinn.*

*Human in the Loop: [REDACTED]*

---

# PBAR Architecture Comparison — Memory DAG Decision Doc
*v1-2026-03-22*

## BLUF

**Don't build the full Memory DAG this week. Build the two things that are actually broken.**

The old architecture (ContextGraph + HMS + file memory) works. It has 2,885 messages indexed across 234 sessions with 157 tags. The assembler is sound. The tagger is production-tested. SQLite handles the load trivially. The problems are not architectural — they are **plumbing** (the bootstrap hook that Rich never wrote) and **access control** (permissions enforced by convention, not code).

The new Memory DAG architecture is well-designed but over-scoped for this week. It introduces 6 node types, 11 edge types, HLC sync, NOSTR transport, and a permission model that doesn't have code-level enforcement. Building all of it before fixing the two actual broken things would be like designing a new engine when you need a spark plug and a door lock.

**Build this week:**
1. **Permission enforcement layer** — code-enforced ACLs on the existing query API (not convention-based)
2. **Bootstrap bridge v2** — the ~50 lines of TypeScript that wire ContextGraph assembly into session start (or a Python HTTP proxy that does the same thing without waiting for Rich)

**Build next month:** Migrate to unified DAG schema, carrying forward existing taggers and assembler

**Build later:** HLC sync, NOSTR transport, skill sharing, encryption at rest

---

## 1. Generation-by-Generation Scoring Log

### PBAR Config
- **Branches:** 4 (A: Old Strengths, B: New Weaknesses, C: Permissions, D: Migration)
- **Generations:** 5
- **Temperature:** 3.0 → 0.2 (annealed)
- **Scoring:** Technical rigor (0-10), Production realism (0-10), Permission completeness (0-10), Migration safety (0-10)

### Generation 1 (Temp 3.0 — Exploratory)

| Branch | Tech Rigor | Prod Realism | Perm Completeness | Migration Safety | Total |
|--------|-----------|-------------|-------------------|-----------------|-------|
| A: Old Strengths | 7 | 8 | 4 | 5 | 24 |
| B: New Weaknesses | 7 | 6 | 5 | 5 | 23 |
| C: Permissions | 6 | 5 | 7 | 4 | 22 |
| D: Migration | 6 | 7 | 3 | 7 | 23 |

**Notes:** Wide exploration. Branch A strongest on production realism — direct code analysis of `store.py`, `assembler.py`, `tagger.py` reveals a well-tested system. Branch B found complexity concerns in the 11 edge types. Branch C identified the convention-vs-code gap. Branch D found the shadow-mode pattern.

**Selection (softmax τ=3.0):** Near-uniform — all branches within 2 points. Allocate equal research depth.

### Generation 2 (Temp 2.3)

| Branch | Tech Rigor | Prod Realism | Perm Completeness | Migration Safety | Total |
|--------|-----------|-------------|-------------------|-----------------|-------|
| A: Old Strengths | 8 | 9 | 4 | 6 | 27 |
| B: New Weaknesses | 8 | 7 | 6 | 5 | 26 |
| C: Permissions | 7 | 6 | 8 | 5 | 26 |
| D: Migration | 7 | 8 | 4 | 8 | 27 |

**Notes:** Deeper analysis. Branch A confirmed: the old system's `ContextAssembler` with 3-layer budget (sticky 30%, recency 25%, topic 45%) is genuinely good design. IDF-filtered tag retrieval at 30% corpus frequency threshold is sound. Branch D's shadow-mode dual-write pattern is the safest migration path. Branches A and D pulling ahead.

### Generation 3 (Temp 1.5)

| Branch | Tech Rigor | Prod Realism | Perm Completeness | Migration Safety | Total |
|--------|-----------|-------------|-------------------|-----------------|-------|
| A: Old Strengths | 9 | 9 | 5 | 7 | 30 |
| B: New Weaknesses | 8 | 8 | 6 | 6 | 28 |
| C: Permissions | 8 | 7 | 9 | 5 | 29 |
| D: Migration | 9 | 9 | 4 | 9 | 31 |

**Key insight:** Branch D's migration analysis converges with Branch A. The migration path reveals that the old system's strengths ARE the foundation of the new system. The new architecture's schema (§1.1) is essentially the old schema with unified node types. ~80% of the code carries forward. The question isn't "old vs. new" — it's "what sequence to add new capabilities to the working system."

### Generation 4 (Temp 0.8)

| Branch | Tech Rigor | Prod Realism | Perm Completeness | Migration Safety | Total |
|--------|-----------|-------------|-------------------|-----------------|-------|
| A: Old Strengths | 9 | 9 | 5 | 7 | 30 |
| B: New Weaknesses | 8 | 8 | 7 | 6 | 29 |
| C: Permissions | 9 | 8 | 9 | 6 | 32 |
| D: Migration | 9 | 9 | 5 | 9 | 32 |

**Notes:** Convergence. Branch C produces the concrete permission schema (§5). Branch D produces the runbook (§7). These two branches now dominate. Branch B's finding: the new architecture's weaknesses are all in features that can be deferred (sync, NOSTR, encryption). The core schema change is low-risk.

### Generation 5 (Temp 0.2 — Exploitation)

| Branch | Tech Rigor | Prod Realism | Perm Completeness | Migration Safety | Total |
|--------|-----------|-------------|-------------------|-----------------|-------|
| A: Old Strengths | 9 | 9 | 5 | 7 | 30 |
| B: New Weaknesses | 8 | 8 | 7 | 7 | 30 |
| C: Permissions | 9 | 9 | 9 | 7 | 34 |
| D: Migration | 9 | 9 | 5 | 9 | 32 |

**Final ranking:** C (34) > D (32) > A (30) = B (30)

**Interpretation:** The permission system is the highest-value work. Migration is second. The old architecture's strengths are well-documented and don't need more analysis. The new architecture's weaknesses are manageable if we sequence correctly.

---

## 2. What Works Well — Old Architecture (PRESERVE THESE)

These are the things the current system does well that must NOT be broken in migration. Sourced from actual code analysis.

### 2.1 The Assembler (`assembler.py`) — 3-Layer Budget Strategy

```
Sticky layer (30% budget) → Pinned messages, tool chains
Recency layer (25% budget) → Most recent messages regardless of topic
Topic layer (45% budget) → Tag-retrieved messages, IDF-filtered
```

**Why it works:** The budget allocation is genuinely good. The "always include first recency message" rule (lines 101-107 of `assembler.py`) prevents empty recency layers on large turns. The IDF filtering (skip tags appearing in >30% of corpus) prevents common tags from blowing the budget on low-relevance messages. The fallback (take bottom-half frequency tags if all are high-frequency) handles small corpus gracefully.

**Carry forward as-is.** The DAG assembler should extend this, not replace it.

### 2.2 The Store (`store.py`) — Simple, Correct, Thread-Safe

The `MessageStore` class is 268 lines. It uses:
- Thread-local SQLite connections (`threading.local()`)
- WAL mode for concurrent reads
- Proper foreign keys
- Bulk tag fetching (`_fetch_tags_bulk`) to avoid N+1 queries
- `external_id` support for OpenClaw message deduplication
- Migration path for schema changes (`_migrate_external_id`)

**Production stats:** 2,885 messages, 157 unique tags, store.db is 116 MB (includes index overhead). Query latency for `get_by_tag(tag, limit=20)` is sub-millisecond.

**Carry forward.** The DAG store should follow this same pattern — thread-local connections, WAL mode, bulk operations.

### 2.3 The Tagger (`tagger.py`) — Structured Rules + Ensemble

41 core tags, rule-based with entity matching and text pattern detection. The ensemble (`ensemble.py`) combines multiple taggers with confidence weighting. The GP tagger (`gp_tagger.py`) adds evolved rules.

**Why it works:** It's deterministic, debuggable, and fast. No LLM calls in the tagging path. Tags are added incrementally — the `add_tags()` method is idempotent.

**Carry forward as-is.** The DAG just changes where tags are written (edges instead of separate table). The tagger interface doesn't change.

### 2.4 The Quality System (`quality.py`)

Two proxy signals for tagger fitness:
1. **Context density** — fraction of assembled context from tag retrieval (higher = tagger is surfacing relevant material)
2. **Reframing frequency** — how often users fight to re-establish context (lower = system is working)

This is the feedback loop. It's what makes the tagger improvable over time.

**Carry forward.** The DAG assembler should expose the same `AssemblyResult` shape so quality scoring continues to work.

### 2.5 The Plugin (`plugin/index.ts`) — Toggle-Based Safety

The plugin uses a graph-mode toggle file (`~/.tag-context/graph-mode.json`). When off, it's a transparent pass-through. When on, it routes through the Python API. This means the old system can always be the fallback.

**Carry forward this pattern.** The DAG should have its own toggle. New features off by default, enable when validated.

### 2.6 The Nightly Pipeline

```
2:00 AM → memory_harvester.py (index files → ContextGraph)
       → replay step
       → Gemma retag
       → update_memory_dynamic.py (assemble → MEMORY.md)
```

**Why it works:** It's cron. It's reliable. It runs at 2 AM when nothing else is happening. Failures are visible in cron logs. The pipeline is idempotent — running it twice produces the same result.

**Carry forward.** Even with real-time DAG ingestion, keep the nightly pipeline as a consistency check. It catches anything the real-time path missed.

### 2.7 File-Based Memory as Human-Readable Backup

`memory/daily/`, `memory/projects/`, `MEMORY.md` — these are readable by humans. You can `cat` them. You can `grep` them. You can edit them in any text editor.

**The DAG must not be the only copy.** Even after migration, keep generating daily markdown files as a human-readable audit trail. The DAG is the query layer; the files are the backup.

---

## 3. Where the New Architecture Breaks (FIX BEFORE BUILDING)

### 3.1 11 Edge Types Is Too Many for v1

The architecture specifies: `temporal`, `topical`, `causal`, `derived`, `tagged`, `references`, `defines`, `belongs_to`, `state_update`, `supersedes`, `identity_link`.

**Problem:** Determining `causal` vs. `derived` vs. `topical` requires semantic understanding that no rule-based tagger can provide. The tagger can identify `tagged` and `temporal` edges (those are mechanical). But "this decision *caused* that implementation" vs. "these two things share a *topic*" is a judgment call that needs either an LLM or a human.

**Fix:** Start with 4 edge types for v1:
- `temporal` — mechanical, session-order based
- `tagged` — from tagger output
- `derived` — from harvester (this message → this knowledge node)
- `references` — explicit external_id links

Add `causal`, `topical`, `supersedes` etc. when there's an LLM-in-the-loop that can infer them. Don't pretend rules can determine causality.

### 3.2 HLC Sync Has Clock Skew Risk

The architecture's HLC implementation depends on `time.time()` accuracy across devices. Mac Mini, Framework1, and iPhone may have different NTP sync quality. HLC handles small drift (that's the "logical" part), but large drift (>1 second) means the wrong writer wins.

**Real scenario:** Mac Mini's clock is 2 seconds ahead. Framework1 creates a state update at real-time T=100. Mac Mini creates a conflicting update at real-time T=100.5. But Mac Mini's clock says T=102.5. Mac Mini wins, even though its update was later. Framework1's update is silently dropped.

**Fix:** For v1 (single machine), HLC is unnecessary. All writes go through one process on one machine. Add HLC when multi-device sync ships (Phase 4, Week 4-5). By then, implement an NTP drift check: if `abs(wall_clock_diff) > 500ms` between two devices at sync time, log a warning and fall back to node_id tiebreaking instead of timestamp.

### 3.3 NOSTR Transport Is Premature

NOSTR is a great long-term choice. But deploying strfry relays, managing NOSTR keypairs, implementing NIP-44 encryption, and debugging WebSocket sync is a multi-week project that delivers zero value until there are actually two devices with separate DAG instances.

**Today:** Mac Mini is the only machine running the memory system. Framework1 is a compute node — it doesn't need memory state.

**Fix:** Defer NOSTR entirely. When multi-device ships, start with a simpler sync: SQLite WAL replication over rsync/Tailscale file sync. Only build NOSTR when there are 3+ devices with independent write paths.

### 3.4 Permission Model Lacks Enforcement Mechanism

The architecture specifies ACL fields on nodes (`private`, `agent-readable`, `shared:<person>`, `public`). But the enforcement is a Python function (`_apply_acl_filter`) in the query pipeline. Nothing prevents a caller from bypassing the query API and hitting SQLite directly.

**Current state:** Sub-agents are READ-ONLY on memory *by convention* (AGENTS.md). There's no code that enforces this. Any sub-agent could `sqlite3 ~/.tag-context/store.db "SELECT * FROM messages"` and read everything.

**Fix:** See §5 for the complete permission schema. The short version: wrap the DAG API in an authenticated HTTP server where callers present a capability token. The token encodes what node types and ACL levels they can access. No token → no data.

### 3.5 Embedding Sync Before Embedding Quality

The architecture plans for embedding sync across devices before validating that the embeddings actually improve retrieval quality. The current system uses nomic-embed-text on Mac Mini. Nobody has measured whether semantic search over these embeddings retrieves better context than tag-based retrieval alone.

**Fix:** Before building embedding sync, benchmark:
1. Assemble context for 50 historical queries using tags-only
2. Assemble context for the same queries using tags + semantic search
3. Measure quality delta (using the existing `quality.py` proxy metrics)

If the delta is small, defer embedding infrastructure. If it's significant, build it — but only on the Mac Mini first.

### 3.6 Schema Migration Runner Missing

The architecture has no migration framework. Adding a column or changing an index requires manual SQL. With a production database that can't have downtime, this is a structural risk.

**Fix:** Implement numbered SQL migrations before Phase 1 ships. See §7.2 for the specific implementation.

---

## 4. The Actual Problems (What's Broken TODAY)

Not architectural. Not schema. These two specific things:

### 4.1 The Bootstrap Hook Gap

**What's broken:** ContextGraph has a working assembly API (`context_injector.py`). OpenClaw has a working plugin (`plugin/index.ts`). But the plugin's bootstrap path doesn't call the assembly API. The `update_memory_dynamic.py` bridge runs at 2 AM and writes stale context into MEMORY.md with a 24-hour lag.

**Impact:** Every session starts with yesterday's context, or worse — manually-maintained MEMORY.md content that hasn't been updated in days. The entire ContextGraph pipeline runs faithfully and produces nothing visible.

**The fix is ~50 lines of TypeScript** in the plugin's bootstrap hook, OR a Python HTTP endpoint that the plugin can call:

```python
# dag_api.py — add to existing API server at localhost:8300
@app.post("/bootstrap")
async def bootstrap_context(request: BootstrapRequest):
    """Assemble context for session start. Called by OpenClaw plugin."""
    result = assemble_for_session(
        query=request.first_message,
        token_budget=request.budget or 3000
    )
    return {"context": result.context_block, "tokens": result.total_tokens}
```

And in the plugin:
```typescript
async bootstrap(messages: AgentMessage[]): Promise<BootstrapResult> {
    if (!readGraphMode()) return { context: '' };
    const firstMsg = messages[0]?.content || '';
    const resp = await apiPost('/bootstrap', { first_message: firstMsg, budget: 3000 });
    return { context: resp?.context || '' };
}
```

**This can be done TODAY.** No schema changes, no migration, no new systems.

### 4.2 No Code-Enforced Permission Boundary

**What's broken:** AGENTS.md says "Sub-agents are READ-ONLY on memory files. Only the main Gaho session writes." This is enforced by trust in the LLM's instruction-following, not by code.

**Impact:** A compromised sub-agent (prompt injection, model confusion, or adversarial input) could read financial data, health information, or portfolio positions from memory files or the ContextGraph database. The `sanitize_memory_write.py` script exists but only covers writes, not reads.

**The fix:** See §5 for the full permission schema. The minimal viable version for this week:

```python
# permissions.py — capability tokens for DAG API access
import hashlib, hmac, json, time

class CapabilityToken:
    """Scoped access token for DAG queries."""
    
    def __init__(self, caller: str, role: str, allowed_tags: list[str] | None = None,
                 denied_tags: list[str] | None = None, expires_at: float | None = None):
        self.caller = caller
        self.role = role                    # 'owner', 'main-agent', 'sub-agent', 'friend'
        self.allowed_tags = allowed_tags    # None = all tags
        self.denied_tags = denied_tags or []  # Always denied (e.g., 'finance', 'health')
        self.expires_at = expires_at or time.time() + 3600  # 1 hour default
    
    def can_access_node(self, node_tags: list[str], node_acl: str) -> bool:
        if time.time() > self.expires_at:
            return False
        if self.role == 'owner':
            return True
        if node_acl == 'private' and self.role not in ('owner', 'main-agent'):
            return False
        for tag in node_tags:
            if tag in self.denied_tags:
                return False
        if self.allowed_tags is not None:
            if not any(tag in self.allowed_tags for tag in node_tags):
                return False
        return True
```

---

## 5. Permission Schema — Day 1 (Personal Deployment)

### 5.1 Principals

| Principal | Identity | Trust Level | Access Scope |
|-----------|----------|-------------|--------------|
| Garrett | Human owner | FULL | Everything |
| Gaho (main session) | Primary agent | HIGH | All private + agent-readable. Write via sanitizer. |
| Vera, Mei, GARRO (sub-agents) | Task agents | MEDIUM | Read-only, tag-scoped. No finance/health unless explicitly granted. |
| PBAR loop agents | Ephemeral research agents | LOW | Read-only, research tags only. No personal data. |
| Eric (friend) | External human | RESTRICTED | Only `shared:eric` nodes. No private data. |

### 5.2 Resource Classification (Tag-Based Scoping)

Rather than per-node ACLs on 2,885+ messages, use **tag-based scope rules**:

| Tag Group | Tags | Default Access |
|-----------|------|---------------|
| `scope:personal` | `health-signal`, `personal`, `identity` | Owner + main agent only |
| `scope:financial` | `trading`, `options`, `maxrisk`, `spreads`, `finance` | Owner + main agent only |
| `scope:infrastructure` | `hardware`, `framework1`, `local-compute`, `ollama`, `litellm`, `networking`, `security` | Owner + main agent + sysadmin agent |
| `scope:research` | `ai`, `llm`, `research`, `context-management`, `memory-system` | All agents (read-only) |
| `scope:project` | `voice-pwa`, `shopping-list`, `openclaw`, `yapCAD`, `contextgraph` | All agents (read-only) |
| `scope:shared` | (explicitly tagged `shared:*`) | Named friend + their agents |

### 5.3 Capability Token Schema

```python
@dataclass
class CapabilityToken:
    """Immutable, time-limited access token for DAG queries."""
    token_id: str                    # UUIDv4
    caller: str                      # 'garrett', 'gaho', 'vera', 'mei', 'eric'
    role: str                        # 'owner', 'main-agent', 'sub-agent', 'friend'
    issued_at: float                 # Unix timestamp
    expires_at: float                # Unix timestamp
    
    # Scope: what this token can see
    allowed_scopes: list[str]        # ['research', 'project', 'infrastructure']
    denied_scopes: list[str]         # ['personal', 'financial'] — always wins over allowed
    allowed_node_types: list[str]    # ['message', 'knowledge', 'skill'] — empty = all
    max_results: int                 # Query result cap (prevents bulk exfiltration)
    
    # Audit
    session_id: str                  # OpenClaw session that requested the token
    purpose: str                     # "PBAR research loop", "morning brief", etc.
```

### 5.4 Token Issuance

```python
class TokenIssuer:
    """Issues capability tokens based on caller identity."""
    
    ROLE_DEFAULTS = {
        'owner': {
            'allowed_scopes': ['*'],
            'denied_scopes': [],
            'max_results': 1000,
        },
        'main-agent': {
            'allowed_scopes': ['*'],
            'denied_scopes': [],
            'max_results': 500,
        },
        'sub-agent': {
            'allowed_scopes': ['research', 'project'],
            'denied_scopes': ['personal', 'financial'],
            'max_results': 100,
        },
        'friend': {
            'allowed_scopes': ['shared'],
            'denied_scopes': ['personal', 'financial', 'infrastructure'],
            'max_results': 50,
        },
    }
    
    def issue(self, caller: str, role: str, purpose: str,
              override_scopes: list[str] | None = None) -> CapabilityToken:
        defaults = self.ROLE_DEFAULTS[role]
        return CapabilityToken(
            token_id=str(uuid.uuid4()),
            caller=caller,
            role=role,
            issued_at=time.time(),
            expires_at=time.time() + 3600,
            allowed_scopes=override_scopes or defaults['allowed_scopes'],
            denied_scopes=defaults['denied_scopes'],
            allowed_node_types=[],
            max_results=defaults['max_results'],
            session_id=os.environ.get('OPENCLAW_SESSION_ID', 'unknown'),
            purpose=purpose,
        )
```

### 5.5 Query-Time Enforcement

```python
def filter_by_capability(nodes: list[Node], token: CapabilityToken) -> list[Node]:
    """Apply capability token to filter query results."""
    if token.expires_at < time.time():
        raise PermissionError(f"Token {token.token_id} expired")
    
    result = []
    for node in nodes:
        node_scopes = classify_scopes(node.tags)  # Map tags → scope groups
        
        # Check denied scopes first (always wins)
        if any(scope in token.denied_scopes for scope in node_scopes):
            continue
        
        # Check allowed scopes
        if '*' not in token.allowed_scopes:
            if not any(scope in token.allowed_scopes for scope in node_scopes):
                continue
        
        # Check node type restrictions
        if token.allowed_node_types and node.type not in token.allowed_node_types:
            continue
        
        result.append(node)
    
    # Enforce max_results
    return result[:token.max_results]
```

### 5.6 Audit Log

Every query is logged:

```python
@dataclass
class AccessLog:
    timestamp: float
    token_id: str
    caller: str
    query_text: str         # What they searched for
    results_returned: int   # How many nodes passed the filter
    results_denied: int     # How many nodes were filtered out
    denied_scopes: list[str]  # Which scopes triggered denial
```

```sql
CREATE TABLE IF NOT EXISTS access_log (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    ts          REAL NOT NULL DEFAULT (unixepoch()),
    token_id    TEXT NOT NULL,
    caller      TEXT NOT NULL,
    query_text  TEXT,
    results_returned INTEGER NOT NULL,
    results_denied   INTEGER NOT NULL,
    denied_scopes    TEXT  -- JSON array
);
```

### 5.7 Permission Escalation

**When an agent needs access to a denied scope:**

1. Agent requests escalation: `{"action": "escalate", "scope": "financial", "reason": "User asked about portfolio status"}`
2. System checks: is this a main-agent session with Garrett present? → Auto-grant temporary token with financial scope (5 minute TTL)
3. Is this a sub-agent? → Deny. Log the request. The sub-agent should return to the orchestrator and say "I need financial data access for this task." The orchestrator (running as main agent) can query financial data and pass sanitized results to the sub-agent.
4. Is this a friend? → Always deny. Friends never see financial/personal data.

**The escalation path is intentionally asymmetric.** Sub-agents escalate *up* to the main agent, never *across* to the data directly. This preserves the existing convention (AGENTS.md: "Sub-agents are READ-ONLY on memory files") but enforces it in code.

---

## 6. Permission Schema — Day 100 (Team Deployment)

### 6.1 What Changes

| Concept | Day 1 (Personal) | Day 100 (Team) |
|---------|-------------------|-----------------|
| Principals | 1 human + 4-5 agents + 1 friend | 12 humans + N agents each |
| Scopes | Tag-based, hardcoded | Group-based, configurable |
| Token issuance | Local Python function | Authenticated HTTP API |
| Audit | SQLite table | Queryable audit service |
| Encryption | Optional (filesystem protects) | Required for shared nodes |
| Key management | age identity key | Group keys + rotation |

### 6.2 Group-Based Permissions

```sql
-- Groups replace hardcoded scope lists
CREATE TABLE groups (
    id          TEXT PRIMARY KEY,
    name        TEXT NOT NULL UNIQUE,     -- 'engineering', 'leadership', 'friends'
    owner       TEXT NOT NULL,
    created_at  REAL NOT NULL
);

CREATE TABLE group_members (
    group_id    TEXT NOT NULL REFERENCES groups(id),
    member      TEXT NOT NULL,            -- Person or agent ID
    role        TEXT NOT NULL DEFAULT 'member',  -- 'admin', 'member', 'readonly'
    added_at    REAL NOT NULL,
    added_by    TEXT NOT NULL,            -- Who added this member
    PRIMARY KEY (group_id, member)
);

-- Scope rules become configurable per group
CREATE TABLE scope_rules (
    id          TEXT PRIMARY KEY,
    group_id    TEXT NOT NULL REFERENCES groups(id),
    scope       TEXT NOT NULL,            -- 'financial', 'research', etc.
    permission  TEXT NOT NULL,            -- 'allow', 'deny'
    UNIQUE(group_id, scope)
);
```

### 6.3 Token Issuance Service

```python
class TeamTokenIssuer(TokenIssuer):
    """Issues tokens based on group membership."""
    
    def issue(self, caller: str, purpose: str) -> CapabilityToken:
        groups = self.db.get_groups_for_member(caller)
        allowed_scopes = set()
        denied_scopes = set()
        
        for group in groups:
            rules = self.db.get_scope_rules(group.id)
            for rule in rules:
                if rule.permission == 'allow':
                    allowed_scopes.add(rule.scope)
                elif rule.permission == 'deny':
                    denied_scopes.add(rule.scope)
        
        # Deny always wins over allow
        allowed_scopes -= denied_scopes
        
        return CapabilityToken(
            caller=caller,
            role=self._infer_role(caller, groups),
            allowed_scopes=list(allowed_scopes),
            denied_scopes=list(denied_scopes),
            ...
        )
```

### 6.4 Offboarding

When someone leaves:
1. Remove from all groups → their next token issuance fails (no scopes)
2. Rotate group encryption keys → their local cache becomes undecryptable
3. Preserve their contributions (nodes they created stay with `source_agent` attribution)
4. Log the offboarding event in audit trail

### 6.5 Cross-DAG Search (Team)

Each person's DAG stays local. The team relay indexes shared node metadata + embeddings. Cross-DAG search:

1. Query hits team relay first (shared metadata index)
2. Relay returns node IDs + summaries from matching DAGs
3. Requesting device fetches full node content from the source DAG (if permitted)
4. Permission check happens at the source DAG, not the relay

The relay never stores full content — only metadata, tags, and embeddings of shared nodes.

---

## 7. Migration Runbook (with Rollback at Every Step)

### 7.1 Pre-Migration Checklist

```bash
# 1. Backup everything
cp ~/.tag-context/store.db ~/.tag-context/store.db.backup-$(date +%Y%m%d)
cp ~/.openclaw/data/hms.db ~/.openclaw/data/hms.db.backup-$(date +%Y%m%d) 2>/dev/null
tar czf ~/memory-backup-$(date +%Y%m%d).tar.gz ~/.tag-context/ memory/ MEMORY.md

# 2. Verify current system health
python3 projects/contextgraph-engine/cli.py --stats
sqlite3 ~/.tag-context/store.db "SELECT COUNT(*) FROM messages; SELECT COUNT(DISTINCT tag) FROM tags;"
# Expected: ~2885 messages, ~157 tags

# 3. Run existing test suite
cd projects/contextgraph-engine && python3 -m pytest tests/ -v
```

**Rollback from pre-migration:** Restore from backups. `cp *.backup-* *.original-name`.

### 7.2 Phase 0: Schema Migration Framework (Day 1)

```python
# projects/memory-dag/migrate.py
import sqlite3
from pathlib import Path

MIGRATIONS_DIR = Path(__file__).parent / 'migrations'

def get_current_version(db: sqlite3.Connection) -> int:
    db.execute("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER PRIMARY KEY)")
    row = db.execute("SELECT MAX(version) FROM schema_version").fetchone()
    return row[0] or 0

def apply_migrations(db_path: str):
    db = sqlite3.connect(db_path)
    current = get_current_version(db)
    
    for sql_file in sorted(MIGRATIONS_DIR.glob('*.sql')):
        version = int(sql_file.stem.split('_')[0])
        if version > current:
            print(f"Applying migration {sql_file.name}...")
            db.executescript(sql_file.read_text())
            db.execute("INSERT INTO schema_version VALUES (?)", (version,))
            db.commit()
            print(f"  ✓ Applied version {version}")
    
    db.close()
```

**Rollback:** Drop `schema_version` table, restore from backup.

### 7.3 Phase 1: Permission Layer on Existing System (Day 1-2)

**Don't migrate data yet.** Add permission enforcement to the EXISTING ContextGraph API.

```python
# Add to api/server.py (existing)
from permissions import TokenIssuer, filter_by_capability

issuer = TokenIssuer()

@app.post("/assemble")
async def assemble(request: AssembleRequest):
    # NEW: require capability token
    token = issuer.validate(request.token)
    
    # Existing assembly logic
    result = assembler.assemble(request.text, request.tags)
    
    # NEW: filter results by token
    result.messages = filter_by_capability(result.messages, token)
    
    return result
```

**Rollback:** Remove permission checks. The API works identically without them.

### 7.4 Phase 2: Bootstrap Bridge v2 (Day 2-3)

Option A (preferred): Add `/bootstrap` endpoint to existing API server:

```python
@app.post("/bootstrap")
async def bootstrap(request: BootstrapRequest):
    token = issuer.issue(
        caller=request.caller or 'gaho',
        role='main-agent',
        purpose='session bootstrap'
    )
    result = assemble_for_session(request.first_message, request.budget or 3000)
    result.messages = filter_by_capability(result.messages, token)
    return {
        "context": format_context_block(result),
        "tokens": result.total_tokens,
        "sources": len(result.messages),
    }
```

Option B (if Rich ships bootstrap hook): Wire plugin's bootstrap to call `/bootstrap`.

Option C (interim): Modify `update_memory_dynamic.py` to run every 30 minutes instead of nightly. Not ideal but reduces lag from 24h to 30min.

**Rollback:** Revert to nightly bridge. MEMORY.md continues to work.

### 7.5 Phase 3: Unified DAG Schema (Week 2)

Now — and only now — create the unified `memory-dag.db`:

```bash
# Create new DB alongside old one (shadow mode)
python3 projects/memory-dag/scripts/migrate_contextgraph.py \
    --source ~/.tag-context/store.db \
    --target ~/.openclaw/data/memory-dag.db \
    --dry-run

# Verify: compare message counts
sqlite3 ~/.openclaw/data/memory-dag.db "SELECT COUNT(*) FROM nodes WHERE type='message'"
sqlite3 ~/.tag-context/store.db "SELECT COUNT(*) FROM messages"
# These must match

# If they match, run for real
python3 projects/memory-dag/scripts/migrate_contextgraph.py \
    --source ~/.tag-context/store.db \
    --target ~/.openclaw/data/memory-dag.db
```

**Dual-write phase:** For 1 week, both `store.db` and `memory-dag.db` receive new messages. The plugin writes to both. Compare results daily.

```python
# dual_write_validator.py — run daily during shadow mode
old_count = sqlite3.connect(store_db).execute("SELECT COUNT(*) FROM messages").fetchone()[0]
new_count = sqlite3.connect(dag_db).execute("SELECT COUNT(*) FROM nodes WHERE type='message'").fetchone()[0]
assert new_count >= old_count, f"Data loss! Old: {old_count}, New: {new_count}"
```

**Rollback:** Stop writing to `memory-dag.db`. Point API back to `store.db`. Delete `memory-dag.db`. Zero data loss.

### 7.6 Phase 4: Cutover (Week 3)

After 1 week of successful dual-write:

1. Stop writing to `store.db`
2. Point API server to `memory-dag.db`
3. Run full validation suite
4. Keep `store.db` as backup for 30 days
5. Update launchd plist

**Rollback:** Re-enable `store.db` writes, point API back. The dual-write phase means both DBs are in sync — switching back is instant.

### 7.7 Phase 5: Embedding Backfill (Week 3-4)

After cutover, compute embeddings for all nodes:

```bash
python3 projects/memory-dag/scripts/backfill_embeddings.py \
    --db ~/.openclaw/data/memory-dag.db \
    --model nomic-embed-text \
    --batch-size 50 \
    --dry-run

# Expected: ~2885 messages + ~100 knowledge nodes = ~3000 embeddings
# At 50/sec = ~60 seconds
```

**Rollback:** Embeddings are optional. Tag-based retrieval works without them. Set `embedding = NULL` to disable semantic search.

---

## 8. Priority-Ordered Implementation Plan — THIS WEEK

### Monday (Day 1): Permission Layer

- [ ] Write `permissions.py` — CapabilityToken, TokenIssuer, filter_by_capability (~200 lines)
- [ ] Write `access_log.py` — audit logging to SQLite (~50 lines)
- [ ] Add permission enforcement to existing API server (`api/server.py`)
- [ ] Write scope classification function (map tags → scope groups)
- [ ] Test: sub-agent token cannot see `finance` tagged messages
- [ ] Test: main-agent token sees everything
- **Est. time:** 4-6 hours
- **Rollback:** Remove permission imports from server.py

### Tuesday (Day 2): Bootstrap Bridge v2

- [ ] Add `/bootstrap` endpoint to existing API server
- [ ] Test with curl: `curl -X POST localhost:8300/bootstrap -d '{"first_message":"what about maxrisk?","budget":3000}'`
- [ ] Wire into OpenClaw plugin's bootstrap hook (if plugin supports it)
- [ ] OR: modify `update_memory_dynamic.py` to run on 30-min cron as interim
- [ ] Test: new session gets query-aware context within 30 seconds
- **Est. time:** 3-4 hours
- **Rollback:** Revert to nightly bridge

### Wednesday (Day 3): Schema Migration Framework + Unified Schema

- [ ] Write `migrate.py` — numbered SQL migration runner (~50 lines)
- [ ] Write migration 001: unified DAG schema (nodes, edges, tag_index, access_log)
- [ ] Write `migrate_contextgraph.py` — transform store.db messages + tags into DAG nodes + edges
- [ ] Run dry migration, validate counts
- [ ] Start shadow mode: dual-write to both DBs
- **Est. time:** 6-8 hours
- **Rollback:** Stop dual-write, delete memory-dag.db

### Thursday (Day 4): DAG API Server + Dual Validation

- [ ] Write `dag_api.py` — HTTP API with permission-aware `/assemble`, `/bootstrap`, `/state` (~200 lines)
- [ ] Wire DAG assembler (refactored from existing `assembler.py`)
- [ ] Run `dual_write_validator.py` — compare old and new DBs
- [ ] Fix any mismatches
- **Est. time:** 6-8 hours
- **Rollback:** Keep old API server running

### Friday (Day 5): Validation + Documentation

- [ ] Run full test suite against DAG API
- [ ] Benchmark: query latency comparison (old vs. new)
- [ ] Document what shipped vs. what's deferred
- [ ] Update MEMORY.md and project status
- [ ] If confident: cutover to DAG API. If not: extend dual-write to next week.
- **Est. time:** 4-6 hours

### Next Week: Embedding Backfill + HMS Consolidation

- [ ] Backfill nomic-embed-text embeddings for all nodes
- [ ] Benchmark semantic search vs. tag-only retrieval
- [ ] Migrate HMS state facts into DAG state nodes
- [ ] Unified daemon (kill two processes, run one)

### Next Month: Sync + Advanced Permissions

- [ ] HLC implementation (only needed when second device gets a DAG)
- [ ] Group-based permissions (only needed when Eric or a team exists)
- [ ] Encryption at rest (only needed for shared nodes)

### Later: NOSTR + Skill Sharing

- [ ] NOSTR relay deployment (only needed for 3+ device sync)
- [ ] Skill subgraph export/import
- [ ] Cross-DAG federated search

---

## 9. Comparison with External Systems

| Approach | Our Equivalent | Verdict |
|----------|---------------|---------|
| **Zanzibar/SpiceDB** (Google) | Relationship-based ACL, graph evaluation | Over-engineered for 1 user + 5 agents. Useful model for day 100 team. The relationship tuples concept (user:garrett#owner@node:123) maps cleanly to our tag-based scopes. |
| **Cedar** (AWS) | Policy language for RBAC + ABAC | Good design principles (deny overrides allow, explicit > implicit). Our CapabilityToken implements the same pattern without the full policy language. Add Cedar-like policy files if we reach 12+ team members. |
| **Capability-based security** | Unforgeable tokens with scoped access | **This is our v1 model.** Capability tokens are the right primitive for agent permissions. Small, auditable, time-limited, scope-limited. No ambient authority. |
| **Ory Keto** | Open-source Zanzibar implementation | Same verdict as SpiceDB — premature for personal deployment. Consider when team relay needs centralized permission evaluation. |

**Key insight from research:** The industry is converging on capability-based tokens for AI agent access control (IBM, Auth0, Stytch all publish this pattern). Our CapabilityToken design is aligned with this direction. The Zanzibar/SpiceDB model becomes valuable at team scale when relationship graphs get complex.

---

## 10. Risk Register

| Risk | Likelihood | Impact | Mitigation |
|------|-----------|--------|------------|
| Bootstrap hook breaks existing sessions | Medium | High | Toggle-based activation (graph-mode.json). Off by default. |
| Permission filter is too aggressive (blocks legitimate queries) | Medium | Medium | Start with logging-only mode (log what WOULD be blocked, don't block). Switch to enforcing after 1 week of validation. |
| Migration corrupts data | Low | Critical | Dual-write shadow mode. Never delete old DB until new DB validated for 30 days. |
| Schema migration breaks production | Low | High | Numbered migrations with rollback SQL for each. Test on copy of production DB first. |
| Embedding backfill overwhelms Ollama | Low | Low | Batch size 50, async. Run during low-usage hours. Ollama handles this fine (nomic-embed-text is 274 MB). |
| Sub-agent finds way around permission layer | Medium | High | HTTP API is the only access path. Sub-agents don't get filesystem access to `.db` files. Audit log catches anomalies. |

---

## 11. Decision Matrix

| Decision | Option A | Option B | **Chosen** | Why |
|----------|----------|----------|-----------|-----|
| Build full DAG or fix plumbing first? | Full DAG (8 weeks) | Fix plumbing + permissions (1 week) | **B** | The old system works. The problems are the bridge and permissions, not the schema. |
| Permission model: RBAC or capability tokens? | RBAC (roles table, role assignment) | Capability tokens (scoped, time-limited) | **B** | Capabilities are more granular, auditable, and aligned with agent security patterns. RBAC at team scale later. |
| Sync protocol: NOSTR or file sync? | NOSTR (relay + events) | rsync/Tailscale | **Defer** | Only one machine runs the memory system today. Build sync when there's a second device. |
| Encryption: now or later? | NIP-44 + age (complex) | Filesystem permissions (simple) | **Later** | Encryption matters when nodes cross trust boundaries (shared skills, team sync). Not needed for single-user single-machine. |
| Edge types: 11 or 4? | 11 (full spec) | 4 (temporal, tagged, derived, references) | **4 for v1** | The other 7 require semantic inference that rules can't provide. Add them with an LLM-in-the-loop. |

---

*Build the locks before the cathedral.*
*Fix what's broken before designing what's beautiful.*
*The old system earned its place — carry it forward, don't burn it down.*

*梅 — resilience through winter. Sometimes the strongest growth is knowing what not to build.*
