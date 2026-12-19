Check this plan for issue #__ISSUE__ in __REPO__ against the code it cites. Do not edit anything. Do not delegate further.

Read the ticket (body and comments, pasted below, at the start of the extra lines: your sandbox prints nothing for `gh issue view`) and every file the plan names, at __BASE__, in your working directory. You check by reading and searching code; the lane builds and runs the Gate, so your report needs no build or test output. Gather in batches: put every grep, `git show` range and `sed` slice one question needs into a single Bash call, and read the pack (`__PACK__`) before any of them.
__EXTRA__

The pool is the `delegate models` ALLOWED column, and a model in it needs no `--model-ruling`. It includes Claude Haiku 5.5 (`claude-haiku-5-5`), Sonnet 5.5 (`claude-sonnet-5-5`) and Opus 5.5 (`claude-opus-5-5`). A model outside the pool needs one. Only flywheel, surveyor or switchyard can set `ruling.<slot>` from a ruling comment posted by that role. A lane never sets it itself. The role runs `tkt-state <state file> set ruling.<slot> <comment URL>`.

## Plan

Read the plan at `__PLAN__` before anything else, and reread it after any compaction. If it can't be read, stop with `STATUS: NEEDS_CONTEXT`; work only from the file, never from memory of it.

## Report

Max 300 words, one line each: what, where, the smallest fix, and `core` (it contradicts the ticket or a doc, invents behaviour a person or a calling model sees, or leaves a hazard unruled) or `non-blocking`.
1. Contradictions between the plan and the ticket, the docs or the code.
2. Rulings the plan makes without listing them under Rulings, and each ruling on behaviour a person or a calling model sees that no ticket line, doc or earlier ruling on the ticket decides.
3. A rule under Rules this ticket implements that is not quoted word for word from its cited file and section at __BASE__ (a sentence found only on another branch or an open PR fails), or a governing rule the ticket or its docs state that the plan leaves out.
4. Design-level over-engineering: a new abstraction, dependency or configuration the ticket doesn't need.
5. Each invariant under Interfaces: construct an input that breaks it. Read the build profiles first: `panic = "abort"` voids a panic-safety invariant. Report the breaking input, or the strongest input you tried and why the invariant holds against it.
6. An open design choice in Review Focus: a hazard the plan names without a ruling or an invariant.
7. A Rung lower than the plan's own Interfaces and Review Focus call for: `strong` for state carried across calls, concurrency or timing, replay, or a rule with several cases; `frontier` for cross-cutting design.
8. A file the change reaches that Files leaves out: search the repo for each changed symbol, signature, type, listed value and behaviour, and name each caller, test, rules or lint file, doc or dependency manifest missing from Files whose existing code the change rewrites; an additive registration edit (a new enum variant, match arm, struct field, `mod` line, slash-table entry, test function or docs section) is not a miss. When the plan bounds Files with a compiler cross-check that applies only part of its type change, name the tasks whose retype the check left out: that check is a floor, not a bound. Also name a Gate line that writes out by hand the steps of a gate script the workflow doc names (assignments in front of the script that only cap parallelism or caching are not one; name any other assignment there, such as one that filters tests or sets features, flags, a profile or a target directory), each package in Files that the Gate line doesn't format, lint or test (for a gate script, read the script for what it runs), and each Gate command that runs tests through a runner other than the one the workflow doc names. Name each task whose gate fails on its own, such as one adding an API that only a later task uses (a dead-code lint fails).

9. When the ticket cites a failure location (a file:line of a panic or assert): does the plan's repro fail there? Quote the repro and the line and report the evidence. A repro that fails elsewhere is `core`.

A line asking for a mechanism without naming the test helpers it rejected is not a finding. Read the helper's body, not only its doc comment.

Cause first: when the plan's cause is unproven, report it as a probe to run, with the command, not as a plan edit to make.

Settled lines: where the extra lines list a plan line as settled by a ruling and you disagree with it against the code, report a `non-blocking` line that opens with `flag <ruling id>`, never a `core` fix on the plan: only the ruling's author can retire it.

`PLAN OK` when items 1–4 and 6–9 find nothing and every invariant held under item 5. The report's first line is then exactly this, with nothing before or after it on that line:

```
PLAN OK
```

A script reads that line; anything else on it, such as `No findings.` or `STATUS: PLAN OK`, records the plan as failed. List the item 5 attempts below it. The STATUS line is a separate line at the end of the report.
