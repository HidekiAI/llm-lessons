# PLAN 2026-11-19: rank search by reminders (issue #19)

TL;DR: one shared ordering (`bypassed` desc, then `last_bypassed_at` desc, then text score) in `store.rs`, used by the
hook and a new CLI flag `--by-reminders`. A reminded lesson (bypassed >= 1) joins the candidate pool whatever its text
rank, so it can no longer fall off the limit cut. Plain `lessons search` is unchanged; the shipped skill tells agents to
pass the flag. The MCP half of #19 is deferred to #33 (D9). Detail in the linked doc.

## TODO (resume here, in order)

Status 2026-12-01: S0-S7 done; on trunk at `6e9e498` (rebased onto trunk, no force push). #19 stays open until #33. Gate findings were not filed as issues: @me 2026-12-01 "skip the issues". Branch `feat/search-rank-reminders`. The plan gate passed, and was re-gated after
D9 at 91/100; scores, the D10 answers and review history are in "Plan gate" in the detail doc.

1. `git switch feat/search-rank-reminders && git pull origin feat/search-rank-reminders`.
2. PENDING: record each gate finding (gate iterations 1 to 4 and the self-review) as its own issue (closed, with how it
   was fixed). The plan itself is committed.
3. Ask @me whether to code S1-S4 (Rust) with the `coding-assistant` skill or have the assistant write them. Tests
   come first and the assistant writes them.
4. Run S0-S7 in order (S1-S4 are the Rust steps; S5-S6 are docs); full `cargo test` before each commit; self-review
   must reach a dev-score of 95/100.

## Requirements

From issue #19 (title: "feat(mcp): rank search_lessons by the bypassed count, like the prompt hook") and its comment:

- T1 "MCP search_lessons ranks by text score only. Give it the hook's relevance filter and order, so lessons agents keep
  forgetting rank first." (deferred to #33, D9)
- T2 "search_lessons fetches a larger pool, applies the hook's relevance filter, then order_candidates, then cuts to limit."
  (deferred to #33, D9)
- T3 "CLI lessons search keeps pure score: a person searching by hand wants the best text match."
- T4 "Should the MCP side also boost the current repo, like the hook does?" and "Should last_bypassed_at (#17) weigh in,
  so a recent reminder ranks above an old one?" (open questions, answered by D3; the MCP one by D4, deferred with D9)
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
  current-repo boost. Deferred to #33 with D9; kept here for that ticket.
- D5 (@me 2026-11-19, answering Q1: T1/T2 say "the hook's filter", but T5's own "git push" has weight 2 and would return
  nothing under a fixed bar of 4) "Bar capped by query size": the CLI flag uses the bar
  `min(MIN_SHARED_WEIGHT, total weight of the query's terms)`, so a 2-word query needs both words; `--raw` skips the
  filter (no terms to weigh; `--raw` is an existing `lessons search` flag, MEASURED `src/main.rs:90-92`, `raw: bool`).
  The total weight comes from a new function (see Design,
  `query_weight`, owned by S3). Long queries stay as strict as the hook, which keeps `MIN_SHARED_WEIGHT` unchanged.

Decided with @me 2026-11-20 (gate iteration 2; design decisions, not ticket lines):

- D6 Race inside `reminder_pool` (top-N query, then reminded-only query, two statements): ACCEPTED. Several workspaces
  may run at once, but a collision is near impossible, and the loser behaves as if it ran one second later, serially.
  No extra test.
- D7 The reminded-only query is capped at `REMINDED_POOL_CAP = 100` (a named const in `store.rs`). MEASURED 2026-11-19:
  4 lessons had `bypassed >= 1` on 2026-11-19 and 5 on 2026-11-20 (`lessons list --limit 1000 --format json | jq
  '[.[]|select(.bypassed>=1)]|length'`; the count depends on host and domains read), so the cap is 20 to 25 times the
  real set. Making it configurable is a follow-up (below), not part of #19.
- D8 README/SKILL scope: only edits that document the two things this plan delivers for #19 (the hook finds reminded
  lessons even when their text score is low; plain CLI search stays text-ranked and the new flag turns on reminder
  ranking). The MCP README row moves to #33 with D9. Everything else moved to follow-ups.

Decided with @me 2026-12-01 (after the gate):

- D9 MCP half deferred to #33. #33 says it "Closes or narrows: #3, #4, and the MCP part of #19". T1, T2 and D4 move
  there; `src/mcp.rs` is not touched by this plan. `search_by_reminders` is built for the CLI, and an MCP change can
  call it later.
- D10 (answering the iteration-4 gate refinements): `search` keeps the `only_reminded: bool` parameter (no separate
  `search_reminded` function); #19 stays open until #33 lands, then closes (not retitled); README:108 stays a
  follow-up (D8); the S2 and S3 "Done when" name each new test.

