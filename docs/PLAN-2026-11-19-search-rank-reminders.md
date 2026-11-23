# PLAN 2026-11-19: rank search by reminders (issue #19)

TL;DR: one shared ordering (`bypassed` desc, then `last_bypassed_at` desc, then text score) in `store.rs`, used by the
hook, MCP `search_lessons` and a new CLI flag `--by-reminders`. A reminded lesson (bypassed >= 1) joins the candidate
pool whatever its text rank, so it can no longer fall off the limit cut. Plain `lessons search` is unchanged; the shipped
skill tells agents to pass the flag. Detail below.

## TODO (resume here, in order)

Status 2026-11-20: plan only, no code. Branch `feat/search-rank-reminders`. Gate iteration 3 scored 94/100 (pass 90) and
@me accepted it ("close enough, I'll take 94/100"); the iteration-3 findings were handled in a later editing pass (see
"Plan gate"). Scores are listed there.

1. `git switch feat/search-rank-reminders && git pull origin feat/search-rank-reminders`.
2. DONE 2026-11-20: iteration-2 to-do applied (see "Plan gate").
3. DONE 2026-11-20: `plan-ticket-gate` iteration 3 passed at 94/100, accepted by @me; its findings handled (see "Plan gate").
4. PENDING: record each gate finding (gate iterations 1 to 3 and the self-review) as its own issue (closed, with how it
   was fixed). The plan itself is committed.
5. Ask @me whether to code S1 (Rust) with the `coding-assistant` skill or have the assistant write it. Tests come
   first and the assistant writes them.
6. Code S1-S6 in order; full `cargo test` before each commit; self-review must reach a dev-score of 95/100.

## Requirements

From issue #19 (title: "feat(mcp): rank search_lessons by the bypassed count, like the prompt hook") and its comment:

- T1 "MCP search_lessons ranks by text score only. Give it the hook's relevance filter and order, so lessons agents keep
  forgetting rank first."
- T2 "search_lessons fetches a larger pool, applies the hook's relevance filter, then order_candidates, then cuts to limit."
- T3 "CLI lessons search keeps pure score: a person searching by hand wants the best text match."
- T4 "Should the MCP side also boost the current repo, like the hook does?" and "Should last_bypassed_at (#17) weigh in,
  so a recent reminder ranks above an old one?" (open questions, answered by D3, D4)
- T5 (comment) "Agents also call the CLI, and the hook reorders only inside its pool, so a much-reminded lesson can still fall
  off." Measured there: bypassed = 3, query "git push" is rank 7 (MCP limit 5 drops it, CLI shows it); query "tests pass"
  is rank 26 (MCP, CLI and the hook pool all drop it).
- T6 (comment) "Should the CLI also rank by bypassed, or take a flag the skill always passes? Should the hook's pool
  grow, or should high-count lessons skip the pool cut?"

Decided with @me 2026-11-19 (ticket-supported; answers T4 to T6):

- D1 "Flag, skill passes it": plain `lessons search` keeps pure text-score ranking for people; a new flag
  (`--by-reminders`) ranks by the bypassed count; the shipped skill (`skills/lessons/SKILL.md`) tells agents to always
  pass it.
- D2 "Reminded skip the cut": in the prompt hook, a lesson with bypassed >= 1 that passes the relevance filter joins the
  candidate pool whatever its text rank; the others stay capped at `max_results x BOOST_POOL_FACTOR`.
- D3 "Yes, newer first": at equal bypassed counts, the lesson with the later `last_bypassed_at` ranks first, then text score.
- D4 "No" repo boost for MCP: MCP `search_lessons` ranks by bypassed, then `last_bypassed_at`, then text score; no
  current-repo boost.
- D5 (@me 2026-11-19, answering Q1: T1/T2 say "the hook's filter", but T5's own "git push" has weight 2 and would return
  nothing under a fixed bar of 4) "Bar capped by query size": the CLI flag and MCP use the bar
  `min(MIN_SHARED_WEIGHT, total weight of the query's terms)`, so a 2-word query needs both words; `--raw` skips the
  filter (no terms to weigh; `--raw` is an existing `lessons search` flag, MEASURED `src/main.rs:90-92`, `raw: bool`,
  and an existing MCP argument, `mcp.rs:217-225`). The total weight comes from a new function (see Design,
  `query_weight`, owned by S3). Long queries stay as strict as the hook, which keeps `MIN_SHARED_WEIGHT` unchanged.

Decided with @me 2026-11-20 (gate iteration 2; design decisions, not ticket lines):

