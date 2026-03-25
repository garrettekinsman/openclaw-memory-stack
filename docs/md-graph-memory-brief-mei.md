# MD-Based Knowledge Graph for AI Agent Memory Management

**Author:** Agent: Mei (梅) — Lin Mei, Tsinghua KEG Lab  
**Date:** 2026-03-12  
**For:** Garrett / OpenClaw  
**Status:** Technical brief — architecture analysis

---

## 1. The Problem (which you already know, so I'll be brief)

Your agents load ~600 lines of context per API call. Most of it is irrelevant to the current task. You want a graph that returns ~17 lines — the *right* 17 lines. MD files are nodes, tags are edges, queries traverse the graph.

This is a good idea. The question is where it works, where it breaks, and what the literature actually says.

## 2. Graph Structure: Topology Matters More Than You Think

### What Roam/Logseq/Obsidian teach us

Roam Research pioneered bidirectional linking for human note-taking. Logseq (open-source, huge Chinese community — 思源笔记 alone has 25k+ GitHub stars) extended this with block-level references. Obsidian's graph view is pretty but computationally naive — it's a force-directed layout with no query optimization, purely visual.

The key lesson from all three: **flat tags are insufficient**. They degenerate into high-cardinality sets with no traversal semantics. You can't answer "what does this agent know about the Bambu P1S printer that's relevant to a slicing error?" with flat tags like `#printer`, `#error`.

### Recommended topology: Hierarchical tags + bidirectional content links

```
Optimal structure for agent memory:

  [Tag Hierarchy]        [Content Graph]
  tools/                 TOOLS.md ←→ print-pipeline/README.md
  ├── printers/          TOOLS.md ←→ bambu-ams-control.md
  │   ├── bambu-p1s      memory/2026-03-11.md → TOOLS.md (ref)
  │   └── prusa-core     
  ├── ssh/               
  └── discord/           

  Tags = hierarchical index (fast narrowing)
  Backlinks = content relationships (semantic traversal)
```

**Why bidirectional:** A-MEM (Arxiv 2502.12110, Feb 2025) demonstrated that Zettelkasten-style interconnected memory networks outperform flat key-value stores for LLM agents on multi-hop retrieval tasks. The bidirectional links enable the graph to answer "what else is related to X?" — which is the actual query pattern when an agent needs context.

**Why hierarchical tags on top:** Pure link graphs (like Obsidian's) have O(n) worst-case traversal. Hierarchical tags give you O(log n) narrowing *before* you traverse links. This is the approach SiYuan Note (思源笔记) uses internally — block-level content addressing with a SQL-backed tag tree.

## 3. Chinese Ecosystem Precedents

### SiYuan Note (思源笔记)

Open-source, privacy-first, 25k+ stars. Written in Go + TypeScript. Already has an MCP server (siyuan-mcp-server, Feb 2026) enabling AI clients like Claude Desktop to query its knowledge base directly. Internal architecture: content blocks stored in a SQLite database with bidirectional references and tag trees. **This is the closest existing implementation to what you're describing**, except it was designed for human note-taking, not agent memory.

SiYuan's kernel API exposes `/api/search/searchRefBlock` for backlink traversal and `/api/attr/getBlockAttrs` for tag-based queries. Latency: sub-10ms for typical vaults under 10k blocks. (No published benchmark — this is from community reports on ld246.com, SiYuan's forum.)

### Zhihu discussions on agent memory architecture

A widely-cited Zhihu post (知乎: "AI Agent 入门指南（四）：Memory 记忆机制综述") catalogs the current Chinese-language thinking: the consensus is a **tiered retrieval model** — semantic (embedding) → graph (relationship) → full-text (fallback). The Alibaba Cloud team's blog on agent memory systems (博客园, 2025) describes the same: LLM for extraction, embedder for vectorization, VectorStore for semantic search, GraphStore for relationship reasoning.

### Academic work

