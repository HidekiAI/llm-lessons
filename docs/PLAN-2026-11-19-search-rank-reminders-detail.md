# PLAN 2026-11-19 detail: evidence for rank search by reminders (issue #19)

TL;DR: the premises, tests, provenance and gate history behind [the plan](PLAN-2026-11-19-search-rank-reminders.md). The plan says what to
do; this file says why each claim holds and how each step is proven. Detail below.

## Premises

- MEASURED: hook ordering is `order_candidates` (`src/hook.rs:164-190`): partition by current repo, then
  `fn_most_bypassed_first` (`hook.rs:178`, `sort_by_key(Reverse(bypassed))`, stable so score order breaks ties) per group,
  `take(max_results)`. Repo boost stays (D4 only removes it from MCP).
- MEASURED: hook pool is `store::search_all(opened, fts, max_results.saturating_mul(BOOST_POOL_FACTOR))` then
  `shared_weight >= MIN_SHARED_WEIGHT` (`src/hook.rs:61-67`; `BOOST_POOL_FACTOR = 4`, `hook.rs:31`;
  `MIN_SHARED_WEIGHT = 4`, `hook.rs:87`; `shared_weight`, `hook.rs:114`; `user_prompt_submit`, `hook.rs:43`).
- MEASURED: `store::search` (`store.rs:407`) runs `ORDER BY score LIMIT ?2` (`store.rs:428-429`, retired lessons
  hidden by `superseded_by IS NULL`); `store::search_all` (`store.rs:453-466`) calls it per file, sorts by bm25
  `total_cmp` ascending (lower is better, `store.rs:463`), truncates to `limit` (`store.rs:464`).
- MEASURED: MCP `search_lessons` (`src/mcp.rs:344-365`) calls `store::search_all(..., arguments.limit.unwrap_or(mcp_config.max_results))`
  with no ordering step; its schema has `query`, `limit`, `domains`, `raw` (`mcp.rs:217-225`; struct `mcp.rs:262-268`).
- MEASURED: CLI `run_search` (`src/main.rs:730-766`) calls `store::search_all(&opened, fts_query, limit)`;
  `SEARCH_DEFAULT_LIMIT = 10` (`main.rs:24`); `Search` args at `main.rs:81-95`.
- MEASURED: `Lesson` carries `bypassed: i64` and `last_bypassed_at: Option<String>` (`store.rs:46,48`; set by #12 and #17,
  shipped). The stamp is fixed-width UTC ISO text, so text order is time order (`docs/PLAN-2026-11-18-last-bypassed-at.md`,
  premise 1). `Option<String>` orders `None < Some`, so a descending compare puts a stamped lesson before an unstamped
  one and the later stamp first.
- MEASURED: the hook test `more_bypassed_ranks_first_and_equal_counts_keep_score_order` (`hook.rs:701`) gives the
  tied pair `last_bypassed_at` values opposite to score and asserts score order. D3 reverses that rule, so this test is
  CHANGED by S2 (its expected order flips for the tied pair, and so does the cut assertion at `hook.rs:731-736`,
  `most_reminded` `["second","fourth"]` becoming `["fourth","second"]`); it was the guard of #17 that "ranking does not change yet".
  S2 also renames that test (its name says equal counts keep score order, which becomes false) and rewrites its comment
  at `hook.rs:702-703`, which states the old rule.
- MEASURED 2026-11-20 (`src/query.rs`): `git` and `push` are not in `STOPWORDS` (`query.rs:25`) and pass
  `MIN_TERM_CHARS = 2` (`query.rs:13`), so a "git push" query yields two usable terms.
- MEASURED: tests are in-source `#[cfg(test)] mod tests` (`#[cfg(test)]` at `hook.rs:245`, `mcp.rs:391`, `store.rs:616`, `main.rs:821`; each `mod tests {` is the next line) plus
  integration files in `tests/` (`cli.rs` runs the real binary). `tests/no_magic_numbers.rs` fails on any non-0/1 literal
  outside a named `const`, so every number in new code and tests is a `const`.
- MEASURED: `scripts/setup.sh` never overwrites an existing `SKILL.md` (README line 51). An existing install keeps the old
  skill text until the owner updates it (see follow-ups in the plan).
- MEASURED: `src/` has no `include_str!` of the skill today; the only one is `src/config.rs:379`
  (`include_str!("../docs/config.sample.toml")`), so from `src/main.rs` the skill path is `../skills/lessons/SKILL.md`.
- MEASURED: `gh pr list --repo HidekiAI/llm-lessons --state all` is empty (see Provenance).
- UNVERIFIED: that the T5 ranks (7 and 26) still hold on the owner's live DBs; they are the ticket's numbers, not
  re-run here. The tests use fixtures instead.