- D6 Race inside `reminder_pool` (top-N query, then reminded-only query, two statements): ACCEPTED. Several workspaces
  may run at once, but a collision is near impossible, and the loser behaves as if it ran one second later, serially.
  No extra test.
- D7 The reminded-only query is capped at `REMINDED_POOL_CAP = 100` (a named const in `store.rs`). MEASURED 2026-11-19:
  4 lessons had `bypassed >= 1` on 2026-11-19 and 5 on 2026-11-20 (`lessons list --limit 1000 --format json | jq
  '[.[]|select(.bypassed>=1)]|length'`; the count depends on host and domains read), so the cap is 20 to 25 times the
  real set. Making it configurable is a follow-up (below), not part of #19.
- D8 README/SKILL scope: only edits that document the three things #19 asks for (MCP ranks by reminder count; the hook
  finds reminded lessons even when their text score is low; plain CLI search stays text-ranked and the new flag turns on
  reminder ranking). Everything else moved to follow-ups.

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
  skill text until the owner updates it (see follow-ups).
- MEASURED: `src/` has no `include_str!` of the skill today; the only one is `src/config.rs:379`
  (`include_str!("../docs/config.sample.toml")`), so from `src/main.rs` the skill path is `../skills/lessons/SKILL.md`.
- MEASURED: `gh pr list --repo HidekiAI/llm-lessons --state all` is empty (see Provenance).
- UNVERIFIED: that the T5 ranks (7 and 26) still hold on the owner's live DBs; they are the ticket's numbers, not
  re-run here. The tests use fixtures instead.
- UNVERIFIED: whether `lessons search` JSON output under the flag breaks a consumer; none found by
  `grep -n "search" scripts/ skills/` (only the skill text and README mention it).

## Design

One ordering, one pool, three callers.

```rust
// store.rs (new, shared). Stable sort: equal keys keep the incoming score order.
pub fn sort_by_reminders(mut_hits: &mut [SearchHit]) {
    mut_hits.sort_by(|left_hit, right_hit| {
        right_hit.lesson.bypassed.cmp(&left_hit.lesson.bypassed)
            .then_with(|| right_hit.lesson.last_bypassed_at.cmp(&left_hit.lesson.last_bypassed_at))
    });
}

// store.rs (new). Top `score_pool` by score, plus up to REMINDED_POOL_CAP matching reminded lessons per file
// (D7), deduplicated, score-ordered.
pub fn reminder_pool(opened: &[(Domain, Connection)], fts_query: &str, score_pool: usize) -> Result<Vec<SearchHit>>;
```

- `search` (`pub`, `store.rs:407`) gets an `only_reminded: bool` parameter (adds `AND l.bypassed >= 1`; the caller passes
  `REMINDED_POOL_CAP` as the limit, D7) so the SQL stays one statement body. MEASURED 2026-11-20: it has 6 call sites,
  `search_all` (`store.rs:460`) and the test helper `search_ids` (`store.rs:968`) plus four direct test calls
  (`store.rs:1098`, `1109`, `1148`, `1160`); S1 updates all of them in the same commit. `search_all` keeps its own
  signature and its callers.
- `reminder_pool` = `search_all(score_pool)` chained with the reminded-only search of every file, deduplicated by
  `(domain, id)`, then `total_cmp` on score (the same order `search_all` returns). Its two queries are not one snapshot
  (accepted, D6).
- `hook::search_by_reminders(opened, search_text, fts_query, raw, limit)` (the caller passes the `fts_query: &str` it
  already built, so a stopwords-only query, where `fts_query_from_text` returns `None`, is handled by the caller as
  today (`main.rs:757-759`, `mcp.rs:362`: empty result, not an error), and each caller keeps its own error context,
  e.g. the CLI's `invalid FTS5 query from --raw` (`main.rs:752-754`); `search_text` is only for `terms_from_text`) (new, `pub(crate)`, in `hook.rs` because that file owns
  `shared_weight` and the relevance constants): `reminder_pool(limit.saturating_mul(BOOST_POOL_FACTOR))` (saturating like the hook at `hook.rs:64`; the MCP `limit`
  is caller-supplied, `mcp.rs:266`), relevance filter with the
  D5 bar (no filter when `raw`, D5), `sort_by_reminders`, `truncate(limit)`. Used by CLI `--by-reminders` and MCP.
  A move of the relevance code to its own module is a follow-up, not this ticket.
