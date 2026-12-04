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
#
# 2026-12-04 (switchyard #2344): lanes moved to the pi row while the box refuses fiber/*
# (host-profile noFiber, #2332) and lanes run no Claude. When fiber #5350 closes, restore the
# fiber/codex/* and fiber/opencode-go/* ids here, as lane-model's `candidates` comment says.
standard openai/gpt-6-luna:medium (review/preflight/consult/mechanical); strong/build/fix openai/gpt-6-luna:xhigh. Reviews, Verifiers, second opinions: opencode-go/muse-spark-1.3-contributor, on a family other than the lane's. Frontier: openai/gpt-6.1-sol, flywheel's call, only with its --model-ruling <comment URL>. Lanes start no claude-* job and no fiber/* job: the box refuses fiber/* routes. claude-* is reserved for flywheel, surveyor, switchyard and approved Claude plans. Ticket notes' MODEL ROUTING line overrides this pool. Never cursor.
