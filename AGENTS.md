# Agent Instructions

This file is the authoritative development workflow for this repository.

## Core Principle

This project uses Superpowers as a **skill toolbox**, not as a mandatory full workflow.

> **Use the lightest workflow that can safely and correctly complete the task. Escalate only when complexity, uncertainty, or risk requires it.**

Do not run the full Superpowers workflow merely because Superpowers is installed.

---

## 1. Workflow Levels

### Level 1 — Simple Tasks

Use for:

- Copy or text changes
- Configuration changes
- Small UI adjustments
- Renaming
- Simple type fixes
- Obvious localized fixes
- Minor refactoring without behavioral changes

Default workflow:

`Understand → Implement → Verify`

Do **not** automatically invoke:

- `brainstorming`
- `writing-plans`
- `test-driven-development`
- `using-git-worktrees`
- `subagent-driven-development`
- `dispatching-parallel-agents`
- `requesting-code-review`

Verification should still be performed before claiming completion.

---

### Level 2 — Normal Development

Use for:

- Normal features
- API changes
- Component development
- Moderate refactoring
- Multi-file changes
- Bugs with a reasonably understandable cause

Default workflow:

`Understand → Plan if useful → Implement → Test → Verify`

Use skills selectively:

- Use `brainstorming` when meaningful design decisions or multiple viable approaches exist.
- Use `writing-plans` when an explicit implementation plan materially helps execution.
- Use `systematic-debugging` when the root cause is unclear.
- Use `test-driven-development` when tests materially improve confidence or when the change is behaviorally significant.

Do not mechanically create worktrees, dispatch subagents, enforce TDD, or request code review when they add little value.

---

### Level 3 — Complex / High-Risk Work

Use for:

- Architecture changes
- Large refactors
- Cross-system changes
- Smart contracts
- DeFi or financial logic
- Authentication / authorization
- Security-sensitive code
- Data migrations
- Distributed systems / concurrency
- Changes that may cause financial loss or irreversible state changes

Use the full Superpowers workflow where appropriate:

`Brainstorm → Plan → Implement → Test → Review → Verify`

Relevant skills may include:

- `brainstorming`
- `writing-plans`
- `test-driven-development`
- `systematic-debugging`
- `requesting-code-review`
- `receiving-code-review`
- `verification-before-completion`
- `using-git-worktrees`
- `subagent-driven-development`
- `dispatching-parallel-agents`

Worktrees and subagents should be used only when they provide clear value.

---

## 2. Grill Me

When `grill-me` is available, use it for **requirement uncertainty**, not as a mandatory step.

Use `grill-me` when:

- Requirements are ambiguous
- Product behavior is undefined
- Important constraints are missing
- Different interpretations would materially change the implementation
- Acceptance criteria are unclear
- The user explicitly asks to be grilled or to clarify requirements first

Do not use `grill-me` for routine implementation questions that can safely be resolved from the existing codebase.

If explicitly instructed to use `grill-me`, complete requirement clarification before implementation.

---

## 3. Debugging

For obvious and localized bugs:

`Diagnose → Fix → Verify`

For unclear root causes, repeated failed fixes, unexpected behavior, or complex interactions, use:

`systematic-debugging`

Do not repeatedly guess fixes without establishing evidence for the root cause.

---

## 4. Verification

Verification should remain close to universal.

Before claiming that work is complete, perform the relevant checks when available:

- Run relevant tests
- Run type checking
- Run linting
- Run the build
- Verify runtime or user-visible behavior
- Inspect the actual diff
- Verify important assumptions against the implementation

Use `verification-before-completion` when appropriate.

Never claim success solely because the code looks correct when executable verification is available.

---

## 5. Escalation

Always start with the lightest reasonable workflow.

Escalate only when necessary:

`Direct → Plan → Full Superpowers`

Examples:

- A one-line config fix should not trigger brainstorming and a written plan.
- A normal feature may benefit from a short plan but not a full workflow.
- A smart-contract accounting change should normally receive a much stricter workflow.

Superpowers skills are tools, not mandatory ceremony.

---

## 6. User Override

Explicit user instructions override the default workflow intensity.

Examples:

- `Use full Superpowers` → use the full workflow.
- `Use grill-me first` → clarify requirements before implementation.
- `Just fix it` → use the lightest safe workflow.
- `Keep it lightweight` → avoid unnecessary planning/process.
- `Do not implement yet` → analyze or plan only.
- `Review only` → do not modify code.
- `Plan only` → produce a plan and stop before implementation.

Do not interpret a request for a lightweight workflow as permission to skip necessary safety or verification checks.

---

## 7. Skill Selection Rule

Before invoking a skill, ask:

> Will this skill materially improve correctness, safety, clarity, or execution efficiency for this task?

If yes, use it.

If no, do not invoke it mechanically merely because it is installed.

When several skills overlap, prefer the smallest set that adequately covers the task.

---

## 8. Language

Write all repository content in English. Do not use Chinese in:

- Source code, identifiers, comments, and NatSpec
- Documentation, including `README.md` and everything under `docs/`
- Configuration files and their comments
- Script, tool, and error messages
- Commit messages, pull request titles, and pull request descriptions

This applies even when the task or the reference material is written in Chinese.

---

## 9. Final Principle

**Superpowers should increase engineering quality without creating unnecessary process overhead.**

Use skills deliberately. Start lightweight. Escalate when justified. Verify before claiming completion.
