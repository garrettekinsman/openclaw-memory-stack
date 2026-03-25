---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in Chinese AI ecosystem, inference optimization, and memory architectures.*
*Running: anthropic/claude-sonnet-4-6*

*Human in the Loop: [REDACTED]*

---

# Current Memory Architecture — Limitations & Honest Assessment
*v1-2026-03-22*

## BLUF

The current architecture has **four hard scaling walls** that compound each other. ContextGraph is genuinely useful but the honest answer to "is it basically a vector store with tags" is: **yes, mostly** — and that's not necessarily bad. The DAG structure earns its keep in one specific place. Everything else is overhead on top of what a well-indexed SQLite + tag index is already doing.

---

## Part 1: Where the Current Architecture Doesn't Scale

### Wall 1: The 24-Hour Knowledge Lag

The nightly cron (2 AM) runs `memory_harvester.py → replay/retag → update_memory_dynamic.py`. This is the *only* path by which new information enters the system for the next session.

**Concrete failure mode:** Garrett decides at 3 PM to cancel the Mac Studio order. The evening session doesn't know this. The next morning's session does — barely — because the cron ran at 2 AM on the new daily log. Any session between 3 PM and 2 AM the next day can hallucinate the purchase status.

This isn't a ContextGraph problem. It's a pipeline problem. The fix exists (Rich's bootstrap hook, ~50 lines of TypeScript per `INTEGRATION.md`) but hasn't landed. Until it does, every session wakes up with yesterday's knowledge baked in via a static file write.

### Wall 2: MEMORY.md as a Flat Blob

MEMORY.md is the only file injected at session start. It's not queryable — it's read front-to-back, every session, regardless of what that session is about. 

Current behavior:
- Full file injected at bootstrap (or truncated by `bootstrapMaxChars` — already triggered: AGENTS.md was 25,593 chars → 18,110 injected, 29% removed)
- As it grows, the truncation window becomes the bottleneck. Important stuff at the bottom gets cut.
- Pruning is manual. Garrett or the agent trims it by hand when it gets too big.

**This is a scaling wall, not a rough edge.** A 50-session project produces 50 entries. At ~100 tokens each, that's 5,000 tokens before the agent has read a single word of conversation. The architecture assumes human curation scales with memory growth. It doesn't.

### Wall 3: Keyword Tagger Has No Semantic Reach

The v0 tagger (`tagger.py`) is a structured program of `_text_contains_any()` calls. Every rule is explicit string matching. This means:

- **"I'm heading to Tokyo"** → no tag. `location` isn't in CORE_TAGS. The word "Tokyo" doesn't match any rule predicate.
- **"The P1S is clogged again"** → no tag. The tagger has no rule for hardware-specific states.
- **"Rich asked for the integration by Friday"** → no tag. There's no `deadline` or `commitment` tag, and the rule engine can't infer one from context.

The GP-evolved tagger (`gp_tagger.py`) improves this within the existing tag vocabulary, but it's still bounded by whatever strings were used to evolve it. It can get *better at firing existing rules*, not at discovering new semantic categories.

The shadow evaluation shows 92.1% topic retrieval rate — but that's measuring whether *queries to known tags* return results, not whether *semantically meaningful events* are indexed. A 92% retrieval rate on a poorly-tagged corpus is worse than 70% retrieval on a well-tagged one.

### Wall 4: Sessions Are Informationally Isolated

Sub-agents (`Agent: Vera`, `Agent: Mei`, `Agent: GARRO`, etc.) are READ-ONLY on memory files by policy. This is correct security design. But it creates an information leak:

- Sub-agent discovers something important mid-task
- Sub-agent writes to `projects/` (allowed)
- Main session doesn't know until next harvest
- **Gap:** Important discoveries are sitting in project files for 24h before they're indexed

The write prohibition is right. The harvest latency is the problem. There's no push path from "sub-agent completed task" → "main session context updated." Everything is pull, nightly.

### Summary

| Failure mode | Root cause | Fix exists? |
|---|---|---|
| 24h knowledge lag | Static nightly pipeline | Yes — Rich's bootstrap hook |
| MEMORY.md bloat + truncation | Flat injection, no query | Yes — bootstrap hook replaces need |
| Keyword-only tagging | v0 tagger design | Partial — GP helps within vocab |
| Cross-session isolation | No push path | No — needs architectural change |

---

## Part 2: Is ContextGraph Just Basic Memory?

**Honest answer: mostly yes.**

Let's be precise about what ContextGraph *actually does* in `store.py` and `assembler.py`:

1. **Stores** `(user_text, assistant_text, tags, timestamp)` tuples in SQLite
2. **Retrieves** by tag match (`get_by_tag()`) + recency (`get_recent()`)
3. **Assembles** a context window from those two retrieval paths
4. **Indexes files** nightly via `memory_harvester.py`

That is: a document store with a tag index and a retrieval policy. No embedding, no vector similarity, no semantic search. The `nomic-embed-text` model on Mac Mini is wired in for a `memory_search` fallback elsewhere but **is not called by the ContextGraph assembler**. ContextGraph's retrieval is tag match only.

So the question "is this basically a vector store" is actually more damning than that: **it's a keyword-tag store**. It's not even doing semantic similarity.

### Where the DAG Structure Actually Earns Its Keep

One place: **the topic/recency split with deduplication**.

A naive memory system would do one of:
- Return the N most recent messages (linear window)
- Return the K most relevant messages (pure retrieval)

ContextGraph's assembler does both simultaneously, with IDF filtering to suppress over-generic tags, and deduplication to avoid wasting budget. The shadow evaluation measured this: 14.6 topic-retrieved messages per query that a linear window would never surface, in 294 fewer tokens.

That's real. The assembled context is genuinely more relevant than a sliding window for a 4k token budget. The DAG label is a misnomer for what the data structure actually is (it's a flat table with a multi-valued tag attribute), but the *assembly policy* is doing something a basic vector store retrieval call wouldn't do by default.

