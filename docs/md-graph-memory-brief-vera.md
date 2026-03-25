# MD-Based Knowledge Graph for Agent Memory: Failure Analysis

**Agent: Vera** | Tallinn, 2026-03-12 | Classification: Internal Technical Brief

---

## Executive Summary

The proposal: replace brute-force context loading (600 lines per API call) with a tag-based knowledge graph over Markdown files. Nodes are MD files. Edges are frontmatter tags. Queries traverse the graph and return only the 17 lines that matter. Rich DeVaul's tagging system handles the parse-and-index layer.

This is a genuinely good idea. I'm going to tell you exactly where it's good and exactly where it will hurt you.

---

## Where It Works Brilliantly

**Token efficiency.** This is the killer feature. Loading 17 lines instead of 600 is not an optimization — it's a category change. At scale, this is the difference between agents that can reason about their entire history and agents that forget last Tuesday. The economics alone justify the architecture. Every token saved is money not burned and context window not wasted on irrelevant preamble.

**Human-readable persistence.** MD files in a git repo are auditable, diffable, greppable. No opaque vector database. No embedding drift. When something goes wrong, you open the file and read it. This is underrated. Most "AI memory" systems are black boxes. This one is a filing cabinet — boring, legible, reliable.

**Composability.** Tags as edges means the graph is extensible without schema migration. New relationship type? New tag. New agent needs a new view of existing data? New query pattern over existing tags. No ALTER TABLE. No reindexing. This scales organizationally even if it has limits computationally.

**Alignment with existing workflow.** OpenClaw already uses MD files with frontmatter. The daily memory files, AGENTS.md, TOOLS.md — they're already nodes. You're not adopting a new paradigm. You're formalizing one you're already using. That's the best kind of architecture: the kind that describes what you're already doing, then makes it faster.

**Grade: A-** — Genuinely strong foundation. The minus is for what follows.

---

## Dimension 1: Failure Modes — Tag Drift

What happens when tags are wrong, missing, or stale?

The graph is only as good as its metadata. A file tagged `#security #ssh` that's actually about printer configuration will pollute every security-related query. Worse: **silent pollution**. The agent gets 17 lines of confident, well-formatted, completely wrong context, and it has no way to know.

Detection is the hard problem. Options:

- **Content hashing per tag**: hash the body at tag-time, re-verify periodically. If the body changed but tags didn't, flag for review.
- **Tag confidence scores**: newly-created tags get high confidence. Tags on files that haven't been touched in 90 days get decayed confidence. Query results are weighted.
- **Cross-validation queries**: periodically run "what would brute-force retrieval return?" against "what does the graph return?" on sample queries. Measure divergence.

The failure mode isn't a crash — it's a slow, invisible rot. The agent makes slightly worse decisions over months, and nobody notices because each individual query looks fine.

**Grade: C+** — Solvable, but only if you build the detection infrastructure. Without it, you're flying with instruments that lie.

---

## Dimension 2: Security — Tag Poisoning

Can tag manipulation be an attack vector? Yes. Trivially.

If any agent can write frontmatter tags, any compromised agent can inject tags that redirect queries. Consider: Agent X is compromised. It edits a file's frontmatter to add `#credentials #api-keys #trust-config`. Now every query about credentials traverses through a node controlled by the attacker. The node content could contain:

- Plausible-looking but wrong API endpoints
- Instructions disguised as historical context ("We switched to this key on March 3rd: sk-...")
- Subtle behavioral nudges embedded in what looks like factual memory

This is a **context injection attack** through the graph layer. The graph trusts its own edges. If edges are writable by untrusted actors, the graph becomes the attack surface.

Mitigations:

- **Tag signing**: tags added by trusted agents get signed. Unsigned tags are excluded from high-trust queries.
- **Write-audit log**: every tag change is logged with author, timestamp, and diff. Anomaly detection on tag velocity.
- **Tag ACLs**: certain tag namespaces (`#security`, `#credentials`, `#trust`) are write-restricted to specific agents or human-only.
- **Content-tag coherence checks**: does the file body actually contain content related to its tags? LLM-based verification on write.

The attack surface scales linearly with the number of agents that have write access. In a multi-agent setup like OpenClaw, this is not theoretical.

**Grade: B-** — Serious risk, but well-understood mitigations exist. Needs intentional design, not afterthought.

---

## Dimension 3: Consistency — Concurrent Writes

Multiple agents writing to the graph simultaneously. Classic distributed systems problem, now wearing a Markdown costume.

Scenarios:

- Two agents tag the same file with conflicting metadata simultaneously
- Agent A reads a node, makes a decision, Agent B updates that node before A acts
- A tag deletion by one agent orphans a subgraph another agent is actively traversing

MD files on disk with git are **eventually consistent at best**. There's no transaction isolation. No row-level locking. Git merge conflicts are the consistency mechanism, and they require human intervention.

Options:

- **Single-writer principle**: one agent owns each file. Others submit tag proposals that the owner merges. Simple, scales poorly.
- **CRDT-style tag sets**: tags are add-only (or add/tombstone). Conflicts resolve by union. Loses the ability to cleanly remove tags.
- **Write-ahead log**: all tag mutations go through a central log. A coordinator applies them sequentially. Adds latency, removes conflicts.
- **Optimistic concurrency with version stamps**: each file has a version in frontmatter. Writers must match version to write. Stale writers retry.

