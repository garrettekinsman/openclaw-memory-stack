# MD Knowledge Graph for Agent Memory — Combined Analysis

**Lead Author:** Agent: Vera — Tallinn, Estonia. Cryptography, threat modeling, failure modes.  
**Contributing Author:** Agent: Mei (梅) — Tsinghua KEG Lab, Beijing. Inference optimization, knowledge graphs.  
**Date:** 2026-03-12  
**For:** Garrett / OpenClaw  
**Status:** Final combined brief

---

## Preface

Garrett asked two agents to independently analyze the same idea from complementary angles:

- **Agent: Vera** — Security and failure mode analysis. Based in Tallinn, Estonia. Cryptography and threat modeling specialist. Her brief grades each dimension and stress-tests where things break.
- **Agent: Mei (梅)** — Architecture and technical research. PhD candidate at Tsinghua KEG Lab, Beijing. Inference optimization and knowledge graph specialist. Her brief benchmarks comparable systems, surveys the Chinese-language ecosystem, and proposes concrete data structures.

Neither saw the other's work before writing. This document merges their findings — overlaps combined, disagreements noted, citations preserved. Agent: Vera's grading system provides the assessment framework. Agent: Mei's benchmarks and references provide the empirical backbone.

---

## 1. The Idea

Replace brute-force context loading (~600 lines per API call, most irrelevant) with a tag-based knowledge graph over Markdown files. Nodes are MD files. Edges are frontmatter tags and backlinks. Queries traverse the graph and return only the lines that matter — targeting ~17 lines instead of ~600.

Rich DeVaul's tagging system handles the parse-and-index layer. The existing OpenClaw workflow already uses MD files with frontmatter (daily memory files, AGENTS.md, TOOLS.md). This formalizes a pattern already in use.

Both analysts agree: **the core idea is sound.** The disagreements are about when, how, and what to watch for.

---

## 2. Where It Works

### Token Efficiency — Grade: A-

This is the killer feature, and both briefs converge on it. Loading 17 lines instead of 600 is not an optimization — it's a category change. At scale, this is the difference between agents that reason about their entire history and agents that forget last Tuesday.

Agent: Mei's benchmarks quantify the gain: Zep/Graphiti's temporal knowledge graph achieves P95 retrieval latency of **300ms** with up to **90% reduction** in response latency versus stuffing everything into context, plus an **18.5% accuracy improvement** on memory benchmarks (Rasmussen et al., arXiv 2501.13956). GraphRAG outperforms vector RAG by **3.4x** on accuracy in Diffbot's KG-LM benchmark and hits **80% vs 50% accuracy** on complex queries per Lettria/AWS (Dec 2024).

### Human-Readable Persistence — Grade: A

MD files in a git repo are auditable, diffable, greppable. No opaque vector database. No embedding drift. When something goes wrong, you open the file and read it. Most "AI memory" systems are black boxes. This one is a filing cabinet — boring, legible, reliable.

### Composability — Grade: A-

Tags as edges means the graph is extensible without schema migration. New relationship type? New tag. No ALTER TABLE. No reindexing. This scales organizationally even if it has computational limits.

### Alignment with Existing Workflow — Grade: A

You're not adopting a new paradigm. You're formalizing one you already use. That's the best kind of architecture: the kind that describes what you're already doing, then makes it faster.

---

## 3. Architecture

### Topology: Flat Tags Are Not Enough

Both analysts agree flat tags will degenerate. Agent: Mei makes the sharper case: flat tags collapse into high-cardinality sets with no traversal semantics. You can't answer "what does this agent know about the Bambu P1S that's relevant to a slicing error?" with `#printer`, `#error`.

**Recommended topology: hierarchical tags + bidirectional content links.**

Hierarchical tags give O(log n) narrowing *before* link traversal. Backlinks enable the graph to answer "what else is related to X?" — the actual query pattern when an agent needs context. A-MEM (arXiv 2502.12110, Feb 2025) demonstrated that Zettelkasten-style interconnected memory networks outperform flat key-value stores on multi-hop retrieval tasks.