- UNVERIFIED: whether `lessons search` JSON output under the flag breaks a consumer; none found by
  `grep -n "search" scripts/ skills/` (only the skill text and README mention it).

## Tests

Mutation runs: each mutation row is run per the Falsifiability bullet below (scratch copy, stderr compile-error check,
`cmp` restore); no row restores with `git checkout`.

In-source unit tests (the repo's pattern, `#[cfg(test)]`); the CLI and skill checks are integration/in-source in the
files named. Fixed stamp strings (`EARLIER = "2026-01-01T00:00:00Z"`, `LATER = "2026-06-01T00:00:00Z"`) and named
counts (`FEW_REMINDERS`, `MORE_REMINDERS`), because `no_magic_numbers` rejects literals.

| Check | Serves | Mutation that must turn it red |
|---|---|---|
| store: `sort_by_reminders` puts counts 3, 1, 0 first in that order whatever the incoming score order | D3, D1 | sort ascending; drop the bypassed key |
| store: equal counts, `LATER` before `EARLIER` before `None`, whatever the incoming order | D3 | compare `last_bypassed_at` ascending; drop the second key; `None` first |
| store: equal count and equal stamp keep incoming score order (stable); tested on `sort_by_reminders` in isolation over a hand-built `Vec<SearchHit>` with explicit `score` fields, no database. Fixture: 3 hits with equal count and equal stamp, ids descending against the incoming score order | D3 | add an id tiebreak to the comparator. MEASURED 2026-11-20 (scratch `rustc` 1.95.0 program, lists of 3 to 200 equal-key items, ids against incoming order): the id tiebreak differs from the stable result at every size, so this mutation is red; a key-only `sort_unstable_by` matched the stable result at every size, so it is NOT a valid mutation here |
| store: `reminder_pool` with `score_pool` 1 over 3 matching lessons where the reminded one has the worst score: returns it plus the best; duplicates collapsed when the reminded one is also in the top | D2, T5 | drop the reminded-only half; drop the dedup (shows twice) |
| store: `reminder_pool` skips a retired (`superseded_by`) reminded lesson | D2 | drop `superseded_by IS NULL` from the reminded query |
| store: with `REMINDED_POOL_CAP + 1` matching reminded lessons, the reminded half adds at most `REMINDED_POOL_CAP` | D7 | drop the limit from the reminded query |
| hook: lesson with bypassed 3 at score rank beyond `max_results x BOOST_POOL_FACTOR` and sharing 4 words with the prompt is printed | D2 | revert S2's pool to `search_all` |
| hook: same lesson sharing too few words is NOT printed (filter still applies; extends `hook.rs:521`, MEASURED: `a_bypassed_lesson_that_fails_the_relevance_filter_is_still_not_printed` sets `bypassed = 9` on every lesson, sends the one-word prompt `perl`, asserts empty output; it is a one-word case, not 2) | D2 | skip the filter for `bypassed >= 1` |
| hook: `hook.rs:701` updated and renamed, comment `hook.rs:702-703` rewritten: tied pair now ordered `LATER` first against score order | D3 | remove the stamp key |
| hook: current-repo lesson still beats a higher count (`hook.rs:740`, unchanged) | D4 scope | drop the partition |
| mcp: `search_lessons` returns a bypassed-3 lesson ranked below `limit` by score, first (extends `mcp.rs:644`); two reminded lessons with equal counts come back newest stamp first | T1, D3, D4 | call `search_all` (old path); drop the stamp key |
| mcp: an unreminded lesson with a better score and a `context` naming the test process's current directory (built at runtime from `std::env::current_dir()`) never outranks a reminded one | D4 | pass `Some(&current_dir)` (the `Option<&Path>` parameter at `hook.rs:166`, from `std::env::current_dir()`) to `order_candidates` (the old path, which boosts); temporarily wire `search_by_reminders` to that private `hook.rs` function to try it |
| mcp: weak match with count 9 sharing one word of a 4-word query is excluded (D5) | T2, D5 | skip the filter |
| mcp: query "git push"-shaped (2 terms) still finds a reminded lesson sharing both (D5 bar) | T5, D5 | use fixed `MIN_SHARED_WEIGHT` as the bar |
| hook: `query_weight` of one identifier-like term (`not_found_or_no_access`) equals `MIN_SHARED_WEIGHT`, of two ordinary words equals 2 (`2 x ORDINARY_TERM_WEIGHT`), and a reminded lesson sharing the lone identifier is returned (bar = `min(4, 4)`) | D5 | give an identifier term `ORDINARY_TERM_WEIGHT` in `fn_term_weight` (the lone-identifier query then has bar 1 and the equality goes red); sum over the lesson text instead of the query terms |
| cli (`tests/cli.rs`): without the flag, a reminded lesson stays in text-score order and an out-of-limit one stays absent (`search --limit 1`) | T3, D1 | make `run_search` always call the reminder path |
| cli: with `--by-reminders --limit 1` the reminded lesson is the one printed, in `--format json` too | D1, T6 | ignore the flag in `run_search` (`main.rs:749-758`, which computes `hits` once before branching on format at `main.rs:759-765`, so the JSON and text halves both go red) |
| cli (`tests/cli.rs`): the same `search --by-reminders --format json` run twice returns the same ids in the same order | D3 (back-to-back repeat) | add an id tiebreak to the `sort_by_reminders` comparator. The fixture holds three lessons with equal `bypassed` and equal stamp, distinct text scores, ids running against score order; the test asserts the ids come back in score order both times (that order assertion is the one this mutation turns red; the run-1-equals-run-2 comparison alone would stay green) |
| cli: `--by-reminders --raw` runs (no filter, D5) and returns the reminded lesson first | D1, D5 | apply the filter to raw queries |
| skill (`main.rs` tests, name starts `skill_`): `include_str!("../skills/lessons/SKILL.md")` contains `lessons search --by-reminders`; the path resolves from `src/main.rs` and the file is tracked | D1 | delete the flag from SKILL.md |

Test classes (testing.md):

- Race: not forced, by decision D6. A search is read-only SQL on separate connections; a concurrent `bump_bypassed` only
  changes the count between two reads, and each file is read in one statement per query, so a hit is never half-updated.
  The one cross-statement window (top-N query, then reminded query, inside `reminder_pool`) is accepted: the loser acts as
  if it ran a second later, serially, and the result is still a valid ordering of rows that existed.
- Back-to-back repeat: the same search twice returns the same list (a test in `tests/cli.rs` runs it twice and compares
  JSON ids). Repeat-after-refusal does NOT apply: search has no refusal path (it returns a list or a hard error), so
  there is no blocking condition to change between two runs. A bump between two runs is a separate ordering check, not
  a substitute for it.
- Non-determinism: no clock or randomness in the code under test; stamps are fixed strings; ties are broken by the
  stable sort over score, which is deterministic for equal bm25 only if the incoming order is. Database-backed tests use
  distinct scores; the equal-score stable tie is tested on `sort_by_reminders` alone, over a hand-built `Vec<SearchHit>`
  with explicit scores (no bm25 involved), so no fixture has to force equal scores.
- Layer: ordering and pool are unit (store, hook, mcp: no wire needed); flag wiring and skill text are the CLI layer
  (the real binary in `tests/cli.rs`). No E2E beyond that: the repo has none.
- Falsifiability: every row above names its mutation; run each, and check stderr for compile errors first: a mutation
  that does not compile is a void experiment, not a red test. Classify with `grep 'error\[E'` on stderr, not `grep
  '^error'` (cargo also prints `error: test failed` for a plain red test), and run the unmutated baseline first (MEASURED
  2026-11-20: `lessons show 01M75XD5FNQ6XC91E9Z93MK3NF`, "Mutation runner read failing tests as compile errors"). The tests of S1-S4 live in-source in the same files as the new
  code, so never restore with `git checkout -- <file>` (it would wipe the step's own uncommitted work). Instead: copy the
  file to a scratch path before mutating (`cp <file> <scratch>/<name>.orig`), mutate, run, copy it back
  (`cp <scratch>/<name>.orig <file>`), and prove the restore with `cmp <file> <scratch>/<name>.orig` (exit 0) before the
  next mutation.
- MEASURED (`src/store.rs:407-431`): `search` binds `?1` = `fts_query`, `?2` = `limit` and nothing else, so an
  `only_reminded` mode that appends the literal `AND l.bypassed >= 1` to the SQL text adds no parameter and leaves the bind
  order unchanged. UNVERIFIED by execution: no build was run for this plan.
- MEASURED (`src/db.rs:327`): `last_bypassed_at` is added as `TEXT` with no `NOT NULL` and no `DEFAULT`, so SQLite fills old
  rows with NULL, and `lesson_from_row` (`store.rs:93`) reads it as `Option<String>`, i.e. `None`, not an empty string.

## Provenance

- Lines changed and blame (all HidekiAI-WORK, all INHERITED, `git blame --date=short`, checked 2026-11-20):
  `hook.rs:53-75` `e8bed74` 2026-11-10, `e0b8bff` 2026-11-12, `8f1d9db` 2026-11-10 (one line), `96156b4` 2026-11-18;
  `hook.rs:164-190` `e8bed74` 2026-11-10, `96156b4` 2026-11-18; `hook.rs:701` `96156b4`;
  `mcp.rs:344-365` `6190ca5` and `8f1d9db` 2026-11-10; `main.rs:730-766` `0f7c1f5` 2026-11-10, `main.rs:24` `497ce75` 2026-11-10;
  `store.rs:407-466` `0f7c1f5` 2026-11-10; `skills/lessons/SKILL.md:14` `8e7c99e` 2026-11-12 (later edits elsewhere in
  the file: `6b30a01`, `7aa0442`, `265a081` 2026-11-18); `README.md:76` `df8e60e` 2026-11-10, `README.md:124` `265a081`
  2026-11-18, `README.md:269-270` `24126ee` 2026-11-18.
- Ticket history: #12 (bypassed counter and hook ranking, `cbc892e` to `96156b4`, last fix commit `7aa0442`), #17
  (`last_bypassed_at`, `f0ccf88` to `f966de6`, last fix commit `24126ee`;
  it said "Ranking does not use it yet: see #19"), #34 (session-start hook; says "#19 ranks by bypassed, but only
  among lessons that already matched"; out of scope here, it reuses `sort_by_reminders` later).
- PRs: none. MEASURED 2026-11-20: `gh pr list -R HidekiAI/llm-lessons --state all --limit 50` printed nothing, so no PR
  review threads exist behind any changed line.
- Searched: issue #19 and its comment, issues #12, #17, #34, `git log`/`git blame`, PR list (above). Not searched: chat
  outside the ticket; commit-message-only discussion beyond the hashes above; the owner's live DB contents. This repo has
  no Jira or Confluence.

## Plan gate

Gate outcome: plan gate iteration 3 scored 94/100 on 2026-11-20 (pass 90); @me accepted it ("close enough, I'll take
94/100"). The iteration-3 findings and the self-review items were handled in one editing pass 2026-11-20: mutation
restore via scratch copy plus `cmp` (never `git checkout`), tie fixture stated, `--raw` labelled an existing flag
(MEASURED `main.rs:90-92`), compile-error check cited with its lesson, `query_weight` named and owned by S3 with an
identifier-weight test, README ordering sentence and the stale `hook.rs:58-60` comment assigned (S6, S2), D7 count
dated, T4 quoted exactly, non-executable mutations removed. No code is written. @me 2026-11-19: "not coding today; just
place all the docs in repos, I may continue working from home".

- 2026-11-19 iteration 1: 84/100 (Traceability 31/35, Coverage 21/25, Minimality 12/15, Grounding 7/10, Provenance
  13/15; lost 16). No CRITICAL, no UNCOVERED cap. Q1 was open during scoring; now answered by D5.
- 2026-11-20 iteration 2: 91/100 (Traceability 33/35, Coverage 22/25, Minimality 14/15, Grounding 9/10, Provenance 13/15).
- 2026-11-20 iteration 3: 94/100 (Traceability 34/35, Coverage 23/25, Minimality 14/15, Grounding 9/10, Provenance 14/15).
  Accepted by @me.
- After the gate: four independent re-reviews, with their findings fixed in `7f53dc0`, `5047526` (adds the step ledger),
  `fe685f9` and `9e5e711`. A fifth on 2026-12-01 scored 92/100 (pre-push bar 95). Its findings were S0/S7 missing from
  Steps, the plan's length, this stale status, a garbled S5 cell, off-by-one `main.rs` lines, and the `order_candidates`
  argument type. They were fixed in `b84fccf`, which also split the evidence into the detail doc. A sixth on
  2026-12-01 scored 94/100. Its findings were a wrong `mcp.rs` line, "S1-S6 are the code steps", this section's
  "Current step" label, the unnamed fix commit, and one overlong Design bullet. They were fixed in the commit after
  `b84fccf`.

Iteration-2 to-do, all APPLIED 2026-11-20:

- Line refs fixed and re-checked against the source (`BOOST_POOL_FACTOR` `hook.rs:31`, `MIN_SHARED_WEIGHT` `hook.rs:87`,
  `mcp.rs:644`, `store.rs:46,48`; the old `hook.rs:666-667` was a test fixture, replaced).
- D5 cited where the bar and the `--raw` skip are used (Design, S3, S4, tests); README scope cut to four sites, each tied
  to a ticket line (S6, D8); the rest moved to follow-ups.
- Vacuous MCP "no repo boost" test replaced (mutation: call `order_candidates` with the current directory).
- Every "Done when" asserts a nonzero passed count; full `cargo test` before each commit (S-steps header).
- Repeat-after-refusal stated as not applicable (Test classes).
- Race inside `reminder_pool`: accepted, D6. Reminded-only query bounded: D7 (cap 100, measured 4 to 5).
- S5 skill test: `include_str!` path checked from `src/main.rs`; Provenance blame extended (`8f1d9db`, README, SKILL.md).
- After the plan passes: record each gate finding as its own issue (the `plan-ticket-gate` Persist rule), see TODO step 4 of the plan.