Premises, tests, provenance and the gate history are in [the detail doc](PLAN-2026-11-19-search-rank-reminders-detail.md).

## Design

One ordering, one pool, two callers (hook and CLI flag).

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
  `search_all` (`store.rs:460`) and the test helper `search_ids` (declared `store.rs:967`, call at 968) plus four direct test calls
  (`store.rs:1098`, `1109`, `1148`, `1160`); S1 updates all of them in the same commit. `search_all` keeps its own
  signature and its callers.
- `reminder_pool` = `search_all(score_pool)` chained with the reminded-only search of every file, deduplicated by
  `(domain, id)`, then `total_cmp` on score (the same order `search_all` returns). Its two queries are not one snapshot
  (accepted, D6).
- `hook::search_by_reminders(opened, search_text, fts_query, raw, limit)`: new, `pub(crate)`, in `hook.rs` because
  that file owns `shared_weight` and the relevance constants. Used by CLI `--by-reminders`. A move of the relevance
  code to its own module is a follow-up, not this ticket.
- Caller contract: the caller passes the `fts_query: &str` it already built. A stopwords-only query, where
  `fts_query_from_text` returns `None`, stays the caller's empty result, not an error (`main.rs:757`). The caller keeps
  its own error context, e.g. the CLI's `invalid FTS5 query from --raw` (`main.rs:752-755`). `search_text` is only for
  `terms_from_text`.
- Steps inside it: `reminder_pool(limit.saturating_mul(BOOST_POOL_FACTOR))` (saturating like the hook at `hook.rs:64`;
  `--limit` is user-supplied), the relevance filter with the D5 bar (no filter when `raw`, D5), `sort_by_reminders`,
  `truncate(limit)`.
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
- `search_by_reminders` does not use `order_candidates` (T2 names it): that carries the hook's repo boost, which D4
  rules out for its later MCP caller (D9). The shared piece is the sort inside it, so hook and CLI cannot drift apart.

## Steps

Each step is one commit; run the full `cargo test` (all targets, exit 0) before each commit. "Done when" is a command
that also proves tests ran: `<cmd> 2>&1 | grep -E 'test result: ok\. [1-9][0-9]* passed'` (a filter that matches zero
tests prints `0 passed` and must not count as done).

| Step | Change | Serves | Done when |
|---|---|---|---|
| S0 | none: record the baseline before any code | the "passed count never drops" check (STEP LEDGER) | `cargo test 2>&1 \| grep 'test result'` shows every target `ok`; pasted as Evidence |
| S1 | `src/store.rs`: `sort_by_reminders`; `search` gains the reminded-only mode and its callers (`search_all`, `search_ids`, four test calls) are updated; `REMINDED_POOL_CAP`; `reminder_pool`; unit tests (Tests, detail doc) | D2, D3, D7, T6 | `cargo test store::` passes at least one test (grep above); each S1 mutation in Tests (detail doc) goes red |
| S2 | `src/hook.rs`: pool via `reminder_pool`; `order_candidates` calls `sort_by_reminders`; rewrite the stale pool comment at `hook.rs:58-60`; change `hook.rs:701` test per D3; add the pool-cut test | D2, D3 | `cargo test reminded_lesson_below_the_pool_cut_is_printed` and `cargo test more_bypassed_ranks_first_then_newest_reminder` (one filter per run) each print `ok. 1 passed`; mutations red |
| S3 | `src/hook.rs`: `search_by_reminders` (`pub(crate)`, `shared_weight` stays private; bar and `--raw` skip per D5); new private `query_weight` and shared `fn_term_weight` (Design) | D5 | `cargo test search_by_reminders_excludes_a_weak_match`, `cargo test search_by_reminders_finds_a_two_term_match` and `cargo test query_weight_sums_identifier_and_ordinary_terms` (one filter per run) each print `ok. 1 passed`; mutations red |
| S4 | `src/main.rs` (tests in `tests/cli.rs`): `Search` gets `#[arg(long)] by_reminders: bool` (help: "Rank by how often the user had to remind the agent, then newest reminder; for agents"); `run_search` calls `hook::search_by_reminders` when set, else the unchanged `search_all` path. Bar and `--raw` skip per D5 | D1, D5, T3, T6 | `cargo test --test cli` passes at least one test; mutations red |
| S5 | `skills/lessons/SKILL.md` line 14, step 1 of "Before a task: search": the command becomes `lessons search --by-reminders "<text>"` plus one sentence why ("lessons you were reminded of rank first"); step 2 needs no change. Add a `skill_` test in `src/main.rs` (none exists today) | D1 (skill passes the flag) | `grep -c -- '--by-reminders' skills/lessons/SKILL.md` prints at least 1; `cargo test skill_` passes at least one test |
| S6 | `README.md` three sites, each tied to a ticket line: line 76 CLI example gains `--by-reminders` (D1, T3); line 124 hook paragraph: "the count only reorders lessons that already match, it never adds one" becomes "a reminded lesson that passes the filter is found even when its text score is low" (D2), and its ordering sentence "then the ones with the highest `bypassed` count, then by search score" becomes "then the ones with the highest `bypassed` count, then the newest reminder, then by search score" (D3); line 319 CLI row: plain search stays text-score, `--by-reminders` ranks by count (D1, T3). The line 318 MCP row waits for #33 (D9) | D1, D2, D3, T3 | `grep -n -- '--by-reminders' README.md` lists lines 76 and 319; `grep -n 'remind' README.md` lists 124 (among others); `grep -c 'newest reminder' README.md` prints at least 1 |
| S7 | none: confirm every ledger row is done and `git status` is clean, run the self-review, then ask @me before pushing | the push rule (Standing constraints) | the self-review dev-score is at least 95 and the `refs/notes/self-review` note on the tip says `verdict=PUSH-READY` |

