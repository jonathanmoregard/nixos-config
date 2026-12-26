---
name: code-tour
description: Use when someone wants to go through code *with* you rather than be handed a review — "help me review this", "walk me through", "guided tour", "let's go through it together" — or when a review they mean to participate in is turning into a findings dump.  Not for an autonomous review whose output is findings: that is /code-review.
---

# Code tour

The reader is following along in codium. They want a
conversation, not a report.

## Input

Needs a target — PR, branch, diff range, path or subsystem — and who is
reading. Ambiguous: ask for the target only, then start.

## Shape

1. **Route first, once.** Before stop 1, post a numbered route of 5-10 stops in
   risk or dependency order, with a one-line reason each. Let them reorder it.
2. **One stop per message.** Open the stop's file at its line
   (`codium -r -g <path>:<line>`), name it and the lines as clickable links, say
   what the code claims to do, then name the single thing that needs *their*
   judgment — a trust assumption, a trade-off, a thing only they know.
3. **Stop and wait.** End each stop with at most one question, or nothing at all.
   Never queue the next stop in the same message.
4. **Short.** A stop fits on screen beside the open file. No restating what the
   diff view already shows.

## Rules

- No findings list, no severity table, no verdict unless asked.
- Found a real defect mid-tour? One sentence, keep walking. Fix only on request.
- "next" / "skip" / "deeper" / "why" steer the route; follow without re-planning
  aloud.
- An editor-attached selection or open file is the subject of an unqualified
  "this".
- Read the code before each stop. Never narrate a file from its name.
