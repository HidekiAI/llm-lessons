# PLAN 2026-12-01 detail: evidence for CLI first, MCP opt-in (issue #33)

TL;DR: the premises, tests, provenance and gate history behind [the plan](PLAN-2026-12-01-cli-first-mcp-opt-in.md).
The plan says what to do; this file says why each claim holds and how each step is proven. Detail below.

## Premises

MEASURED at HEAD `4c6232b` on 2026-12-01 unless stated.

- MEASURED `gh issue view 33 --json title,body,comments,state`: state OPEN, zero comments; the body is the T1-T7 text.
- MEASURED `gh issue view 3`: CLOSED (fixed by `2c581ab`, `tools/list` offers only the enabled domains).
- MEASURED `gh issue view 4`: OPEN, zero comments; asks whether the tool description should say a disabled domain is
  CLI-only (cost: a few words per agent session).
- MEASURED `gh issue view 19 --comments`: OPEN, one comment (the CLI/hook pool measurements already folded into the #19
  plan). Its plan (D9) deferred T1, T2 and D4 to #33.
- MEASURED `src/mcp.rs:344-365`: `search_lessons` builds `fts_query` (moving `arguments.query` when `raw`), then calls
  `store::search_all(&db::open_existing_domains(..)?, fts_query, arguments.limit.unwrap_or(mcp_config.max_results))`; no
  ordering step. `SearchArguments` has `query, domains, limit, raw` (`mcp.rs:262-269`).
- MEASURED `src/hook.rs:157-178` `pub(crate) fn search_by_reminders(opened, search_text, fts_query, raw, limit) ->
  Result<Vec<SearchHit>>`: `reminder_pool` with a saturating pool, the D5 bar `MIN_SHARED_WEIGHT.min(query_weight(..))`
  (skipped when `raw`), `sort_by_reminders`, `truncate(limit)`; no repo boost. Its tests: `hook.rs:896-960`.
- MEASURED `scripts/setup.sh`: `register_agent` (`:595-610`) is called for every chosen agent (`:786-788`) with no flag;
  `agent_register_command` (`:574-584`) builds `opencode mcp add --global lessons -- <bin> mcp` and `claude mcp add
  --scope user lessons -- <bin> mcp`; a failed registration only warns (`:606-609`). `dry_run` and `debug` are file-level
  globals (`:51-52`); the usage text is the comment lines 2-11 (`USAGE_FIRST_LINE=2`, `USAGE_LAST_LINE=11`, `:45-46`).
- MEASURED `scripts/setup.sh --test` on this host: exit 0, 79 `PASS`, 0 `FAIL`, last line `setup self-test: all checks
  passed`. `cargo test`: 296, 41, 2, 2, 5 passed, all targets `ok`.
- MEASURED the self-test that asserts default registration: `setup.sh:1001-1002` (bundle run, fake `claude` logging
  `claude mcp add --scope user lessons -- ... mcp`) and `:1249-1252` (`agent_register_command` words). The first must
  move to a `--mcp` run; the second stays (the function is unchanged).
- MEASURED `claude mcp get lessons` exits 0 when registered and `claude mcp get __no_such__` exits 1 (run 2026-12-01 with
  `$HOME/.local/bin/claude`; `claude mcp remove <name> [--scope]` exists, `claude mcp remove --help`).
- MEASURED `opencode mcp --help`: subcommands list, add, auth, logout (no remove, no get). `opencode mcp list` printed
  "No MCP servers configured" here, so the output format when `lessons` IS registered is UNVERIFIED; so is whether
  `opencode mcp list` can hang on a health check. The note therefore treats a failing or empty detection as "not
  registered". MEASURED on this host only: `$HOME/.config/opencode/opencode.jsonc:30` has a top-level `"mcp"` key
  holding a `lessons` entry (`command: ["lessons","mcp"]`), the shape the removal hint names.
