# PLAN 2026-12-01: CLI first, MCP opt-in (issue #33)

TL;DR: `scripts/setup.sh` registers the MCP server only with `--mcp`. Without it, an existing registration is left in
place and a note names the command that would remove it (never run). The skill and README put the CLI first. MCP
`search_lessons` also ranks like `lessons search --by-reminders` by calling `hook::search_by_reminders`, which finishes
the MCP half of #19. Evidence in [the detail doc](PLAN-2026-12-01-cli-first-mcp-opt-in-detail.md).

## Status

Status 2026-12-03: done. Plan gated 95/100 (iteration 2); S0-S5 done, on trunk at `ba3334e`. #19 closed once #33
landed (D3). Current step: none.

## Requirements

Ticket #33 ("feat(setup): use the lessons CLI from agents; stop registering the MCP server by default"), quoted:

- T1 "setup.sh registers MCP only with a new flag (e.g. --mcp); by default it skips register_agent."
- T2 "The skill names the CLI only."
- T3 "README: CLI first, MCP as the alternative."
- T4 "`lessons mcp` stays for agents without a shell tool."
- T5 "Closes or narrows: #3, #4, and the MCP part of #19."
- T6 "Should existing MCP registrations be removed by setup.sh, or left for the user?" (answered by D2)
- T7 "Decided: the flag is opt-in, `--mcp`."

From #19 and its plan (the MCP half deferred to #33 by that plan's D9):

