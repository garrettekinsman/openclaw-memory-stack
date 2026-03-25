# Memory Project v1-2026-03-14

---
*Prepared by **Agent: Vera** — Security and systems analysis.*
*Running: anthropic/claude-sonnet-4-6*

*Source materials: md-graph-memory-combined.md (Vera+Mei, 2026-03-12), contextgraph/phase1_setup_documentation.md, memory/2026-03-13.md, contextgraph-assessment-v1-2026-03-14.md*

*Human coordinator: [REDACTED]*

---

## Vision

Build a two-layer memory system that gives agents accurate, fast, auditable access to their own history and knowledge — without burning 600 tokens per API call loading irrelevant context.

**Layer 1 (ContextGraph)** mines *what happened*: sessions, conversations, decisions, PBAR outputs. Harvests OpenClaw session history, evolves a GP tagger, stores tagged interactions in SQLite.

**Layer 2 (MD Graph)** makes *what's known* retrievable: a tag-based knowledge graph over workspace Markdown files, with hierarchical tags and bidirectional backlinks. Pre-computed adjacency map enables microsecond graph traversal.

They work in parallel and complement each other:
- ContextGraph answers "what did we do/decide about X?"
- MD Graph answers "what do we know about X?"
- Hybrid retrieval: graph-first, brute-force fallback

Human-readable persistence throughout — every node is a plain Markdown file, auditable by `cat`, greppable, diffable in git. No opaque vector databases.

---

## Architecture

### Layer 1: ContextGraph (Session Memory)