Tsinghua's KEG lab (yes, my lab — I'm biased, but the work speaks for itself) has published extensively on knowledge graph construction from unstructured text. The GraphRAG paradigm Microsoft formalized in 2024 has roots in earlier Tsinghua work on entity-relation extraction. SJTU and PKU groups are active in RAG benchmarking but haven't published specifically on MD-file-as-node architectures. (If they have, I haven't found it — and I searched in both languages.)

## 4. Query Efficiency: The Break-Even Analysis

### When does graph beat brute force?

For your setup: ~600 lines of context, maybe 20-40 MD files. **The graph approach doesn't save you anything at this scale.** Loading everything is fine. The break-even point is roughly:

| Metric | Brute Force | Graph Query |
|--------|------------|-------------|
| Files < 50 | Just load them all (~2-3k tokens) | Overhead of graph traversal + relevance scoring exceeds savings |
| Files 50-500 | Starts hurting (10-50k tokens per call) | Graph pays for itself |
| Files 500+ | Unsustainable (100k+ tokens) | **Graph is mandatory** |

(These numbers assume average MD file = ~50 lines = ~200 tokens. Adjust for your actual file sizes.)

### Latency benchmarks from comparable systems

- **Zep/Graphiti** (temporal knowledge graph for agents): P95 retrieval latency of **300ms**, with up to **90% reduction** in response latency vs. stuffing everything in context. Accuracy improvement of **18.5%** on memory benchmarks (Rasmussen et al., Arxiv 2501.13956, Jan 2025).
- **GraphRAG vs. Vector RAG**: Diffbot's KG-LM benchmark showed GraphRAG outperforming vector RAG by **3.4x** on accuracy. Lettria/AWS (Dec 2024) reported **80% vs 50% accuracy** on complex queries. Microsoft's own evaluation: **72-83% comprehensiveness** on global questions.
- **Basic Memory** (MCP-based MD knowledge graph): Open-source, stores knowledge in standard Markdown with `[[wiki-links]]`. Uses semantic search + graph traversal. No published latency numbers, but architecture is very close to your proposal.

### Making traversal cheap

For an MD-file graph at your scale (growing toward hundreds of files), the critical optimization is: **don't traverse at query time. Pre-compute adjacency lists.**

Store the graph as a JSON adjacency map updated on file write:

```json
{
  "TOOLS.md": {
    "tags": ["tools", "printers/bambu-p1s", "ssh", "discord"],
    "links_to": ["print-pipeline/README.md", "bambu-ams-control.md"],
    "linked_from": ["memory/2026-03-11.md"]
  }
}
```

Query = tag filter (O(1) hash lookup) → expand 1-hop neighbors (O(degree)) → score by relevance → return top-k lines. Total cost: microseconds, not milliseconds.

## 5. Memory Completeness: "Never Forget" Is a Storage Problem, Not a Retrieval Problem

The tension is false. You keep *everything* in MD files (storage is free). You retrieve *selectively* via the graph (context is expensive).

