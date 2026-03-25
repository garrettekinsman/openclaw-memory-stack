---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in knowledge systems, inference optimization, and distributed AI architecture.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Gaho** — OpenClaw primary assistant.*
*Running: anthropic/claude-sonnet-4-6*

*Human in the Loop: [REDACTED]*

---

# ContextGraph + MemoryGraph: Architecture Proposal for Rich
*v1-2026-03-22*

## BLUF

We ran a PBAR loop comparing the current memory architecture against a proposed upgrade. **The current ContextGraph assembly is good — don't touch it.** Two things are broken: (1) sessions start with 24h-stale context because the bootstrap hook was never wired, and (2) permissions are enforced by LLM convention, not code. We're proposing a phased fix: plumbing this week (~250 lines), a new MemoryGraph for persistent knowledge in 2 weeks, and distributed/team scaling in month 2+. **We need your input on the bootstrap hook — where in OpenClaw's session lifecycle should `assemble_for_session()` be called?**

## Key Terms

- **PBAR**: Population-Based Annealed Research — 4 competing thesis branches, adversarial scoring, softmax selection with temperature annealing (3.0→0.2) across 5 generations. Evolutionary convergence on the strongest answer.
- **ContextGraph**: Tag-indexed message store with multi-layer context assembly (sticky/recency/topic budget layers). Currently deployed as an OpenClaw plugin. Stores 2,885 messages across 234 sessions with 157 tags.
- **MemoryGraph**: Proposed new system — persistent knowledge graph with typed nodes, real edges, and permission flags. Separate from but integrated with ContextGraph.

## What the PBAR Found

Full scoring log: `projects/memory-dag/PBAR-architecture-comparison-v1-2026-03-22.md`

1. **ContextGraph assembly works.** The 3-layer budget strategy (sticky 30% / recency 25% / topic 45%) with IDF-filtered tag retrieval is genuinely good. Retrieves 14.6 additional topically-relevant messages per query with 294 fewer tokens vs. sliding windows, validated across 812 interactions. Score: 8/10. **Don't redesign this.**
2. **The 24h lag is the #1 problem.** Nightly cron at 2 AM means sessions start with yesterday's knowledge. The fix is `assemble_for_session()` called at session start — ~50 lines of TypeScript in the bootstrap hook.
3. **Permissions are convention-only.** AGENTS.md says "sub-agents are READ-ONLY." Nothing enforces this. Any sub-agent can `sqlite3 store.db "SELECT * FROM messages"` and read everything — financial data, health signals, portfolio positions.
4. **The full DAG architecture is over-scoped for this week** but correct long-term (distributed, permissioned, team-ready). Sequence matters.

## The Two Systems

### ContextGraph — Conversational Context (EXISTS, WORKS)

Stores message/response pairs with tags. Assembles context using recency + topic layers. The assembler, tagger, and store are production-tested. **What needs to change:** real-time ingest instead of nightly cron. Summarize conversations as they happen using gpt-oss:20b on Framework1 (`http://<FRAMEWORK1_TAILSCALE>:11434`), not a daily harvest at 2 AM.

### MemoryGraph — Persistent Knowledge (PROPOSED, NEW)

A queryable graph of distilled facts, decisions, skills, contacts, and state. **Not raw conversations.** Currently, knowledge lives in flat markdown files (`memory/daily/`, `memory/projects/`, `MEMORY.md`). Retrieval via `memory_search` uses nomic-embed-text embeddings but returns irrelevant results — "how do I use the printer?" retrieves random daily log mentions instead of consolidated printer knowledge.

MemoryGraph fixes this with:
- **Node types**: `skill`, `decision`, `contact`, `state`, `artifact`
- **Edge types** (4, mechanically determinable): `temporal`, `derived-from`, `supersedes`, `tagged-with`
- **Permission flags**: `private`, `agent-readable`, `shared:<principal>`, `public` — enforced at the query layer with capability tokens

## Proposed Phases

### Phase 1: Fix the Plumbing (this week, ~250 lines)

