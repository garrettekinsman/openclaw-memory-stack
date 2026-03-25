---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Direct, technical, no wasted words.*
*Running: anthropic/claude-opus-4-6*

*Human coordinator: [REDACTED]*

---

# Tagging Strategy Memo: Can System A and System B Share a Tagger?

**v1-2026-03-16**

## BLUF

**No. Don't share the tagging engine.** Rich's GP tagger and your workspace files need different things at every layer: vocabulary, latency, input format, and evolution signal. Forcing them together saves nothing and breaks both. Use a lightweight hybrid for System B — rule-based path extraction + frontmatter as ground truth + cheap LLM backfill for untagged files.

---

## 1. Latency Mismatch — Yes, It's a Problem

Rich's GP tagger runs via `scripts/evolve.py` on a nightly batch. Tournament selection, crossover, mutation, fitness evaluation against quality metrics. This is fine for conversation pairs that don't need tags until the *next* context assembly.

Workspace files need tags **at write time or close to it.** When an agent writes `memory/2026-03-16.md`, the next `memory_search` call (potentially seconds later) should find it. Three latency tiers:

| Tier | Latency | Viable for System B? |
|------|---------|---------------------|
| Immediate (sub-second) | Tag on `fs.watch` event | ✅ Best UX. Rule-based tagger handles this trivially. |
| On-demand (query-time) | Tag lazily when searched | ✅ Acceptable. Adds ~50-200ms per untagged file on first query. |
| Nightly batch | Same as GP evolution cycle | ❌ Unacceptable. Agent writes a file at 10am, can't find it until tomorrow. |

Rich's tagger is structurally batch. Retrofitting it for sub-second response means stripping the GP loop and just running the *current best* evolved predicates — at which point you're not using GP anymore, you're using a frozen rule set. (Why import DEAP for that?)

---

## 2. Tag Vocabulary Mismatch — Fundamental, Not Fixable

Rich's `CORE_TAGS` (20 tags): `code`, `infrastructure`, `question`, `llm`, `debugging`, `planning`, etc. These describe **conversational intent** — what a message *is about* in the flow of dialogue.

Workspace files need **structural/hierarchical tags**: `memory/contacts`, `projects/maxrisk`, `skills/yapcad`, `architecture/joinery`, `agents/vera`. These describe **what a document is** in the knowledge graph.

The feature vectors are incompatible:
- GP tagger features (34-dim): token count, question marks, code blocks, URL count, named entities, keyword frequency. Optimized for short message pairs.
- Workspace file features: file path (strongest signal), frontmatter fields, heading structure, backlinks, file size, update frequency. A 500-line architecture spec and a 3-line daily log need completely different handling.

Could you evolve a *second* GP population with workspace-appropriate features and vocabulary? Technically yes. But the fitness signal is the killer problem — Rich's QualityAgent measures context density and reframing rate from live conversations. What's the equivalent fitness signal for workspace tagging? Human-authored frontmatter tags. And if you already have those as ground truth, you don't need GP to rediscover them. (GP is a search algorithm. Don't use it when you already have the answer key.)

---

## 3. What "Real-Time" Actually Means Here

~500 files. Most change rarely. Daily logs change daily. MEMORY.md changes weekly. This is not a high-throughput indexing problem.

**The math:** If 5-10 files change per day and tagging takes <100ms per file, total daily tagging cost is <1 second. You don't need GP evolution. You don't need a GPU. You need a `chokidar` watcher and a function.

For `memory_search` (embedding-based retrieval), tags serve as **pre-filters and boost signals**, not primary retrieval. The embeddings do the semantic heavy lifting. Tags just help narrow the search space and weight results. This further reduces the precision requirement on the tagger.

---

## 4. Recommended Approach for System B

**Hybrid tagger: rule-based path extraction + frontmatter ground truth + optional LLM backfill.**

### Layer 1: Path-derived tags (free, instant, ~80% coverage)
```
memory/2026-03-16.md        → ["memory", "daily-log"]
projects/maxrisk/trades.md  → ["projects", "maxrisk"]
skills/yapcad/SKILL.md      → ["skills", "yapcad"]
agents/vera.md              → ["agents", "vera"]
```
File path is the single strongest signal for workspace files. No ML required.

### Layer 2: Frontmatter tags (human-authored, highest quality)
```yaml
---
tags: [architecture, joinery, load-bearing]
---
```
Already exists in many files. Treat as ground truth. Override/supplement path-derived tags.

### Layer 3: LLM backfill (optional, for untagged files)
For files with no frontmatter tags and ambiguous paths, run a cheap LLM call (GPT-4o-mini, ~$0.0001/file) to suggest tags. Run on-demand or as a one-time batch. Not on every write — only when a file has zero tags and gets queried.

**Cost estimate for full backfill of 500 files:** ~$0.05 total. (Not a typo.)

### Implementation

```
fs.watch(workspace)
  → on file change:
    1. Extract path-derived tags (sync, <1ms)
    2. Parse frontmatter tags if present (sync, <5ms)
    3. Update tag index (SQLite or JSON, <10ms)
    4. If no tags at all → queue for LLM backfill (async, non-blocking)
  → feed updated tags to memory-core as metadata for embedding search
```

Total deps: `chokidar` (already in Node ecosystem), `gray-matter` (frontmatter parser), SQLite (already used by contextgraph). No DEAP, no spaCy, no GPU.

---

## 5. What Garrett Needs to Decide

1. **Embedding provider for memory-core:** Fix `node-llama-cpp` (local, free, slow) or switch to OpenAI embeddings (remote, ~$0.01/500 files, fast)? This is the actual blocker for `memory_search`, not tagging.

2. **Tag index format:** SQLite (consistent with contextgraph, queryable) or JSON (simpler, git-diffable)? I'd pick SQLite — it's already in the stack and handles concurrent access.

3. **LLM backfill budget:** Is $0.05 for a one-time full-workspace tag pass acceptable? (Rhetorical. Yes.)

4. **Integration point:** Should the tag index feed into `memory-core` as metadata filters, or should `memory_search` query it separately? Metadata filters on the embedding search is cleaner.

---

## Summary Table

| Dimension | Rich's GP Tagger (System A) | Recommended for System B |
|-----------|---------------------------|--------------------------|
| Input | Message/response pairs | Markdown files |
| Vocabulary | Conversational intent (20 flat tags) | Structural/hierarchical (path-based) |
| Latency | Nightly batch evolution | Sub-second on write |
| Fitness signal | Context density + reframing rate | Human frontmatter (ground truth) |
| Dependencies | DEAP, spaCy, SQLite, FastAPI | chokidar, gray-matter, SQLite |
| GPU required | No (but heavy CPU for evolution) | No |
| Shared engine? | ❌ Different problem domain | — |

**Bottom line:** Rich's GP tagger is genuinely clever engineering for evolving conversation-level tag predicates. It's the wrong tool for workspace file tagging, where file paths give you 80% of the answer for free and human frontmatter gives you the rest. Don't over-engineer this. Ship the simple thing.