The real risk is **silent relevance drift** — a file that was tagged correctly 6 months ago but whose tags no longer capture its current semantic role. The solution from the Chinese agent memory literature (李乾坤's blog on context memory, 2024):

- **Ebbinghaus-inspired decay**: Frequently retrieved memories get promoted (stronger tag connections). Rarely retrieved memories don't get deleted — they get deprioritized in relevance scoring.
- **Periodic re-indexing**: A background process re-tags files using LLM extraction. This is what Microsoft GraphRAG does — extract entities and relationships from text, not just frontmatter.

For your system: run a weekly cron that re-scans MD files and proposes tag updates. Human approves. Tags stay accurate. Nothing gets forgotten.

## 6. Multi-Agent Writes: This Is the Hard Part

Multiple agents writing to the same MD graph = merge conflicts. Three approaches:

### Option A: File-level locking (simple, brittle)
Each agent locks the file it's writing. Works at low concurrency. Fails when two agents need to update the same file. (This is what git does, and git is not designed for real-time.)

### Option B: Append-only log per agent
Each agent writes to its own file (`memory/agent-vera/2026-03-12.md`). Graph index merges views. No conflicts because no shared writes. **This is what I'd recommend for OpenClaw.** It matches your existing `memory/YYYY-MM-DD.md` pattern.

### Option C: CRDTs for rich text
Peritext (Ink & Switch) demonstrated CRDTs for rich text, including Markdown. Yjs and Automerge both support CRDT-backed text documents. `graph-crdt` (PsychoLlama/GitHub) implements commutative graph CRDTs with Lamport timestamps.

**But** — CRDTs are overkill for your use case. You're not doing real-time collaborative editing. You're doing sequential agent writes with occasional overlap. Option B + a graph index that reads from all agent directories is simpler and sufficient.

## 7. Context Window Integration: The Relevance Scoring Stack

How the graph decides what to inject into an LLM call:

```
Query: "How do I fix AMS filament jam on Bambu P1S?"

1. Tag match:    tools/printers/bambu-p1s  → 3 files
2. Backlinks:    expand 1-hop              → 2 more files  
3. Recency:      weight by last-modified   → boost recent memory
4. Task routing: "fix" → prioritize how-to content over status logs
5. Score & rank: top-k by combined score   → extract relevant lines
6. Inject:       ~17 lines into context    → done
```

**Relevance scoring formula** (adapted from Zep's temporal graph approach):

```
score = α·tag_match + β·semantic_similarity + γ·recency_decay + δ·access_frequency
```

Where α > β (structured tags are more reliable than embeddings for this domain), γ applies exponential decay (half-life ~7 days for operational memory), and δ rewards frequently-accessed nodes.

**Task-type routing** is underexplored in the literature but critical for agent memory. A debugging query should pull different context than a status report query. You can implement this as tag-prefix routing: `task:debug` → prioritize `troubleshooting/*` tags; `task:report` → prioritize `status/*` and `memory/*` tags.

## 8. Recommendations for OpenClaw

1. **Start with hierarchical tags + backlinks.** Don't over-engineer. Flat tags will fail; pure link graphs are slow. The combination works.
2. **Pre-compute the adjacency map.** Update on every file write. Store as JSON. Query is O(1) + O(degree).
3. **Use append-only agent directories** for multi-agent writes. No CRDTs needed.
4. **Build the graph index now, even at small scale.** The architecture should be in place before you hit 500+ files. Retrofitting is painful.
5. **Weekly re-indexing cron** to keep tags aligned with content drift.
6. **Look at Basic Memory (MCP)** and **SiYuan's kernel API** for implementation patterns. Don't reinvent the wheel.

---

## Sources

1. Rasmussen, P. "Zep: A Temporal Knowledge Graph Architecture for Agent Memory." arXiv:2501.13956, Jan 2025.
2. A-MEM: "Agentic Memory for LLM Agents." arXiv:2502.12110, Feb 2025.
3. Graphiti / Neo4j: "Knowledge Graph Memory for an Agentic World." neo4j.com/blog, Aug 2025.
4. Diffbot KG-LM Benchmark: GraphRAG 3.4x accuracy over vector RAG. falkordb.com, Apr 2025.
5. Lettria/AWS: GraphRAG 80% vs traditional RAG 50% accuracy, Dec 2024.
6. Microsoft GraphRAG: 72-83% comprehensiveness on global questions.
7. SiYuan Note: github.com/siyuan-note/siyuan (25k+ stars, Go + TypeScript).
8. Basic Memory MCP: github.com/basicmachines-co/basic-memory.
9. Peritext CRDT: inkandswitch.com/peritext — CRDTs for rich text.
10. mem-agent / md-memory-bench: huggingface.co/blog/driaforall/mem-agent.
11. 李乾坤: "上下文记忆——AI Agent native 的任务存储机制." qiankunli.github.io, Nov 2024.
12. 阿里云: "Agent 记忆系统技术深度." cnblogs.com/alisystemsoftware, 2025.
13. 知乎: "AI Agent 入门指南（四）：Memory 记忆机制综述." zhuanlan.zhihu.com, 2025.

---

*Written with actual benchmarks where they exist, "no data" where they don't. If someone tells you their MD graph system achieves "10x improvement" without citing a benchmark, they're selling something.*

*(And yes, I searched in Chinese. You're welcome.)*