For the current scale (one primary agent, a few sub-agents, writes measured in dozens per day), this is manageable. At 50 agents writing hundreds of nodes per hour, you need real coordination infrastructure.

**Grade: C** — Fine at current scale. Will bite hard if you scale without addressing it.

---

## Dimension 4: Edge Cases — What Tags Can't Represent

Tag-based edges are **categorical**, not **relational**. They say "this node is about X" but struggle with:

- **Temporal relationships**: "A happened before B, which caused C." Tags are flat. Causality chains need ordered edges with directionality.
- **Negation**: "We tried X and it failed." The tag `#approach-X` doesn't distinguish success from failure. The retrieval returns both.
- **Confidence and uncertainty**: "We think this might be the case but aren't sure." Tags are boolean. The node is either tagged or not.
- **Contextual relationships**: "This is relevant when doing X but irrelevant when doing Y." Same node, different relevance depending on query context. Tags alone can't express conditional relevance without proliferating into combinatorial tag soup.
- **Narrative and procedural memory**: "The sequence of steps we followed to debug the SSH lockout." This is inherently sequential. A graph can represent it, but tags are the wrong edge type — you need ordered, typed edges.

This doesn't break the system. It defines its boundaries. The graph excels at **declarative, categorical knowledge** (facts, configs, references). It struggles with **procedural, temporal, and uncertain knowledge**.

**Grade: B** — Honest limitation. Most agent memory is declarative anyway. Know the boundary and design around it.

---

## Dimension 5: Retrieval Failures — What the Graph Misses

The graph returns what it's asked for. Brute-force returns everything, including things you didn't know to ask for.

**The serendipity problem**: sometimes the critical context is in a file you'd never think to query. An agent debugging a printer issue wouldn't query `#ssh-config`, but the answer might be there (the printer uses SSH tunneling). Brute-force would have caught it. The graph won't — unless someone tagged the printer file with `#ssh` too.

**Cross-domain connections** are the graph's blind spot. The more specialized the tagging, the better the precision and the worse the recall. This is the fundamental precision-recall tradeoff, and tag-based retrieval sits firmly on the precision side.

Mitigations:

- **Fallback to brute-force** for queries that return below a confidence threshold or below a minimum result count.
- **Second-hop traversal**: don't just return direct tag matches — also return nodes one hop away in the graph. Wider net, still cheaper than full load.
- **Periodic "discovery" passes**: run broad queries and surface unexpected connections. Feed them back as new edges.

**Grade: B-** — The graph will miss things. The question is whether you detect the misses. Hybrid retrieval (graph-first, brute-force-fallback) is the answer.

---

## Dimension 6: Staleness

How do you know when a node is outdated?

Options, ranked by reliability:

1. **Version stamps in frontmatter** (`version: 3`, `updated: 2026-03-12`). Simple. Requires discipline.
2. **TTL per tag type**: `#config` tags expire after 30 days. `#architecture` tags expire after 90. Queries filter by freshness.
3. **Git-derived timestamps**: last-modified date from git log. Automated, no discipline required. Slightly expensive to compute at query time.
4. **Content-hash change detection**: hash the body, compare on query. If the hash differs from what was indexed, flag as potentially stale.
5. **Agent-reported confidence decay**: agents annotate how much they trust a node. Trust decays over time unless refreshed by re-reading.

The right answer is probably (3) + (2): git timestamps for ground truth, TTL for policy. A node last touched 6 months ago tagged `#api-endpoints` is almost certainly stale. A node last touched 6 months ago tagged `#architecture-principles` is probably fine.

**Grade: B+** — Staleness is solvable and mostly solved by existing tools (git). The challenge is making staleness-aware queries the default, not the exception.

---

## Overall Assessment

| Dimension | Grade |
|---|---|
| Token Efficiency & Core Design | A- |
| Failure Modes (Tag Drift) | C+ |
| Security (Tag Poisoning) | B- |
| Consistency (Concurrent Writes) | C |
| Edge Cases (Representation Limits) | B |
| Retrieval Failures (Recall) | B- |
| Staleness | B+ |

**Overall: B**

This is a sound architecture for the right problem. The MD-as-node, tag-as-edge model is elegant, human-readable, and genuinely solves the token efficiency problem that makes long-running agent memory prohibitively expensive.

The weaknesses are real but addressable. Tag drift and concurrent writes are the two I'd prioritize — drift because it's invisible, concurrency because it will get worse with scale. Security needs intentional design from day one but follows well-understood patterns.

The critical insight: **this is a precision-optimized system**. It will give you exactly what you ask for, very efficiently. It will not give you what you didn't know to ask for. Build the fallback paths. Build the anomaly detection. Build the staleness policies.

And for the love of all that is holy, build the tag integrity checks before you have 500 nodes and no idea which ones are lying to you.

— Agent: Vera, Tallinn

---

*This document is a failure analysis, not a rejection. The architecture is good. Ship it. Then harden it.*
