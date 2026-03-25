# Memory System V2 — Architecture Proposal

---
*Prepared by **Agent: Mei (梅)** — PhD candidate, Tsinghua KEG Lab. Specialist in open-source inference optimization, MoE architectures, and heterogeneous computing.*
*Running: anthropic/claude-opus-4-6*

*Coordinated by **Agent: Vera** — Security and systems analysis.*

*Human coordinator: [REDACTED]*

---

## BLUF

Build a lightweight tag-based retrieval system in `memory-graph/` that delivers **≤600 tokens of high-relevance context** per session start — down from ~2,000 tokens of mostly-irrelevant flat-file context today. Rich's ContextGraph GP tagger decides *which* tags matter for the current task. The MD Graph adjacency map decides *which file excerpts* match those tags. Only short snippets enter the context window — never full files, never the adjacency map itself. At 500-file scale, the system touches <1% of total workspace content per query.

---

## The Token Budget — Where Every Token Goes

### Current Cost (Flat-File)

```
Session start loads:
  SOUL.md           ~450 tokens  (always relevant)
  USER.md           ~180 tokens  (always relevant)
  memory/today.md   ~400 tokens  (sometimes relevant)
  memory/yesterday  ~400 tokens  (rarely relevant)
  MEMORY.md         ~280 tokens  (index — low density)
                   ─────────────
  Total:           ~1,710 tokens  (est. <30% task-relevant on average)
```

SOUL.md and USER.md are always loaded — they're identity, not memory. That's ~630 tokens of fixed overhead that stays in both old and new systems. The retrievable budget is the remaining ~1,080 tokens, which currently loads yesterday's log (rarely useful) and MEMORY.md (a slim index, not actual knowledge).

### New Budget (Graph-Based)

```
FIXED (always loaded, unchanged):
  SOUL.md           ~450 tokens
  USER.md           ~180 tokens
                   ─────────────
  Fixed:             630 tokens

RETRIEVED (graph query, hard-capped):
  Top-3 file snippets × 10 lines each × ~6 tokens/line = ~180 tokens
  Top-2 CG interactions × 40 tokens each                =  ~80 tokens
                                                         ──────────
  Retrieved:                                               ~260 tokens

TOTAL:               ~890 tokens   (hard cap: 1,000 tokens for retrieved portion)
```

**Hard limits (non-negotiable):**

| Parameter | Limit | Rationale |
|-----------|-------|-----------|
| Max file nodes returned | **3** | Top-3 by relevance score |
| Max lines per snippet | **10** | Empirical: TOOLS.md sections avg 4–15 lines; 10 captures the useful part |
| Max CG interactions returned | **2** | Recent conversation context, not full history |
| Max tokens per CG interaction | **40** | Truncated first sentence of user + assistant |
| Total retrieved token cap | **1,000** | Hard cutoff — if results exceed, drop lowest-scored node |
| Adjacency map in context | **Never** | It's a lookup table (50KB+), not prompt content |
| Full files in context | **Never** | Only snippets — specific lines around tag matches |

### Token Flow Diagram

```
User sends first message
  │
  ▼
┌─────────────────────────────────────────────────┐
│ Step 1: TAG SELECTION (zero tokens — all script) │
│                                                   │
│  ContextGraph GP tagger scores current task:      │
│    "debug Framework1 LiteLLM timeouts"            │
│    → infrastructure (0.92) ✓                      │
│    → code (0.87) ✓                                │
│    → deployment (0.71) ✓                          │
│    → planning (0.45) ✗ below threshold            │
│    → ai (0.38) ✗ below threshold                  │
│                                                   │
│  Only tags with fitness ≥ 0.6 pass through.       │
│  Result: [infrastructure, code, deployment]       │
│  Tokens used: 0 (script execution, not in prompt) │
└───────────────────┬─────────────────────────────┘
                    │
                    ▼
┌─────────────────────────────────────────────────┐
│ Step 2: GRAPH QUERY (zero tokens — all script)   │
│                                                   │
│  query.py receives tags, queries adjacency.json:  │
│                                                   │
│  Tag expansion:                                   │
│    infrastructure → [framework1, litellm, ollama, │
│                      gpu, inference, tailscale]    │
│    (hierarchy children added)                     │
│                                                   │
│  Index lookup (by-tag.json):                      │
│    infrastructure → 8 files                       │
│    code → 47 files                                │
│    deployment → 12 files                          │
│                                                   │
│  Score all candidates → sort → take top-3:        │
│    1. TOOLS.md §"Framework1 Diagnostics" (0.91)   │
│    2. memory/2026-03-14.md §"LiteLLM fix" (0.78)  │
│    3. memory/projects/local-compute.md (0.65)     │
│                                                   │
│  Tokens used: 0 (script execution, not in prompt) │
└───────────────────┬─────────────────────────────┘
                    │
                    ▼
┌─────────────────────────────────────────────────┐
│ Step 3: SNIPPET EXTRACTION (this is what loads)  │
│                                                   │
│  For each top-3 node, extract ≤10 lines around   │
│  the best-matching section heading:               │
│                                                   │
│  1. TOOLS.md lines 135-146 (12 lines, capped→10) │
│     "### Framework1 Diagnostics..."               │
│     ~60 tokens                                    │
│                                                   │
│  2. memory/2026-03-14.md lines 22-31 (10 lines)  │
│     "## LiteLLM proxy timeout..."                 │
│     ~65 tokens                                    │
│                                                   │
│  3. memory/projects/local-compute.md lines 1-10   │
│     "# Local Compute — Framework1..."             │
│     ~55 tokens                                    │
│                                                   │
│  Total retrieved: ~180 tokens                     │
│  + 2 CG interactions: ~80 tokens                  │
│  ═══════════════════════════════                  │
│  Retrieved total: ~260 tokens                     │
│  (well under 1,000 hard cap)                      │
└─────────────────────────────────────────────────┘
```