- T8 (#19) "MCP search_lessons ranks by text score only. Give it the hook's relevance filter and order, so lessons agents
  keep forgetting rank first."
- T9 (#19 plan D4) "No" current-repo boost for MCP: rank by bypassed, then `last_bypassed_at`, then text score.

Decided by @me 2026-12-01:

- D1 The flag is opt-in, `--mcp` (T7). Without it `register_agent` is not called.
- D2 Without `--mcp`, an MCP registration that already exists is left in place; setup logs a note naming the command that
  would remove it, and never removes it (answers T6).
- D3 The MCP half of #19 is done inside #33: `search_lessons` calls `hook::search_by_reminders` (T8, T9). #19 can close
  once #33 lands.
- D4 Process: this plan doc, then the plan gate.
- D5 "leave #4 open": the plan narrows #4 and does not close it (answers T5 for #4; no work for #4).

Why D3 sits in this ticket: the #19 plan (`docs/PLAN-2026-11-19-search-rank-reminders.md`, its D9 and its follow-up line "#33: the MCP half of #19 (T1, T2, D4, the README line 318 row)") routed the MCP half here, and #33 says "Closes or narrows: #3, #4, and the MCP part of #19". Rejected alternative: leave MCP ranking as is and close #19 on the CLI half only; it would leave `--mcp` users on text-score ranking, the gap T8 names, and #19 could not close. @me chose D3.

## Design

Existing code it builds on (all MEASURED at HEAD `4c6232b`, details and blame in the detail doc):

- `src/mcp.rs:344-365` `search_lessons` calls `store::search_all(...)`. S1 swaps that call for
  `hook::search_by_reminders(&opened, &search_text, fts_query, arguments.raw, limit)` (`hook.rs:157`, `pub(crate)`, no
  repo boost, saturating pool, `--raw` skips the filter). `fts_query` building, `refuse_unlisted`, the strict
  `db::open_existing_domains` open and the empty-query `[]` stay. `search_text` is the caller's original query text
  (`arguments.query`, which today is moved into `fts_query` when `raw`: the coder borrows or clones it first).
- `scripts/setup.sh`: a global `register_mcp=false` beside `dry_run` (pattern: `setup.sh:51`), set by a new `--mcp` arm in
  `main` (next to the `--no-skills` arm, `setup.sh:1312`). In `run_setup` the loop at `setup.sh:786-788` becomes
  `if register_mcp then register_agent else note_existing_mcp_registration`. `register_agent`,
  `agent_register_command` and their checks stay as they are.
- New `note_existing_mcp_registration agent binary` (T6, D2): skip an agent that is not installed (same guard as
  `register_agent`), detect with a read-only command run directly (not through `run_step`, so `--dry-run` still tells
  the truth), log one note when registered, say nothing otherwise. A failed or hanging detection is "not registered",
  never a setup failure (`set -e` safe). Detection and the removal hint per agent:

| agent | detect (read-only) | hint in the note (never run) |
|---|---|---|
| claude | `claude mcp get lessons`, exit 0 when registered, 1 when not (MEASURED 2026-12-01) | `claude mcp remove lessons --scope user` |
| opencode | `opencode mcp list` output mentions `lessons` (UNVERIFIED format: nothing is registered on this host) | opencode has no remove subcommand (MEASURED `opencode mcp --help`: list, add, auth, logout); delete the `lessons` entry under `mcp` in `opencode.jsonc` |

- Usage text is the comment block `setup.sh:2-11` (`USAGE_FIRST_LINE`/`USAGE_LAST_LINE`); S2 edits lines 2 and 4 in
  place, adding no line, so those constants stay valid and the "usage names" check covers `--mcp`.
- `install.sh` needs no change (MEASURED): `install.sh:126-130` sends every argument except `--install-depends` to `setup_args`, and `install.sh:147` execs setup.sh with them, so `--mcp` passes through.

## Steps

One step = one commit. Before each commit run the full `cargo test` and `bash scripts/setup.sh --test`. "Done when"
filters prove tests ran: `cargo test <name> 2>&1 | grep -E 'test result: ok\. [1-9][0-9]* passed'`.

| Step | Change | Serves | Done when |
|---|---|---|---|
| S0 | none: record the baseline | passed count never drops | `cargo test 2>&1 \| grep 'test result'` shows 296, 41, 2, 2, 5 passed; `bash scripts/setup.sh --test \| grep -c '^PASS'` prints 79 and `grep -c '^FAIL'` prints 0 |
| S1 | `src/mcp.rs`: `search_lessons` calls `hook::search_by_reminders`; update its doc comment; add the six tests M1-M6 (detail doc) | D3, T8, T9, T5 | each of `cargo test search_ranks_a_reminded_lesson_first`, `search_limit_keeps_the_reminded_lesson`, `search_applies_the_relevance_bar`, `raw_search_skips_the_bar_and_ranks_by_reminders`, `search_has_no_current_repo_boost`, `search_repeated_in_one_session_returns_the_same_list` prints `ok. 1 passed`; `cargo test mcp::` exits 0; each M mutation goes red |
| S2 | `scripts/setup.sh`: `--mcp` flag, gated registration, `note_existing_mcp_registration`, header and usage lines, the checks C1-C7 (detail doc); the bundle check at `setup.sh:1001-1002` moves to a `--mcp` run | D1, D2, T1, T6, T7 | `bash scripts/setup.sh --test \| tail -1` prints `setup self-test: all checks passed`; `grep -c '^PASS'` is at least 79 plus the new checks; `grep -c '^FAIL'` prints 0; each C mutation goes red |
| S3 | `skills/lessons/SKILL.md` lines 3 and 10: drop the MCP wording, name the CLI only; add test K1 `skill_names_the_cli_only` in `src/main.rs` (beside `main.rs:841`) | T2 | `cargo test skill_ 2>&1 \| grep -E 'test result: ok\. [2-9]'` (two tests now); `grep -ci 'mcp' skills/lessons/SKILL.md` prints 0 |
| S4 | `README.md`: line 37 comment (MCP only with `--mcp`); "MCP server" section `README.md:113-120` rewritten so the CLI paragraph comes first and MCP is "the alternative for agents without a shell tool", with the `--mcp` command and the leave-in-place note; line 318 MCP row says it ranks like `--by-reminders` | T3, T4, D1, D2, D3 | `grep -n -- '--mcp' README.md` lists the three sites; `grep -c 'without a shell tool' README.md` prints at least 1; the line 318 row contains `by-reminders` |
| S5 | none: confirm every ledger row, `git status` clean, self-review, then ask @me before pushing; #19 stays open (no closing keyword in any commit or PR text, lesson `01M8SWF36M670PH3P505259WFW`) | push rule | self-review score at least 95; `refs/notes/self-review` says `verdict=PUSH-READY` |

## STEP LEDGER

A cold agent reads this first. Update Status and Evidence in the commit of the step: pasted "Done when" output plus the
commit hash.

| Step | Status | Evidence | Read first | STOP if |
|---|---|---|---|---|
| S0 | done | baseline: cargo 296, 41, 2, 2, 5 passed; `setup.sh --test` 79 PASS, 0 FAIL | this plan, detail doc Premises | `git status` is dirty or the branch is not `feat/cli-first-mcp-opt-in` |
| S1 | done | `586a415`; `cargo test mcp::` 23 passed (6 new); 6 mutations red | Design, `mcp.rs:344-365`, `hook.rs:157-178` | S0 is not done |
| S2 | done | `49e9109`; `setup.sh --test` 87 PASS, 0 FAIL; 10 mutations red (two first stayed green, closed by a dry-run no-note case and a logged skip) | Design table, `setup.sh:572-610`, `setup.sh:786-788`, `setup.sh:1001-1002` | S1 is not done |
| S3 | done | `1fb9142`; `cargo test skill_` 2 passed; mutation red; `grep -ci mcp SKILL.md` 0 | `SKILL.md`, `main.rs:839-844` | S2 is not done |
| S4 | done | `2fd0193`; `--mcp` at README 37, 115 and 320 row; `without a shell tool` 1 | `README.md:37`, `113-120`, `318` | S3 is not done |
| S5 | done | review rounds 94, 96, 99, 100/100 (final round: 0 findings; earlier findings all fixed); fixes `2cd50da`, `d05f514`, `4e73126`, `f8388cc`, `ba3334e` (time-bounded MCP checks, whole-name opencode match, logged missing perl, raw query test uses `regis* OR vault`); cargo 303, 41, 2, 2, 5 passed; `setup.sh --test` 90 PASS, 0 FAIL; pushed `4c6232b..ba3334e` | all Evidence above | any step is not done |

## Standing constraints

Edit only the files a step's row names. Bash tests stay inside `setup.sh --test` (no sibling test file). Rust tests are
in-source; no non-0/1 literal outside a named `const` (`tests/no_magic_numbers.rs`). No `git checkout` to undo a
mutation: copy the file to a scratch path, mutate, copy back, `cmp`. Push only on @me's explicit permission, by remote
name, never forced.

## Possible follow-ups (not this ticket)

- #4 (does the MCP description say a disabled domain is CLI-only?): narrowed, left open (D5). The default path is now the CLI, which reads every domain, so the gap only holds for `--mcp` users. No work here.
- Post D2, D3 and D5 on #33 (a ticket comment, in @me words).
- #3 is already closed (MEASURED `gh issue view 3`, state CLOSED); nothing to do.
- Update installed skills (`setup.sh` never overwrites `SKILL.md`): same follow-up as the #19 plan.
- An `--unregister-mcp` option, if a note proves too weak (D2 says never remove).
- README:105 agent-rules sample still tells agents plain `lessons search` (the #19 plan's D8 follow-up).