## STEP LEDGER

A cold agent reads this first. Update Status and Evidence in the same commit as the step. Evidence is the pasted output
of that step's "Done when" command plus the commit hash (the fingerprint). Expected numbers: S0 records the baseline
passed count per test target; every later step's passed count is at least the previous step's.

| Step | Status | Evidence | Read first | STOP if |
|---|---|---|---|---|
| S0 | done | baseline `test result: ok`: 282, 37, 2, 2, 5 passed | this plan, `git status` | the working tree is dirty or the branch is not `feat/search-rank-reminders`; run `cargo test 2>&1 \| grep 'test result'`, paste it as Evidence, STOP if any target fails |
| S1 | done | `de54e6f`; `cargo test store::` 40 passed; 11 mutations red | Design, Premises (detail doc), `store.rs:407-466` | S0 is not done |
| S2 | done | `f2de0ec`; both named tests `ok. 1 passed`; 4 mutations red | S1 evidence, `hook.rs:53-75`, `hook.rs:164-190`, `hook.rs:701-740` | S1 is not done, or `cargo test store::` shows `0 passed` |
| S3 | done | `93a65e3`; the three named tests `ok. 1 passed`; 3 mutations red (the sort mutation is caught in S4) | S2 evidence, D5, `hook.rs:87-135` | S2 is not done |
| S4 | done | `d5faf76`; `cargo test --test cli` 41 passed; 5 mutations red | S3 evidence, `main.rs:81-95`, `main.rs:730-767` | `search_by_reminders` does not exist in `hook.rs` |
| S5 | done | `aa2ea3b`; `cargo test skill_` 1 passed; mutation red | S4 evidence, `skills/lessons/SKILL.md:14` | `cargo run -- search --help` does not list `--by-reminders` |
| S6 | done | `8a01853`; `--by-reminders` at README 76 and 319, `newest reminder` count 2 | S5 evidence, D8, README lines 76, 124, 319 | any earlier step is not done, or a cited README line has moved |
| S7 | done | independent review 98/100, 0 findings; full `cargo test` green after the rebase; trunk `d1ede1c..6e9e498` | all Evidence above | any step is not done; then confirm `git status` is clean and nothing is in flight, and ask @me before pushing |

## Standing constraints

Every step: edit only the files its row names (a row's tests live in the file the row names for them); no non-0/1 literal outside a named `const`
(`tests/no_magic_numbers.rs`); no `git checkout` to restore a mutation (scratch copy plus `cmp`); push only on explicit
permission from @me, by remote name, never forced.

## Possible follow-ups (not this ticket)

- Move `shared_weight` and the relevance constants out of `hook.rs` into a shared module.
- Update installed skills (`setup.sh` never overwrites `SKILL.md`), e.g. an update subcommand or a note in the README.
  Until then an existing install gets the new flag only if its owner updates `SKILL.md`; the hook change applies at
  once.
- Make the plain CLI flag the default later, if the owner wants (D1 says no for now).
- #33: the MCP half of #19 (T1, T2, D4, the README line 318 row), per D9.
- #34 session-start hook reusing `sort_by_reminders`.
- #37 (include marked lessons on every search, outside the keyword match): a separate mechanism, not this ticket.
- Make `REMINDED_POOL_CAP` (D7) configurable in the config file (`config.toml`; @me said yaml, the file is TOML).
- README/SKILL edits that serve neither of the two #19 items (D8): the agent-rules sample (README line 108, which still
  tells agents plain `lessons search`), the setup text (README line 193) and the search-scope line (README line 214).
