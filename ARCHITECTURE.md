# Memory Architecture — Design Notes
> Created: 2026-03-16
> Context: embedding stack is live (nomic-embed-text via Ollama), deciding how to organize memory files going forward

## The Core Insight

With semantic search, **file count stops being the problem.** Before embeddings, you needed few, curated files because retrieval was grep/keyword. Now you can have 500 files and still surface the right one in milliseconds.

The question shifts from "how do I keep files few?" to "how do I make files *findable and coherent*?"

## Current State (the mess)

```
memory/
├── 2026-02-10.md ... 2026-03-16.md    ← ~50 daily files
├── 2026-02-28-auto-archive.md ...     ← ~15 auto-archives (redundant?)
├── ai-economics-2026-02-27.md         ← one-off topic files
├── contacts/
├── decisions/
└── projects/
    ├── maxrisk.md
    ├── local-compute.md
    └── (5 files)
```

Problems:
- Auto-archive files duplicate daily files (same content, different name)
- Topic files scattered at root level
- Projects/ is thin — major projects lack proper context files
- No clear hierarchy between "raw log" vs "curated knowledge"

## Proposed Architecture

Two-tier model: **raw logs** (append-only, never curated) + **knowledge base** (maintained, always fresh):

```
memory/
├── daily/                          ← raw daily logs, append-only
│   ├── 2026-03-16.md
│   └── ...
├── projects/                       ← per-project living docs
│   ├── local-compute.md            ← hardware, models, cluster state
│   ├── maxrisk.md
│   ├── memory-architecture.md      ← this file
│   └── ...
├── contacts/                       ← people, relationships
├── decisions/                      ← significant choices + reasoning
└── MEMORY.md (root)                ← slim index, pointers only
```

Key change: **daily files move into `daily/`**, auto-archives get retired (semantic search makes them redundant).

## What Goes Where

| Content | File | Why |
|---|---|---|
| What happened today | `daily/YYYY-MM-DD.md` | Raw log, never edited after the day |
| Project state, decisions, config | `projects/<project>.md` | Living doc, updated in place |
| Person's details, preferences | `contacts/<name>.md` | Stable reference |
| "We decided X because Y" | `decisions/<topic>.md` | Rationale, dated |
| Quick index for human scanning | `MEMORY.md` | Slim, pointers only |

## What nomic-embed-text Changes

Without embeddings: you need MEMORY.md to be comprehensive because it's the only thing retrieved.

With embeddings: MEMORY.md stays slim (index only), detailed context lives in project files, and `memory_search` finds it semantically. Example:

- Query: "embedding model for memory search" → hits this file
- Query: "what GPU does Framework1 have" → hits `projects/local-compute.md`
- Query: "what did we decide about git push" → hits `decisions/` or `AGENTS.md`

The daily files become a searchable archive. You don't need to curate them — the embeddings do that work.

## Auto-Archive Files — Retire Them

The `*-auto-archive.md` files were created when we had no semantic search. They were a workaround: compress context before it got too long. Now they're just noise.

Plan: leave existing ones in place (don't delete history), stop creating new ones. The embedding index will cover daily files directly.

## Will There Be a Bazillion Files?

Yes, intentionally. At ~1 file/day, that's 365 files/year for daily logs alone. Plus projects, contacts, decisions.

That's fine. nomic-embed-text at 8192-token context handles full files without chunking. A search across 500 files is milliseconds. The index lives in SQLite on disk.

The mental model shift: stop thinking of memory/ like a folder you browse, start thinking of it like a database you query.

## Migration Plan (when ready)

1. `mkdir memory/daily && mv memory/2026-*.md memory/daily/`
2. Update MEMORY.md to point to `daily/` for daily logs
3. Trigger a memory reindex in OpenClaw (or wait for next heartbeat)
4. Stop creating auto-archive files

Not urgent — current structure works fine with embeddings. Do it when it's annoying, not before.
