# The model pool, in one place. mkbrief.sh fills __POOL__ in every template from
# the first non-comment line below, so a pool swap is one edit here.
#
# Why: switchyard #1065. The pool used to be written out in template-tkt.md,
# template.md and template-pi.md, in three different wordings, plus the
# `tkt-start --model ROLE=ID` flags a peer types by hand. On 2026-11-03 the
# owner moved worker load off Claude, the swap went into the fill-brief template
# only, and two hours later mkbrief built two plan-only lanes with a Sonnet
# planner -- the entire model cost of that round, so the swap missed the one
# thing it was for. It was caught by reading the built brief before launching,
# which nothing requires.
#
# One line, because mkbrief substitutes it with sed. Keep it a line. On allowed-pool changes, update these three pins: delegate/src/config.rs tests `bundled_allowed_pool_is_exactly_the_reviewed_models` and `bundled_tiered_models_outside_the_allowed_pool_are_exactly_the_expected_rows`; delegate/tests/cli_e2e.rs test `model_pool_ruling_run_resume_and_model_check_contracts`.
standard and strong/build/fix claude-sonnet-5-5 (owner 2026-12-11). Escalations: claude-opus-5-5, flywheel's call. Reviews, Verifiers, 2nd opinions: fiber/codex/gpt-6.1-terra, or fiber/codex/gpt-6.1-sol when hard, on another family than the lane's, with --model-ruling https://github.com/aakshintala/switchyard/issues/2365#issuecomment-7626556319. If Claude is refused or out: builds fiber/codex/gpt-6-luna:xhigh, reviews opencode-go/deepseek-v4.1-flash, then opencode-go/glm-5.3-flash. Ticket notes' MODEL ROUTING line overrides this pool. Never cursor.