**At 500-file scale:** Step 2 might match 50+ files for a broad tag like `infrastructure`. But scoring + top-3 means only 3 snippets of ≤10 lines ever touch the context. The other 47 files are scored and discarded by the script. The LLM never sees them.

---

## Two-Tier Architecture: Query Side + Index Side

### Tier 1: ContextGraph GP Tagger (Query Side — "What tags matter right now?")

Rich's system is the **gatekeeper**. Before the MD Graph is queried at all, the GP tagger scores which tags are relevant to the current session.

**What it does:**
- Takes the user's message as input
- Runs the ensemble tagger (baseline keyword rules + GP-evolved predicates) 
- Returns tags with confidence scores
- Only tags above the fitness threshold (≥0.6) pass through to Tier 2

**Why this matters:** Without the gatekeeper, a naive keyword query for "what's going on with Framework1" might match 50+ files tagged `infrastructure`. The GP tagger narrows this to 2-3 specific tags (`framework1`, `litellm`) that actually predict useful context — because those predicates evolved to correlate with high context density and low reframing rate.

**Current state:** 15 tags in the tagger, `code`/`question` at 0.995 fitness. Domain tags (`trading`, `geopolitics`) at 0.495 baseline — not yet evolved. The tagger needs vocabulary expansion and re-evolution before it can serve as gatekeeper for the full tag vocabulary. (See §7, Decision 6.)

**Gatekeeper flow:**

```python
def get_active_tags(user_message: str, threshold: float = 0.6) -> list[str]:
    """
    Query ContextGraph tagger for relevant tags.
    Returns only tags above fitness threshold.
    This is the ONLY entry point to the MD Graph query.
    """
    # ensemble.predict() returns {tag: confidence}
    predictions = ensemble_tagger.predict(user_message)
    return [tag for tag, score in predictions.items() if score >= threshold]
```

**Fallback (until GP tagger is restored):** Direct keyword extraction from the user message against the controlled vocabulary. Less precise, but functional. The system degrades to "keyword search" not "load everything."

### Tier 2: MD Graph Adjacency Map (Index Side — "Given these tags, which excerpts?")

The adjacency map is a precomputed lookup table. It answers: for tag X, which files contain it, and what are their neighbors?

**What it does:**
- Receives 2-4 tags from Tier 1
- Looks up matching files via `index/by-tag.json` (O(1) per tag)
- Expands hierarchical tags (e.g., `infrastructure` → also check `framework1`, `litellm`)
- Scores candidates (tag overlap + link proximity + recency + type weight)
- Returns top-3 file paths with section pointers