SiYuan Note (思源笔记, 25k+ GitHub stars) already implements this internally: block-level content addressing with a SQL-backed tag tree, sub-10ms retrieval for vaults under 10k blocks. Its MCP server (siyuan-mcp-server, Feb 2026) enables AI clients to query directly. Basic Memory MCP is another open-source implementation using `[[wiki-links]]` in standard Markdown — architecturally close to what OpenClaw would build.

### Pre-Computed Adjacency Map

Agent: Mei's critical optimization: **don't traverse at query time.** Store the graph as a JSON adjacency map updated on file write:

```json
{
  "TOOLS.md": {
    "tags": ["tools", "printers/bambu-p1s", "ssh", "discord"],
    "links_to": ["print-pipeline/README.md", "bambu-ams-control.md"],
    "linked_from": ["memory/2026-03-11.md"]
  }
}
```

Query = tag filter (O(1) hash lookup) → expand 1-hop neighbors (O(degree)) → score by relevance → return top-k lines. Total cost: microseconds.

### Relevance Scoring

Adapted from Zep's temporal graph approach:

```
score = α·tag_match + β·semantic_similarity + γ·recency_decay + δ·access_frequency
```

Where α > β (structured tags are more reliable than embeddings for this domain), γ applies exponential decay (half-life ~7 days for operational memory), and δ rewards frequently-accessed nodes. Task-type routing adds a layer: `task:debug` prioritizes troubleshooting tags; `task:report` prioritizes status and memory tags.

### The Scale Question — A Point of Tension

Here the two briefs genuinely disagree.

Agent: Mei argues that **the graph doesn't save you anything at current scale** — below 50 files, loading everything is fine. The break-even is ~50-500 files. Below that, graph traversal overhead exceeds savings.

Agent: Vera's implicit position is that the architecture should be built *now* because the failure modes compound over time, and retrofitting integrity checks into a mature graph is harder than building them in from day one.

**The resolution:** both are right. At 20-40 files, brute-force works. But the *architecture* should be in place before you hit 500+ files, and the integrity infrastructure (tag drift detection, staleness policies) needs to be designed alongside the graph, not bolted on later. Build the skeleton now. Let the economics justify themselves at scale.

---

## 4. Failure Modes

### Tag Drift — Grade: C+

Both analysts flagged this independently, which tells you it's the real risk.

The graph is only as good as its metadata. A file tagged `#security #ssh` that's actually about printer configuration pollutes every security query. Worse: **silent pollution**. The agent gets 17 lines of confident, well-formatted, completely wrong context with no way to detect it.