- MEASURED `install.sh:126-130`: the loop sends every argument except `--install-depends` to `setup_args`; `install.sh:147` execs `scripts/setup.sh` with them. So `--mcp` passes through and `install.sh` is not changed.
- MEASURED `src/main.rs:839-844`: one `skill_` test, `skill_tells_agents_to_search_by_reminders` (`include_str!`).
- MEASURED `skills/lessons/SKILL.md`: `mcp` appears on line 3 ("and the same tools if the lessons MCP server is
  registered") and line 10 ("or the `search_lessons` and `record_lesson` MCP tools"); no other line.
- MEASURED `README.md`: setup example at line 37 ("plus MCP registration"), "MCP server" section lines 113-120 with the
  two `mcp add` commands at 118-119, table row 318 (MCP `search_lessons`, "limit lessons, default max_results").
  `README.md:51` already says the skill works "through the `lessons` CLI, so it works without the MCP server too".
- MEASURED `src/mcp.rs:37-70`: `serve` is one sequential read-reply loop per process.
- UNVERIFIED until S1 runs: that the existing tests `a_recorded_lesson_is_found_by_search` and
  `search_results_carry_the_bypassed_count` stay green. Reasoning: their query is one identifier-like term, bar
  `min(4, 4)`, and the lesson contains it. S1 runs them first.
- UNVERIFIED: ticket line "MCP adds its tool schemas to every session" is marked "(not measured)" in the ticket itself;
  this plan does not rely on it.

## Tests

In-source Rust tests in `src/mcp.rs` through `exchange` (real JSON-RPC lines, the layer the existing MCP tests use);
bash checks inside `setup.sh --test` with fake `claude` and `opencode` on `PATH` that log their calls; the skill text
by `include_str!`. Counts and marks are named `const`s (`tests/no_magic_numbers.rs`).

| Id | Check | Serves | Mutation that must turn it red |
|---|---|---|---|
| M1 `search_ranks_a_reminded_lesson_first` | lesson A (strong text, count 0) and B (weak text, count `BUMP_COUNT` = 2, both pass the bar); tripwire: `store::search_all` on the same files lists A before B; MCP returns B then A | D3, T8 | call `store::search_all` again |
| M2 `search_limit_keeps_the_reminded_lesson` | the M1 fixture with `limit: 1` returns B | D3, T8 | call `store::search_all` again; or truncate before sorting |
| M3 `search_applies_the_relevance_bar` | 4-word query; a reminded lesson sharing one word is absent, the strong match present | D3, T8 | skip the filter (`hook::search_by_reminders` replaced by `store::reminder_pool` + `sort_by_reminders`) |
| M4 `raw_search_skips_the_bar_and_ranks_by_reminders` | `raw: true`, FTS5 `regis* OR vault` (a prefix, so only a raw query matches; changed in S5); a reminded lesson with only `registry` is returned first; tripwire: the same text with `raw: false` returns nothing (the coder confirms this when writing it) | D3 | pass `false` for `raw` to `search_by_reminders` |
| M5 `search_has_no_current_repo_boost` | lesson X (count 0, `context` = the test's current directory, computed at run time) and Y (count 2, other context): Y first | T9 | partition the hits on `context == current_dir` after the call |
| M6 `search_repeated_in_one_session_returns_the_same_list` | the same `search_lessons` call twice in one `exchange` returns identical text | D3 (back-to-back) | make `search_lessons` bump `bypassed` of its hits |
| C1 | default run (no `--mcp`), fake `claude`: no `claude mcp add` in the call log | D1, T1 | call `register_agent` unconditionally |
| C2 | `--mcp` run: exactly one `claude mcp add --scope user lessons -- <bin> mcp` (the old bundle check, moved); with `--mcp --dry-run` it logs `run: claude mcp add ...` and the fake log has no add | D1, T7 | ignore the flag (never register) |
| C3 | default run under `--dry-run`, run twice, fake `claude mcp get` exits 0: each run prints the same single note naming `claude mcp remove lessons --scope user`, exit 0, no `mcp remove` in the call log | D2, T6 | run the remove command; drop the note; route detection through `run_step` (dry run would skip it); make the note write state so run 2 differs |
| C4 | detection did not say registered (fake `mcp get` exits 1, and again exits 2): no note, setup exits 0 | D2 | log the note whatever the detection says; drop the failure guard so `set -e` aborts |
| C5 | opencode: fake `opencode mcp list` prints a line with `lessons`: note names `opencode.jsonc`, no remove call; prints nothing: no note. The fake encodes an assumed `opencode mcp list` format (UNVERIFIED), so this proves only that code and fake agree; confirm on the first real opencode registration | D2, T6 | detection always true; run a remove |
| C6 | an agent that is not installed (bare `PATH`) gets no note and no call | D2 | drop the `command -v` guard |
| C7 | usage text names `--mcp` (as "usage names --no-skills" does) | T1 | remove `--mcp` from the usage lines |
| K1 `skill_names_the_cli_only` (`main.rs`) | the lowercased `SKILL.md` text contains no `mcp` | T2 | re-add "MCP" to line 10 |

README (S4) has no executable test: it is prose, guarded by the grep commands in the plan's "Done when". A mutation
check there would only restate the grep.

Test classes (testing.md):

- Race: not forced. `serve` handles one line at a time per process (`mcp.rs:37-70`); the one two-statement window in
  `reminder_pool` was accepted in the #19 plan (its D6) and is unchanged here. Two concurrent `setup.sh` runs would race
  inside the agent's own CLI and config file, which that CLI owns; setup holds no shared row or file of its own for this.
- Back-to-back repeat: M6 (MCP) and C3 (setup, the note path run twice).
  Repeat-after-refusal: `refuse_unlisted` is unchanged and its test (`personal_is_refused_for_search_and_record...`)
  stays; setup has no refusal for this flag.
- Non-determinism: M1-M5 use distinct counts (0 versus 2), never equal-count ties, because `bump_bypassed` stamps the
  clock at one-second resolution and equal stamps would depend on timing. M5 computes its directory at run time. The
  setup checks pin every outcome with fakes (exit codes, printed lines); the log timestamps are never asserted.
- Layer: M1-M6 are unit tests over the real JSON-RPC handler (no wire needed); C1-C7 are script-level with fake
  agent CLIs (a real `claude` or `opencode` would touch the owner's config, so no E2E); K1 is a text check.
- Falsifiability: run every mutation of this table. Copy the file to scratch first, mutate, restore, `cmp` (never
  `git checkout`, lesson `01M73C5A3DSERA258TJ526DE6X`). Run the unmutated baseline first and classify a failure with
  `grep 'error\[E'` (lesson `01M75XD5FNQ6XC91E9Z93MK3NF`). For C1-C7 assert the failing layer's own message as well as
  the outcome (lesson `01M75R9PF85KKTJMYT0X2YGK87`). Name each test's count in Evidence.

## Provenance

All lines are INHERITED, author HidekiAI-WORK (`git blame --date=short`, 2026-12-01); none is NEW.

| Lines the plan changes | Blame |
|---|---|
| `setup.sh:2` header sentence, `setup.sh:4` usage line (the only two lines S2 edits in 2-11) | `6ce4dcf` 2026-11-11 (line 2), `8e7c99e` 2026-11-12 (line 4) |
| `setup.sh:572-610` register command and `register_agent` | `1f17df9` 2026-11-10 |
| `setup.sh:51` (`register_mcp=false` goes beside it) | `1f17df9` 2026-11-10 (`dry_run=false`) |
| `setup.sh:786-788` agent loop | `1f17df9` 2026-11-10, all three lines (`:789` after it is `8e7c99e`, untouched) |
| `setup.sh:1312-1315` `--no-skills` arm (new `--mcp` arm goes beside it) | `8e7c99e` 2026-11-12 |
| `setup.sh:1001-1002` bundle check | `1136698` 2026-11-19 (release zip binary) |
| `setup.sh:1249-1252` register-command checks (unchanged) | `1f17df9`, `8f1d9db` 2026-11-10 |
| `src/main.rs:839-844` (new test K1 goes beside it; the existing test is not changed) | `aa2ea3b` 2026-12-01 (the #19 skill test) |
| `install.sh:126-130`, `:147` (read only, NOT changed) | `5fd1917` 2026-11-19 |
| `src/mcp.rs:344-365` `search_lessons` | `6190ca5` 2026-11-10 (serve search_lessons), `8f1d9db` 2026-11-10 (review fixes) |
| `skills/lessons/SKILL.md:3,10`; `README.md:37` | `8e7c99e` 2026-11-12 (install the skill) |
| `README.md:113-120` | `8cab4ee` 2026-11-10, `2c581ab` 2026-11-12 |
| `README.md:318` | `24126ee` 2026-11-18 |

- PRs: none. MEASURED `gh pr list --state all --limit 50` printed nothing (0 lines), so no review thread exists behind
  any changed line; history lives in commits and issues.
- Issues read: #33, #3, #4, #19 (with comments), and the #19 plan pair (`docs/PLAN-2026-11-19-search-rank-reminders*.md`).
  `gh issue list --state all` matches for mcp/setup/skill: #9 and #10 (release bundle, closed), #13 (closed), #22, #28
  (closed plan findings), none open besides #4, #19, #33.
- Lessons checked (`lessons search --in personal,shared`, 2026-12-01): `01M7QXFEJ29VH1WVV44HHTPZ9Q` (an MCP server keeps
  its old binary after an upgrade; the README keeps that sentence for `--mcp` users, S4 keeps it); `01M78GPB92EA4D3T1J9RK9M5Y8`
  (the #3 root cause, already fixed); `01M75R9PF85KKTJMYT0X2YGK87`, `01M73C5A3DSERA258TJ526DE6X`, `01M75XD5FNQ6XC91E9Z93MK3NF`
  (test method, applied above); `01M8SWF36M670PH3P505259WFW` (no closing keyword before #19; applied in S5);
  `01M874FTHNXTP6J0PJCS7RNPJ8` (reverse trace, below); `01M874FTHDG04PXHWBZ1354Q91`, `01M874FTHYJNB6PPZZ5PNEJCNN`
  (label premises, name unsearched sources). Followed, none contradicted.
- Not searched: Jira and Confluence (this repo has none); chat outside the tickets; the owner's live DB contents and live
  agent configs beyond the one opencode file named above; the real `opencode mcp list` output when `lessons` is
  registered; commit-message discussion beyond the hashes above.

## Reverse trace (every plan item to a ticket line or decision)

| Plan item | Serves |
|---|---|
| `--mcp` flag, gated `register_agent` (S2) | T1, T7, D1 |
| note for an existing registration, never a removal (S2) | T6, D2 |
| `search_by_reminders` in `search_lessons` + M1-M6 (S1) | T5 ("MCP part of #19"), T8, T9, D3 |
| skill names the CLI only + K1 (S3) | T2 |
| README CLI first, MCP alternative, `--mcp`, row 318 (S4) | T3, T4, D1, D2, D3 |
| bundle check moved to a `--mcp` run (S2) | T1 (the old check asserted default registration) |
| nothing for #3 (closed) and #4 (left open, D5) | T5 narrows, no extra work |

## Plan gate

Passed 2026-12-01 at iteration 2 (pass 90), one evaluator for both rounds.

- Iteration 1: 88/100 (Traceability 32/35, Coverage 23/25, Minimality 11/15, Grounding 9/10, Provenance 13/15). No
  CRITICAL, no UNCOVERED. Fixed in `e82635f`: D3 traced to the #19 plan D9 with the rejected alternative named; setup
  checks merged from ten to seven; install.sh passthrough MEASURED; agent-loop cite corrected to `setup.sh:786-788`;
  per-line blame added; the decision to leave #4 open recorded as D5.
- Iteration 2: 95/100 (Traceability 34/35, Coverage 25/25, Minimality 13/15, Grounding 9/10, Provenance 14/15). No
  CRITICAL, no UNCOVERED, no false MEASURED claim in 11 spot-checks. Residual items: the C5 fake-format limit (now
  stated in C5); M6 is optional (kept); no blame row for `SKILL.md:3,10` and the README lines beyond `8e7c99e`.
- Gate findings are not filed as issues: @me chose that for #19 on 2026-12-01, and the same applies here unless
  @me says otherwise.