1. **Bootstrap hook** — Plugin calls `assemble_for_session(query)` at session start. This is the single highest-value change. **Rich, this is the part we need you for.** The Python API endpoint exists:
   ```python
   @app.post("/bootstrap")
   async def bootstrap(request):
       result = assemble_for_session(request.first_message, budget=3000)
       return {"context": result.context_block, "tokens": result.total_tokens}
   ```
   The plugin side is ~50 lines of TypeScript calling this endpoint.

2. **Real-time ingest** — Write to ContextGraph's `store.db` on every message turn, not nightly. Script exists (`scripts/live_ingest.py`).

3. **Real-time summarization** — After N turns (configurable), summarize via gpt-oss:20b on Framework1. Write the summary as a knowledge node. Replaces the daily harvest for active sessions.

### Phase 2: MemoryGraph (next 2 weeks)

Knowledge extraction from conversations into typed nodes in a separate SQLite DB. When a conversation produces durable knowledge (how to use a tool, a decision made, a contact learned), extract and store it as a graph node with edges back to source conversations.

### Phase 3: Scaling + Permissioned DAG (month 2+)

Per-user MemoryGraphs, shared subgraphs for skills/projects, group-based ACLs. HLC for ordering, NOSTR `kind:30078` as sync transport. Each device holds a partial replica.

## Scaling Analysis

From `projects/memory-dag/SCALABILITY-ANALYSIS-v1-2026-03-22.md`:

| Scale | Status | Notes |
|-------|--------|-------|
| Single user, 10 years | ✅ SQLite viable | 1.57 GB, ~281K nodes |
| Team of 12 | ✅ Works | Group-based ACLs, hub NOSTR relay |
| Team of 50+ | ⚠️ Relay → PostgreSQL | Needs ANN index, dedicated sync service |
| No Big Rewrite at any threshold | ✅ | Additive changes only |

## Comparison: Current vs. Proposed

| | Daily MD Files | ContextGraph + MemoryGraph |
|---|---|---|
| Retrieval | Embedding search on flat files — misses context | Tag-based + semantic, graph traversal |
| Latency | 24h lag (nightly cron) | Real-time (ingest on every turn) |
| Knowledge structure | Flat text, manually organized | Typed nodes with edges |
| Permissions | Convention-based ("please don't read this") | Code-enforced at query layer via capability tokens |
| Scaling | Files grow, search degrades | SQLite + indexes, 10+ years viable |
| Cross-session | File must be harvested first | Immediate via shared store.db |
| Skill retrieval | "How do I use the printer?" → random daily log mentions | → consolidated skill node with `derived-from` edges to source conversations |

## Questions for Rich

1. **Bootstrap hook placement** — Where in the OpenClaw session lifecycle should `assemble_for_session()` be called? The Python HTTP endpoint is ready at `localhost:8300/bootstrap`. We need the TypeScript hook in the plugin's bootstrap path that calls it with the first user message and injects the response into the system prompt.

2. **Plugin vs. core memory provider** — Is the ContextGraph plugin the right place for this, or should session-start context assembly be a core OpenClaw memory provider? A core provider would be cleaner (no HTTP hop, direct integration), but a plugin is shippable without waiting for a core change.

3. **Permission model** — Capability tokens at the query layer (our proposal: scoped, time-limited tokens that sub-agents present to the DAG API) vs. OpenClaw-level agent permissions (enforce at the session/plugin boundary)? The capability token approach is more granular but requires the DAG API to be the only access path. OpenClaw-level enforcement would be simpler but coarser.

## Files for GladOS

- `projects/memory-dag/PBAR-architecture-comparison-v1-2026-03-22.md` — full PBAR scoring log + migration runbook
- `projects/memory-dag/ARCHITECTURE-v1-2026-03-22.md` — complete DAG schema, query API, sync protocol
- `projects/memory-dag/SCALABILITY-ANALYSIS-v1-2026-03-22.md` — scaling analysis to team of 100+
- `projects/memory-dag/current-architecture-limitations-v1-2026-03-22.md` — honest assessment of current system
- `projects/contextgraph-engine/plugin/index.ts` — current plugin code

---

*The old system earned its place. We're not burning it down — we're wiring the last 50 lines that make it work, then building the knowledge layer on top.*