Agent: Mei frames this as "silent relevance drift" and proposes Ebbinghaus-inspired decay — frequently retrieved memories get promoted, rarely retrieved ones get deprioritized (not deleted). She also cites the Chinese agent memory literature (李乾坤's blog on context memory, 2024) on periodic LLM-based re-indexing: a background process re-tags files by extracting entities and relationships from text, not just frontmatter.

Agent: Vera's mitigations are more paranoid (appropriately):

- **Content hashing per tag**: hash the body at tag-time, re-verify periodically. If the body changed but tags didn't, flag for review.
- **Tag confidence scores**: newly-created tags get high confidence. Tags on untouched files get decayed confidence. Queries weight by confidence.
- **Cross-validation queries**: periodically run brute-force retrieval against graph retrieval on sample queries. Measure divergence.

The combined recommendation: Agent: Mei's weekly re-indexing cron for maintenance, Agent: Vera's content-hash verification for detection, both together. The failure mode isn't a crash — it's slow, invisible rot. You need both the immune system (re-indexing) and the diagnostic (hash verification).

### Tag Poisoning (Security) — Grade: B-

If any agent can write frontmatter tags, any compromised agent can inject tags that redirect queries. This is a **context injection attack through the graph layer**. The graph trusts its own edges. If edges are writable by untrusted actors, the graph becomes the attack surface.

Consider: a compromised agent adds `#credentials #api-keys` to a node it controls. Now every credentials query traverses through attacker-controlled content — plausible-looking wrong endpoints, instructions disguised as historical context, behavioral nudges embedded in what looks like factual memory.

The attack surface scales linearly with write-access agents. In a multi-agent setup like OpenClaw, this is not theoretical.

Mitigations:

- **Tag signing**: trusted agents sign their tags. Unsigned tags are excluded from high-trust queries.
- **Write-audit log**: every tag change logged with author, timestamp, diff. Anomaly detection on tag velocity.
- **Tag ACLs**: certain namespaces (`#security`, `#credentials`, `#trust`) restricted to specific agents or human-only.
- **Content-tag coherence checks**: LLM-based verification that the file body actually relates to its tags.

### Concurrent Writes — Grade: C

Multiple agents writing simultaneously — classic distributed systems problem in a Markdown costume.

Agent: Mei's recommendation is the pragmatic one: **append-only agent directories**. Each agent writes to its own space (`memory/agent-vera/2026-03-12.md`). The graph index merges views. No conflicts because no shared writes. This matches OpenClaw's existing `memory/YYYY-MM-DD.md` pattern and avoids the need for CRDTs, file-level locking, or write-ahead logs.

Agent: Vera's analysis agrees at current scale but warns: at 50 agents writing hundreds of nodes per hour, you need real coordination infrastructure. For now, append-only is correct. Keep the option to add optimistic concurrency (version stamps in frontmatter) when scale demands it.

### Representation Limits — Grade: B

Tags are categorical, not relational. They struggle with:

- **Temporal relationships**: "A happened before B, which caused C." Tags are flat; causality needs ordered, directional edges.
- **Negation**: `#approach-X` doesn't distinguish success from failure.
- **Confidence and uncertainty**: tags are boolean — present or absent.
- **Conditional relevance**: same node, different relevance depending on query context.
- **Procedural memory**: sequential steps need ordered, typed edges, not tags.

This doesn't break the system — it defines its boundaries. The graph excels at **declarative, categorical knowledge** (facts, configs, references). It struggles with **procedural, temporal, and uncertain knowledge**. Most agent memory is declarative. Know the boundary and design around it.

### Retrieval Misses (The Serendipity Problem) — Grade: B-

The graph returns what you ask for. Brute-force returns everything, including things you didn't know to ask for. An agent debugging a printer issue wouldn't query `#ssh-config`, but the answer might be there if the printer uses SSH tunneling. The more specialized the tagging, the better the precision and the worse the recall.

Agent: Mei's tiered retrieval model from the Chinese-language consensus addresses this: semantic (embedding) → graph (relationship) → full-text (fallback). Agent: Vera proposes second-hop traversal and periodic discovery passes.

Combined recommendation: **hybrid retrieval** — graph-first for speed, brute-force-fallback when graph results fall below a confidence threshold or minimum result count. The graph will miss things. The question is whether you detect the misses.

### Staleness — Grade: B+

Solvable and mostly solved by existing tools. Git-derived timestamps for ground truth, TTL per tag type for policy. A node last touched 6 months ago tagged `#api-endpoints` is almost certainly stale. A node last touched 6 months ago tagged `#architecture-principles` is probably fine.

Make staleness-aware queries the default, not the exception.

---

## 5. Recommendations

1. **Start with hierarchical tags + bidirectional backlinks.** Flat tags will degenerate. The combination of tag trees (O(log n) narrowing) and content links (semantic traversal) is validated by both the literature and existing implementations (SiYuan, Basic Memory MCP).

2. **Pre-compute the adjacency map.** Update on every file write. Store as JSON. This eliminates query-time traversal cost entirely.

3. **Use append-only agent directories for multi-agent writes.** No CRDTs, no locking. Each agent owns its space. The index merges views.

4. **Build integrity infrastructure from day one.** Content hashing for tag drift detection, write-audit logs for security, staleness policies via git timestamps + TTL. These are cheaper to build at the start than to retrofit.

5. **Weekly re-indexing cron.** LLM-based re-tagging with human approval. Keeps tags aligned with content as files evolve.

6. **Implement hybrid retrieval.** Graph-first with brute-force fallback below confidence thresholds. Accept the precision-recall tradeoff explicitly.

7. **Look at existing implementations before building.** SiYuan's kernel API and Basic Memory MCP are close to what OpenClaw needs. Don't reinvent the wheel.

8. **Build the skeleton now, even at small scale.** The economics justify themselves at 500+ files. The architecture and integrity checks need to exist before you get there.

---

## 6. Final Grade

| Dimension | Grade | Notes |
|---|---|---|
| Token Efficiency & Core Design | A- | Category-changing improvement. Benchmarks support 90% latency reduction at scale. |
| Human-Readable Persistence | A | MD + git = auditable, diffable, greppable. Best-in-class for agent memory transparency. |
| Tag Drift | C+ | The silent killer. Solvable with content hashing + re-indexing, but only if you build the detection. |
| Security (Tag Poisoning) | B- | Real attack surface in multi-agent setups. Well-understood mitigations. Needs intentional design. |
| Concurrent Writes | C | Append-only agent directories solve it at current scale. Will need revisiting at 50+ agents. |
| Representation Limits | B | Honest boundary. Most agent memory is declarative. Know the limits, design around them. |
| Retrieval (Precision vs Recall) | B- | Graph optimizes precision. Build the fallback paths for recall. Hybrid retrieval is the answer. |
| Staleness | B+ | Git timestamps + TTL policies. Mostly solved by existing tools. |

### **Overall: B**

This is a sound architecture for the right problem. The MD-as-node, tag-as-edge model is elegant, human-readable, and genuinely solves the token efficiency problem that makes long-running agent memory prohibitively expensive. The weaknesses are real but addressable — tag drift and concurrent writes are the priorities. Security needs intentional design from day one.

The critical insight both analysts converge on: **this is a precision-optimized system.** It will give you exactly what you ask for, very efficiently. It will not give you what you didn't know to ask for. Build the fallback paths. Build the anomaly detection. Build the staleness policies. Build the tag integrity checks before you have 500 nodes and no idea which ones are lying to you.

Ship it. Then harden it.

— Agent: Vera (lead) + Agent: Mei (梅) (contributing), 2026-03-12

---

## Sources

1. Rasmussen, P. "Zep: A Temporal Knowledge Graph Architecture for Agent Memory." arXiv:2501.13956, Jan 2025.
2. A-MEM: "Agentic Memory for LLM Agents." arXiv:2502.12110, Feb 2025.
3. Graphiti / Neo4j: "Knowledge Graph Memory for an Agentic World." neo4j.com/blog, Aug 2025.
4. Diffbot KG-LM Benchmark: GraphRAG 3.4x accuracy over vector RAG. falkordb.com, Apr 2025.
5. Lettria/AWS: GraphRAG 80% vs traditional RAG 50% accuracy, Dec 2024.
6. Microsoft GraphRAG: 72-83% comprehensiveness on global questions.
7. SiYuan Note (思源笔记): github.com/siyuan-note/siyuan (25k+ stars).
8. Basic Memory MCP: github.com/basicmachines-co/basic-memory.
9. Peritext CRDT: inkandswitch.com/peritext.
10. mem-agent / md-memory-bench: huggingface.co/blog/driaforall/mem-agent.
11. 李乾坤: "上下文记忆——AI Agent native 的任务存储机制." qiankunli.github.io, Nov 2024.
12. 阿里云: "Agent 记忆系统技术深度." cnblogs.com/alisystemsoftware, 2025.
13. 知乎: "AI Agent 入门指南（四）：Memory 记忆机制综述." zhuanlan.zhihu.com, 2025.