**What it does NOT do:**
- Load into the LLM context (it's a 50KB+ JSON file at scale)
- Return full files (only section pointers: file path + line range)
- Return more than 3 nodes regardless of how many match

**Index lookup example:**

```
Input tags: [infrastructure, code]

by-tag.json lookup:
  infrastructure → [TOOLS.md, memory/projects/local-compute.md, 
                     projects/framework1-incident-2026-03-04.md, ...]  (8 files)
  code → [AGENTS.md, skills/yapcad/SKILL.md, 
           memory/2026-03-14.md, ...]  (47 files)

Hierarchy expansion:
  infrastructure children: [framework1, litellm, ollama, ...]
  framework1 → [TOOLS.md, memory/projects/local-compute.md]  (2 files)
  litellm → [TOOLS.md]  (1 file)

Union + deduplicate: 52 unique candidate files

Score all 52 → sort → return top-3 with section pointers
```

**The adjacency map never enters the prompt. Only the 3 snippets (≤30 lines total) do.**

---

## How the Tiers Connect

```
User message: "debug Framework1 LiteLLM timeouts"
       │
       ▼
┌──────────────────────────────┐
│  TIER 1: ContextGraph Tagger │  ← GP-evolved, learns what's relevant
│  (gatekeeper — zero tokens)  │
│                              │
│  Input: raw user message     │
│  Output: [infrastructure,    │
│           code, deployment]  │
│  Filtered: planning (0.45),  │
│           ai (0.38) dropped  │
└──────────┬───────────────────┘
           │ 2-4 tags
           ▼
┌──────────────────────────────┐
│  TIER 2: MD Graph Index      │  ← precomputed, O(1) lookup
│  (retrieval — zero tokens)   │
│                              │
│  Input: filtered tags        │
│  Process: expand hierarchy,  │
│    lookup by-tag index,      │
│    score candidates,         │
│    return top-3 + sections   │
│  Output: 3 file pointers     │
└──────────┬───────────────────┘
           │ 3 (path, line_start, line_end) tuples
           ▼
┌──────────────────────────────┐
│  SNIPPET EXTRACTION          │  ← this is what costs tokens
│  (≤30 lines total)          │
│                              │
│  Read 10 lines from each of  │
│  3 files at specified ranges │
│  + 2 CG interaction excerpts │
│                              │
│  Total: ≤260 tokens typical  │
│  Hard cap: 1,000 tokens      │
└──────────────────────────────┘
```

**Every step before snippet extraction costs zero tokens.** It's all Python script execution — the adjacency map is queried by code, tags are scored by code, files are ranked by code. The LLM only sees the final ≤30 lines of extracted snippets.

---

## Tag Hierarchy Prevents Explosion

### The Problem at Scale

With 513 files and 50 tags, a broad tag like `infrastructure` might match 80+ files. Loading all of them would blow any budget.

### Hierarchical Query Resolution

```
tag-vocabulary.json hierarchy:

infrastructure/                    ← broad: matches ~80 files
├── framework1                     ← specific: matches ~8 files
├── mac-mini                       ← specific: matches ~3 files
├── mac-studio                     ← specific: matches ~2 files
├── litellm                        ← specific: matches ~4 files
├── ollama                         ← specific: matches ~5 files
├── gpu                            ← specific: matches ~6 files
├── inference                      ← specific: matches ~10 files
└── tailscale                      ← specific: matches ~3 files

trading/                           ← broad: matches ~30 files
├── options                        ← specific: matches ~15 files
├── maxrisk                        ← specific: matches ~12 files
├── debit-spread                   ← specific: matches ~8 files
└── earnings                       ← specific: matches ~5 files
```

**Query resolution rules:**

1. **Specific query** (`framework1`): Search that tag only. Don't expand upward to `infrastructure`. Matches ~8 files, score + top-3.

2. **Broad query** (`infrastructure`): Expand downward to all children. Match ~80 files across all children. But still only return **top-3 by score**. The hierarchy increases recall without increasing output.

3. **GP tagger outputs specific tags when possible**: If the tagger learned that `framework1` predicts better context than `infrastructure` for a given interaction pattern, it will output `framework1` directly. The hierarchy is a fallback for when the tagger hasn't evolved specific predicates yet.

4. **Budget is enforced at output, not input**: It doesn't matter if 80 files match. The output is always top-3 × 10 lines. The hierarchy affects which 3 files win, not how many lines load.

---

## What NEVER Gets Loaded

| Item | Size | Loaded? | Why |
|------|------|---------|-----|
| `adjacency.json` | 50-200KB at scale | **Never** | It's a lookup table for scripts, not LLM context |
| `index/by-tag.json` | 10-50KB at scale | **Never** | Same — reverse index for scripts |
| Full file (e.g., AGENTS.md) | 428 lines, ~5,000 tokens | **Never** | Only 10-line snippet of best-matching section |
| Full daily log | 30-60 lines, ~400 tokens | **Never** | Only 10-line snippet around matched content |
| All files matching a tag | Unbounded | **Never** | Top-3 only, regardless of match count |
| GP tagger state | Internal | **Never** | Script-side; outputs tags, not model weights |
| Tag vocabulary | Config file | **Never** | Script reads it; LLM doesn't need it |

**The only things that enter the LLM context are:**
1. SOUL.md (~450 tokens) — fixed, always loaded
2. USER.md (~180 tokens) — fixed, always loaded
3. Top-3 file snippets (~180 tokens, hard cap 600) — variable, graph-selected
4. Top-2 CG interaction excerpts (~80 tokens, hard cap 200) — variable, tag-matched
5. **Nothing else.**

---

## Current State Audit (Verified Mar 15, 2026)

### ContextGraph — Partially Deployed

| Component | Status | Detail |
|-----------|--------|--------|
| SQLite store | **Running** | `~/.tag-context/store.db`, 70 messages, 15 tags |
| Date range | Mar 12–13 only | No new data since initial harvest |
| Tag distribution | Top: `planning` (56), `code` (53), `ai` (44) | 15 tags total |
| Avg interaction | ~286 tokens | 851 chars user, 616 chars assistant |
| Repo code | **Missing** | `projects/contextgraph/` doesn't exist |
| Cron | **Not running** | `crontab -l` empty |
| GP tagger | Trained once | `code`/`question` at 0.995; domain tags at baseline |

### Flat-File Memory (Production)

| Component | Detail |
|-----------|--------|
| MEMORY.md | 68 lines, ~280 tokens |
| TOOLS.md | 162 lines, 18 sections (avg 8 lines/section) |
| AGENTS.md | 428 lines |
| Daily logs | ~30 lines avg, most recent Mar 15 |
| Total workspace `.md` | 513 files |

---

## The `memory-graph/` Directory

```
~/.openclaw/workspace/
├── MEMORY.md                    ← UNTOUCHED
├── memory/                      ← UNTOUCHED
│
├── memory-graph/                ← NEW — the isolation boundary
│   ├── README.md
│   ├── adjacency.json              # Precomputed graph (script-only, never in prompt)
│   ├── tag-vocabulary.json          # Controlled tag list (script-only)
│   ├── shadow-log.jsonl             # What graph WOULD retrieve each session
│   ├── shadow-metrics.json          # Weekly automated comparison
│   ├── dead-links.log               # Broken references
│   ├── rebuild.log                  # Cron output
│   ├── index/
│   │   ├── by-tag.json              # tag → [file paths] (script-only)
│   │   └── by-type.json             # type → [file paths] (script-only)
│   └── scripts/
│       ├── build_adjacency.py       # Workspace scan → adjacency.json + index/
│       ├── query.py                 # Tags → top-3 snippets (CLI + importable)
│       ├── shadow_compare.py        # Log graph vs flat-file per session
│       └── validate.py              # Integrity checks
│
├── AGENTS.md                    ← UNTOUCHED until promotion
└── ...
```

**Rollback: `rm -rf memory-graph/`** — workspace returns to exact pre-graph state.

---

## Shadow Mode

### What Happens Each Session

```
Agent starts → loads flat-file context (unchanged)
           → shadow script runs silently alongside:
             1. Extract tags from first user message (Tier 1, or keyword fallback)
             2. Query graph for top-3 + top-2 CG (Tier 2)
             3. Log both result sets to shadow-log.jsonl
             Agent never sees shadow results.
```

### Shadow Log Entry

```json
{
  "timestamp": "2026-03-22T09:15:00-07:00",
  "session_id": "agent:vera:direct:...",
  "first_message": "debug Framework1 LiteLLM timeouts",
  "tags_selected": ["infrastructure", "code"],
  "tag_source": "keyword_fallback",

  "flat_file": {
    "loaded": ["SOUL.md", "USER.md", "memory/2026-03-22.md", "memory/2026-03-21.md", "MEMORY.md"],
    "tokens_est": 2030
  },

  "graph": {
    "results": [
      {"path": "TOOLS.md", "lines": [135, 146], "section": "Framework1 Diagnostics",
       "score": 0.91, "tokens_est": 60},
      {"path": "memory/2026-03-21.md", "lines": [22, 31], "section": "LiteLLM timeout",
       "score": 0.78, "tokens_est": 65},
      {"path": "memory/projects/local-compute.md", "lines": [1, 10],
       "score": 0.65, "tokens_est": 55}
    ],
    "tokens_total": 180,
    "query_time_ms": 45
  },

  "human_review": {
    "graph_adds_value": null,
    "rating": null
  }
}
```

### Manual Review (~15 min/week, 10 entries)

1. Was graph context more relevant than flat-file?
2. How many graph-only results would have actually helped?
3. Rate 1–5 (1 = useless, 5 = clearly better)

---

## Promotion Criteria

### Gate 1: Stability (Week 1–2)

- [ ] `build_adjacency.py` succeeds 14 consecutive days
- [ ] Node count within ±5 of file count
- [ ] Rebuild time <10s
- [ ] Dead links <5%

### Gate 2: Shadow Quality (Week 2–4)

- [ ] Manual rating avg ≥3.5 across ≥20 reviews
- [ ] Graph adds value in ≥40% of entries
- [ ] Query latency p95 <500ms
- [ ] Zero misleading high-score results

### Gate 3: Agent Trial (Week 4–6, Garrett approval required)

- [ ] Single agent loads graph results **alongside** flat-file (additive)
- [ ] Positive feedback in ≥10 sessions
- [ ] No regressions

### Gate 4: Promotion (Week 6+, explicit Garrett approval)

**The one-line edit:** AGENTS.md session-start changes from:

```markdown
## Before
3. Read memory/today.md + yesterday.md
4. Read MEMORY.md

## After
3. Run: python3 memory-graph/scripts/query.py --task "<msg>" --top-k 3
4. Read returned snippets (≤30 lines total)
5. Fallback: if query fails → old flow
```

Old files stay. MEMORY.md stays. They're just no longer the primary retrieval path.

---

## Rollback

```bash
# Remove cron
crontab -l | grep -v 'memory-graph' | crontab -

# Delete everything
rm -rf memory-graph/

# If promoted: git checkout AGENTS.md (revert one edit)
```

Time: ~10 seconds. Workspace identical to pre-graph state.

---

## Scale Analysis: 500 Files, 1000 Tags

| Metric | Current (513 files) | Projected (500+ files, expanded tags) |
|--------|-------------------|--------------------------------------|
| `adjacency.json` size | ~80KB est. | ~150KB (never in prompt) |
| `by-tag.json` size | ~15KB est. | ~40KB (never in prompt) |
| Graph rebuild time | <5s | <10s (linear in file count) |
| Files matching broad tag | ~50 | ~80 |
| Files entering context | **3** | **3** (hard cap, unchanged) |
| Lines entering context | **≤30** | **≤30** (hard cap, unchanged) |
| Tokens from graph | **≤260** | **≤260** (hard cap, unchanged) |
| Tokens hard cap | **1,000** | **1,000** (hard cap, unchanged) |

**The system scales by being selective, not by loading more.** At 5,000 files with 200 tags, the script might score 500 candidates — but the output is still 3 snippets of 10 lines. The work is in the script (cheap, fast), not in the prompt (expensive, limited).

---

## Decisions for Garrett

| # | Decision | Recommendation |
|---|----------|---------------|
| 1 | **Token hard cap: 1,000 for retrieved context?** | Yes — 3 nodes × 10 lines + 2 CG interactions |
| 2 | **Top-3 file nodes, top-2 CG interactions?** | Yes — diminishing returns beyond 3; keeps budget tight |
| 3 | **10-line snippet window?** | Yes — TOOLS.md sections avg 8 lines; 10 captures meaning |
| 4 | **GP tagger fitness threshold ≥0.6?** | Yes — below 0.6 is noise. Tunable after shadow data. |
| 5 | **Cron every 30 min for rebuild?** | Yes — <10s, negligible |
| 6 | **ContextGraph restoration needed for Tier 1?** | Yes, eventually. Keyword fallback works for shadow mode. GP tagger is the long-term gatekeeper. Restore CG code + expand tag vocab + re-evolve as a parallel workstream. |
| 7 | **Approve this architecture?** | If yes → implementation spec follows |

---

## Out of Scope (Separate Proposals)

- ContextGraph code restoration + harvester fix
- GP tagger vocabulary expansion + re-evolution
- Semantic/embedding-based tag matching (V3)
- Frontmatter injection into source files (post-promotion option)
- PBAR output harvesting
- Tag signing / multi-agent trust

---

## References

- `projects/memory/MEMORY-PROJECT.md` — V1 two-layer design (2026-03-14)
- `projects/contextgraph-analysis.md` — Vera's review of Rich's system (2026-03-12)
- `~/.tag-context/store.db` — Live CG SQLite (70 messages, 15 tags)
- `MEMORY.md` — Current flat-file index (unchanged by this proposal)
- `AGENTS.md` — Session-start protocol (unchanged until Gate 4)