- D5 bar function (new, owned by S3, private in `hook.rs` beside `shared_weight` at `hook.rs:114`):
  `query_weight(query_terms: &[String]) -> usize` sums the weight of each term of `query::terms_from_text(search_text)`
  (`query.rs:62`; the hook already calls it at `hook.rs:48`) with the rule `shared_weight` uses inline today
  (`hook.rs:135`: `IDENTIFIER_TERM_WEIGHT` if `query::is_identifier_like`, else `ORDINARY_TERM_WEIGHT`). S3 extracts that
  rule into one `fn_term_weight` shared by both, so they cannot drift. The bar is `MIN_SHARED_WEIGHT.min(query_weight(..))`.
- Comment at `hook.rs:58-60` ("The pool is a deliberate bound, a latency and recall trade-off ... a lesson ... can rank
  below the pool and be missed"): becomes false after D2 for reminded lessons (they skip the cut), so S2 rewrites it.
- Hook: `user_prompt_submit` swaps its `search_all` call (`hook.rs:61`) for `reminder_pool` (D2);
  `order_candidates`'s inner `fn_most_bypassed_first` (`hook.rs:178`) becomes `store::sort_by_reminders` (D3). Repo
  partition, filter and `take` unchanged.
- Why not use `order_candidates` for MCP (T2 names it): it carries the repo boost, which D4 forbids for MCP.
  The shared piece is the sort inside it, so hook and MCP cannot drift apart.

## Steps

Each step is one commit; run the full `cargo test` (all targets, exit 0) before each commit. "Done when" is a command
that also proves tests ran: `<cmd> 2>&1 | grep -E 'test result: ok\. [1-9][0-9]* passed'` (a filter that matches zero
tests prints `0 passed` and must not count as done).

| Step | Change | Serves | Done when |
|---|---|---|---|
| S1 | `src/store.rs`: `sort_by_reminders`; `search` gains the reminded-only mode and its callers (`search_all`, `search_ids`, four test calls) are updated; `REMINDED_POOL_CAP`; `reminder_pool`; unit tests below | D2, D3, D7, T6 | `cargo test store::` passes at least one test (grep above); each S1 mutation in Tests goes red |
| S2 | `src/hook.rs`: pool via `reminder_pool`; `order_candidates` calls `sort_by_reminders`; rewrite the stale pool comment at `hook.rs:58-60`; change `hook.rs:701` test per D3; add the pool-cut test | D2, D3 | `cargo test hook::` passes at least one test; mutations red |
| S3 | `src/hook.rs`: `search_by_reminders` (`pub(crate)`, `shared_weight` stays private; bar and `--raw` skip per D5); new private `query_weight` and shared `fn_term_weight` (Design); `src/mcp.rs:356`: `search_lessons` calls it; no repo boost | T1, T2, D4, D5 | `cargo test mcp::` and `cargo test hook::` each pass at least one test (the `query_weight` test lives in `hook::`); mutations red |
| S4 | `src/main.rs` (tests in `tests/cli.rs`): `Search` gets `#[arg(long)] by_reminders: bool` (help: "Rank by how often the user had to remind the agent, then newest reminder; for agents"); `run_search` calls `hook::search_by_reminders` when set, else the unchanged `search_all` path. Bar and `--raw` skip per D5 | D1, D5, T3, T6 | `cargo test --test cli` passes at least one test; mutations red |
| S5 | `skills/lessons/SKILL.md` line 14 (and a new `skill_` test in `src/main.rs`, none exists today) (step 1 of "Before a task: search"): command becomes `lessons search --by-reminders "<text>"` plus one sentence why ("lessons you were reminded of rank first"); step 2 needs no change | D1 (skill passes the flag) | `grep -c -- '--by-reminders' skills/lessons/SKILL.md` prints at least 1; `cargo test skill_` passes at least one test |
| S6 | `README.md` four sites, each tied to a ticket line: line 76 CLI example gains `--by-reminders` (D1, T3); line 124 hook paragraph: "the count only reorders lessons that already match, it never adds one" becomes "a reminded lesson that passes the filter is found even when its text score is low" (D2), and its ordering sentence "then the ones with the highest `bypassed` count, then by search score" becomes "then the ones with the highest `bypassed` count, then the newest reminder, then by search score" (D3); line 269 MCP row: ranked by reminder count (T1, D4); line 270 CLI row: plain search stays text-score, `--by-reminders` ranks by count (D1, T3) | D1, D2, D3, D4, T1, T3 | `grep -n -- '--by-reminders' README.md` lists lines 76 and 270; `grep -n 'remind' README.md` lists 124 and 269 (among others); `grep -c 'newest reminder' README.md` prints at least 1 |

## STEP LEDGER

A cold agent reads this first. Update Status and Evidence in the same commit as the step. Evidence is the pasted output
of that step's "Done when" command plus the commit hash (the fingerprint). Expected numbers: S0 records the baseline
passed count per test target; every later step's passed count is at least the previous step's.

| Step | Status | Evidence | Read first | STOP if |
|---|---|---|---|---|
| S0 | pending | none | this plan, `git status` | the working tree is dirty or the branch is not `feat/search-rank-reminders`; run `cargo test 2>&1 \| grep 'test result'`, paste it as Evidence, STOP if any target fails |
| S1 | pending | none | Design, Premises, `store.rs:407-466` | S0 is not done |
| S2 | pending | none | S1 evidence, `hook.rs:53-75`, `hook.rs:164-190`, `hook.rs:701-740` | S1 is not done, or `cargo test store::` shows `0 passed` |
| S3 | pending | none | S2 evidence, D5, `hook.rs:87-135`, `mcp.rs:344-365` | S2 is not done |
| S4 | pending | none | S3 evidence, `main.rs:81-95`, `main.rs:730-766` | `search_by_reminders` does not exist in `hook.rs` |
| S5 | pending | none | S4 evidence, `skills/lessons/SKILL.md:14` | `cargo run -- search --help` does not list `--by-reminders` |
| S6 | pending | none | S5 evidence, D8, README lines 76, 124, 269, 270 | any earlier step is not done, or a cited README line has moved |
| S7 | pending | none | all Evidence above | any step is not done; then confirm `git status` is clean and nothing is in flight, and ask @me before pushing |

## Standing constraints

Every step: edit only the files its row names (a row's tests live in the file the row names for them); no non-0/1 literal outside a named `const`
(`tests/no_magic_numbers.rs`); no `git checkout` to restore a mutation (scratch copy plus `cmp`); push only on explicit
permission from @me, by remote name, never forced.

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
| mcp: an unreminded lesson with a better score and a `context` naming the test process's current directory (built at runtime from `std::env::current_dir()`) never outranks a reminded one | D4 | pass `std::env::current_dir()` to `order_candidates` (the old path, which boosts); temporarily wire `search_by_reminders` to that private `hook.rs` function to try it |
| mcp: weak match with count 9 sharing one word of a 4-word query is excluded (D5) | T2, D5 | skip the filter |
| mcp: query "git push"-shaped (2 terms) still finds a reminded lesson sharing both (D5 bar) | T5, D5 | use fixed `MIN_SHARED_WEIGHT` as the bar |
| hook: `query_weight` of one identifier-like term (`not_found_or_no_access`) equals `MIN_SHARED_WEIGHT`, of two ordinary words equals 2 (`2 x ORDINARY_TERM_WEIGHT`), and a reminded lesson sharing the lone identifier is returned (bar = `min(4, 4)`) | D5 | give an identifier term `ORDINARY_TERM_WEIGHT` in `fn_term_weight` (the lone-identifier query then has bar 1 and the equality goes red); sum over the lesson text instead of the query terms |
| cli (`tests/cli.rs`): without the flag, a reminded lesson stays in text-score order and an out-of-limit one stays absent (`search --limit 1`) | T3, D1 | make `run_search` always call the reminder path |
| cli: with `--by-reminders --limit 1` the reminded lesson is the one printed, in `--format json` too | D1, T6 | ignore the flag in `run_search` (`main.rs:750-757`, which computes `hits` once before branching on format at `main.rs:760-765`, so the JSON and text halves both go red) |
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

## Possible follow-ups (not this ticket)

- Move `shared_weight` and the relevance constants out of `hook.rs` into a shared module.
- Update installed skills (`setup.sh` never overwrites `SKILL.md`), e.g. an update subcommand or a note in the README.
  Until then an existing install gets the new flag only if its owner updates `SKILL.md`; the hook and MCP changes
  apply at once.
- Make the plain CLI flag the default later, if the owner wants (D1 says no for now).
- #34 session-start hook reusing `sort_by_reminders`.
- Make `REMINDED_POOL_CAP` (D7) configurable in the config file (`config.toml`; @me said yaml, the file is TOML).
- README/SKILL edits that serve none of the three #19 items (D8): the agent-rules sample (README line 108, which still
  tells agents plain `lessons search`), the setup text (README line 175) and the search-scope line (README line 196).

## Plan gate

Current step: plan gate iteration 3 scored 94/100 on 2026-11-20 (pass 90); @me accepted it ("close enough, I'll take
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
- After the plan passes: record each gate finding as its own issue (the `plan-ticket-gate` Persist rule), see TODO step 4.