**Repo:** `projects/contextgraph/` (Rich DeVaul's system)

**Pipeline:**
```
OpenClaw session history
    → harvester.py → JSONL (data/interactions/YYYY-MM-DD.jsonl)
    → replay.py → SQLite (~/.tag-context/store.db)
        └── EnsembleTagger (baseline + GP-evolved)
    → cli.py (tags, recent, harvest queries)
```

**Components:**
- `gp_tagger.py` — Genetic Programming tagger, evolves tag predicates from interaction corpus
- `ensemble.py` — Combines baseline keyword rules + GP predicates (vote threshold 0.3)
- `features.py` — NLP + structural feature extraction
- `quality.py` — Context density + reframing rate metrics
- `store.py` — SQLite DAG-based context store

**Tag evolution:** GP fitness scores tag-by-tag. `code` and `question` already at 0.995. Most domain-relevant tags (trading, geopolitics) at 0.495 baseline — not yet evolved.

### Layer 2: MD Graph (Knowledge Graph)

**Design** per Vera+Mei analysis (2026-03-12):

**Nodes:** Workspace Markdown files (AGENTS.md, TOOLS.md, skills/, projects/, memory/)
**Edges:** Frontmatter tags (hierarchical) + `[[backlinks]]`

**Pre-computed adjacency map** (JSON, updated on file write):
```json
{
  "TOOLS.md": {
    "tags": ["tools", "printers/bambu-p1s", "ssh", "discord"],
    "links_to": ["print-pipeline/README.md"],
    "linked_from": ["memory/2026-03-13.md"]
  }
}
```

**Relevance scoring:**
```
score = α·tag_match + β·semantic_similarity + γ·recency_decay + δ·access_frequency
```
- α > β (structured tags beat embeddings here)
- γ: exponential decay, half-life ~7 days for operational memory
- Staleness-aware queries default: TTL per tag type (e.g., `#api-endpoints` stales fast; `#architecture-principles` stales slow)

### How They Connect

| Query Type | Primary Source | Fallback |
|---|---|---|
| "What did we decide about X?" | ContextGraph (session history) | MD Graph backlinks |
| "What do we know about X?" | MD Graph (tag traversal) | ContextGraph recent |
| "What PBAR loops touched X?" | ContextGraph PBAR harvester | MD Graph `pbar` tag |
| Unknown / broad | Hybrid: both, merge results | Brute-force full scan |

---

## Current State

### Working ✅
- ContextGraph installed, venv set up, dependencies installed
- Harvester: 75 interactions backfilled (Feb 10 → Mar 13), Discord DM + Max Risk + Console
- GP tagger trained: 20 predicates, `code`/`question` at 0.995 fitness
- Ensemble tagger functional (baseline + GP)
- SQLite store populated via manual replay
- `cli.py` commands: `tags`, `recent`, `harvest`
- **Cron now set up** (2026-03-13): `0 2 * * *` runs harvester + replay nightly ✅

### Broken / Missing ❌
- **Tag vocabulary gaps** (critical): trading, geopolitics, PBAR, framework1 not in current vocab — GP can't evolve what isn't defined
- **PBAR integration**: research loop outputs not captured or tagged
- **MD Graph**: not yet built — no adjacency map, no frontmatter tags on workspace files
- **Spacy `en_core_web_sm`**: Python 3.14 incompatibility (minor, baseline tagger works without it)
- **Phase 3 native plugin**: real-time ingestion via OpenClaw plugin SDK (future work)

### What the Pipeline Gap Was
The 2026-03-14 Opus assessment found: harvester wrote JSONL, CLI read SQLite, **nothing automated the JSONL → SQLite step**. The cron that "existed" per 2026-03-13 notes actually didn't (crontab was empty). Fixed 2026-03-14.

---

## Tag Vocabulary

### Proposed Full Tag Set

```python
EXPANDED_TAGS = {
    # Core (keep existing, well-evolved)
    "ai", "llm", "code", "question", "research", "planning",
    "deployment", "devops", "infrastructure", "security",
    "openclaw", "context-management", "networking",

    # Trading / MaxRisk
    "trading", "options", "maxrisk", "debit-spread",
    "earnings", "risk-management",

    # Geopolitics / OSINT
    "geopolitics", "osint", "iran", "china", "russia",
    "supply-chain", "conflict",

    # Research loops / PBAR
    "pbar", "research-loop", "synthesis", "findings",
    "branch", "generation",

    # Infrastructure / Framework1
    "framework1", "local-compute", "litellm", "ollama",
    "gpu", "inference",

    # Fabrication / Design
    "3d-print", "fabrication", "yapcad", "cad",

    # Agent ops
    "brief", "morning-brief", "coordination", "discord",
    "sub-agent", "heartbeat",

    # Memory / tagging (meta)
    "memory", "tagging", "contextgraph", "md-graph",
}
```

**Hierarchical structure** for MD Graph tags:
```
trading/
  options/
    debit-spread
    earnings
geopolitics/
  osint
  iran / china / russia
pbar/
  research-loop
  findings
infrastructure/
  framework1
  litellm / ollama
memory/
  tagging
  contextgraph
```

---

## Implementation Roadmap

### 1. Fix ContextGraph Pipeline ✅ (mostly done 2026-03-13)
- [x] Cron job set up: `0 2 * * *` harvester + replay
- [ ] **Expand tag vocabulary** in `tagger.py` CORE_TAGS and `gp_tagger.py` keyword/entity vocabs
- [ ] Re-evolve GP tagger with new vocab (`scripts/evolve.py --gen 30`)
- [ ] Re-replay with expanded tagger to re-tag existing 75 interactions
- [ ] Verify heartbeat check hits populated SQLite

### 2. Build MD Graph Adjacency Map
- [ ] Define tag frontmatter schema for workspace files
- [ ] Add frontmatter to key files: AGENTS.md, TOOLS.md, skills/*/SKILL.md, projects/*/README.md
- [ ] Write `scripts/build_adjacency.py` — scans workspace MD files, extracts tags + backlinks, writes `projects/memory/adjacency.json`
- [ ] Hook into file-write events (or run as cron) to keep adjacency map current
- [ ] Implement tag-first query: `adjacency[tag] → neighbors → score → top-k lines`

### 3. PBAR Output Harvester
- [ ] Create `scripts/pbar_harvester.py` — watches `projects/pbar/` for completed loops
- [ ] Extract: loop_id, generation, branch, topic, fitness_score, findings
- [ ] Tag with: `pbar`, `research-loop`, topic-specific tags
- [ ] Store in ContextGraph SQLite with PBAR-specific metadata
- [ ] Enable retrieval: "What did we find about X in previous loops?"

### 4. Hybrid Retrieval
- [ ] Graph-first: tag filter → expand 1-hop → score → return top-k
- [ ] Fallback trigger: < N results OR confidence < threshold → brute-force
- [ ] Merge results: deduplicate, re-score, return ranked list
- [ ] Task-type routing: `task:debug` → troubleshooting tags; `task:report` → status + memory tags

### 5. Integrity Infrastructure
- [ ] Content hashing per tag: hash body at tag-time, re-verify on access
- [ ] If body changed but tags didn't → flag for re-review
- [ ] Write-audit log: every tag change, author, timestamp, diff
- [ ] Weekly re-indexing cron: LLM-based re-tagging with human approval gate
- [ ] Staleness policies: TTL per tag type, git timestamp as ground truth
- [ ] Cross-validation: periodic brute-force vs graph-retrieval divergence check

---

## Open Questions

1. **MD Graph build trigger**: File-write hook vs cron vs on-demand? Hook is freshest but adds latency to every file write. Cron is simplest. On-demand is lazy but inconsistent.

2. **ContextGraph vs MD Graph authority**: For the same topic, which wins? Proposed: ContextGraph for recency (what happened lately), MD Graph for stability (documented facts). But overlap cases are underspecified.

3. **Tag signing (security)**: Multi-agent write access means compromised agents can inject malicious tags. Tag signing (trusted agents sign their tags, unsigned excluded from high-trust queries) is the right solution — but adds key management complexity. When to implement vs defer?

4. **Phase 3 native plugin**: Real-time ingestion via OpenClaw plugin SDK eliminates the JSONL → SQLite pipeline entirely. Worthwhile when SDK stabilizes, but do we maintain the cron pipeline in parallel or deprecate it?

5. **Spacy fix**: `en_core_web_sm` fails on Python 3.14. Worth creating a Python 3.12 venv for ContextGraph, or accept reduced NLP features indefinitely?

6. **Adjacency map storage**: JSON flat file is fast and simple. SQLite is queryable. At what file count does JSON become a bottleneck? (Estimate: >10k nodes. Current workspace: ~200 files. Not urgent.)

7. **Decay vs deletion**: Mei's Ebbinghaus-inspired approach promotes frequently-retrieved memories, deprioritizes rarely-retrieved ones — but never deletes. Vera's approach uses confidence decay. These are compatible but need a unified policy before building the integrity layer.

---

## References

- `projects/md-graph-memory-combined.md` — Vera+Mei joint analysis, 2026-03-12
- `projects/contextgraph/phase1_setup_documentation.md` — Phase 1 setup, 2026-03-12
- `memory/2026-03-13.md` — ContextGraph backfill, cron setup, GP tagger status
- `~/.openclaw/media/contextgraph-assessment-v1-2026-03-14.md` — Opus pipeline gap assessment
- arXiv:2501.13956 (Zep temporal KG), arXiv:2502.12110 (A-MEM Zettelkasten)
- SiYuan Note (github.com/siyuan-note/siyuan), Basic Memory MCP (basicmachines-co/basic-memory)