### What "DAG" Actually Means Here

Look at `store.py`. The data model is:
```sql
messages (id, session_id, user_id, timestamp, user_text, assistant_text, token_count)
tags (message_id, tag)   -- FK to messages
```

This is a flat normalized relational schema. The README calls it a DAG because messages are time-ordered and multi-tag membership creates overlapping "subgraphs" per topic. But there are no edges. There's no traversal. You cannot follow a chain of reasoning from message A through message B to message C. You can only retrieve messages that share a tag.

**Causal chains are not representable in this schema.** If understanding a project decision requires following: `[user asked about tradeoffs] → [agent analyzed options] → [user decided] → [agent implemented]`, ContextGraph can retrieve all four messages if they share tags, but cannot reconstruct the causal chain. You'd get them in timestamp order in the assembled context and hope the LLM re-infers the flow.

A *real* DAG-based memory system would have explicit edges: `message B was generated in response to message A`, `message C was influenced by decision D`. That's not here. The "DAG" is just "sorted by timestamp, filtered by tag."

### The Honest Verdict

| Claim | Reality |
|---|---|
| "Tag-based DAG" | Flat table + tag index. No edges, no traversal. |
| "Semantic retrieval" | Keyword/tag match only. No embeddings in the hot path. |
| "Context graph" | Assembly policy with recency+topic layers. The policy is good. |
| "Replaces vector store" | No — it's simpler. A vector store would be strictly more capable. |
| "Over-engineered for what it does" | For the *current* implementation: yes. |

---

## What This Means

**You are not overcomplicating this.** The current system is *under*-powered for its ambitions, not over-powered. The "DAG" framing created expectations the code doesn't meet. The *assembly policy* (recency + topic + IDF filtering + deduplication) is the actual valuable piece, and it could run on any store.

**What would actually scale:**
1. **Rich's bootstrap hook** — kills the 24h lag, makes MEMORY.md slimmable
2. **Embeddings in the hot path** — replace keyword matching with semantic similarity; "I'm going to Tokyo" starts generating location context
3. **Real edges** — if you want the DAG to mean something, add explicit message → message relationships with relationship types (`caused_by`, `resolved_by`, `references`)
4. **Push path for sub-agents** — a lightweight event bus so sub-agent completions can update a live context cache without waiting for nightly harvest

Without those, ContextGraph is a well-built keyword-tag store with a smart assembly policy. That's useful. It's just not what the README suggests it is.

---

*Agent: Mei out. Next sprint: either add embeddings to the hot path or admit we're using fancy vocabulary for `SELECT * FROM messages WHERE tag IN (?)`.*
