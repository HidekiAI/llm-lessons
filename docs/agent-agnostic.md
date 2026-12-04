# Technical design: one lessons store for any agent, on Debian and macOS

TL;DR: `lessons` is one Rust binary with a shell contract (CLI, JSON on stdin and stdout, exit codes). Every agent
reaches it the same way, by running that binary; each agent only gets a thin adapter (a skill file, a prompt hook, an
optional [MCP](https://modelcontextprotocol.io/) registration). The binary and its scripts avoid anything that differs
between Debian and macOS, and the machines share lessons through a git repo of JSON lines, never the SQLite
files. Detail below.

## 1. Scope

The same lessons are reachable from [opencode](https://opencode.ai/docs/plugins/) (primary) and
[Claude Code](https://code.claude.com/docs/en/hooks) (alternative), on Debian at home and macOS at work, while work
data never reaches a home machine. Non-goals: native Windows (WSL2 only, `scripts/setup.sh` `check_platform`), and
any dependency on the model or the model provider.

## 2. Architecture

```plantuml
@startuml
skinparam componentStyle rectangle
actor "@me" as me
package "Debian (home) or macOS (work)" {
  [opencode] as oc
  [Claude Code] as cc
  [lessons-hook.js\n(opencode plugin)] as plugin
  [skills/lessons/SKILL.md] as skill
  [lessons (Rust binary)] as bin
  database "$LESSONS_HOME\nwork.db | personal.db | shared.db" as dbs
  folder "sync clones\n<domain>.jsonl" as clones
}
cloud "git remote, per domain or shared\n(ssh, BatchMode)" as remote
me --> oc
me --> cc
oc --> plugin : chat.message / prompt
plugin --> bin : lessons hook user-prompt-submit
cc --> bin : UserPromptSubmit hook command
oc --> skill
cc --> skill
skill --> bin : lessons search / add
bin --> dbs : rusqlite (bundled)
bin --> clones : lessons sync
clones --> remote : git fetch / push
@enduml
```

## 3. Agent neutrality

The binary is the only component with logic. An agent integration is allowed to do exactly one thing: run it.

| Path | opencode (primary) | Claude Code (alternative) |
| --- | --- | --- |
| Instruction line | `AGENTS.md` | `CLAUDE.md` |
| Skill (search before, record after) | `$XDG_CONFIG_HOME/opencode/skills/lessons/` (default `~/.config/opencode/skills/lessons/`) | `~/.claude/skills/lessons/` |
| Prompt hook | `integrations/opencode/lessons-hook.js`, copied by `setup.sh` to `$XDG_CONFIG_HOME/opencode/plugins/` (default `~/.config/opencode/plugins/`) | a `UserPromptSubmit` command entry in `settings.json` (README snippet) |
| MCP server (opt-in, `setup.sh --mcp`) | `opencode mcp add --global lessons -- lessons mcp` | `claude mcp add --scope user lessons -- lessons mcp` |

Design rules that keep it neutral:

- **One wire contract.** The hook reads `{"prompt": ..., "cwd": ...}` on stdin and ignores unknown keys
  (`src/hook.rs` `HookInput`), so both agents' payloads parse. The opencode plugin builds that same JSON itself
  (`lessons-hook.js` `runLessonsHook`). Agents read lessons through `--format json` and write them with `add --json -`.
- **Never block a prompt.** The hook always exits 0 and prints nothing when nothing matches (`src/hook.rs` module doc);
  the plugin swallows every failure and kills a slow run (`DEFAULT_HOOK_TIMEOUT_MS`).
- **Respect the smallest output cap.** Hook output stays under 8,000 characters (`MAX_OUTPUT_CHARS`), below the
  10,000 Claude Code hooks accept inline; the plugin caps its read buffer at the bytes that output can take
  (`MAX_OUTPUT_BYTES`).
- **Two opencode generations, one file.** The plugin's named export serves opencode 1 (`chat.message`); its default
  export serves opencode 2 (`prompt` session hook).

## 4. Platform neutrality (Debian and macOS)

| Concern | Decision | Where |
| --- | --- | --- |
| SQLite version differs per OS | `rusqlite` with `bundled`: the binary carries its own SQLite | `Cargo.toml` |
| Home directory | `LESSONS_HOME`, else `dirs::home_dir()/.lessons`; no hard-coded `/home` or `/Users` | `src/db.rs` `lessons_home` |
| Concurrent syncs | `std::fs::File::try_lock`, an OS file lock on both systems (Rust 1.89, hence `rust-version`) | `src/sync/run.rs` `try_lock_for`, called by `lock_clone` |
| ssh prompts or `~/.ssh/config` quirks | `GIT_SSH_COMMAND` with `-F /dev/null`, one key, `IdentitiesOnly`, `BatchMode` | `src/sync/git.rs` |
| macOS ships bash 3.2 | `install.sh` and `setup.sh` are written for bash 3.2 | header of both scripts |
| No GNU `timeout` on macOS | the MCP check uses `perl -e 'alarm ...'`, which both systems ship | `setup.sh` `run_bounded_detection` |
| Packages | `apt-get` on Debian, Homebrew on macOS, Rust from rustup; macOS's compiler comes from `xcode-select --install`, run by @me | `install.sh` |
| Prebuilt binary | Debian x86_64 only; macOS builds from the source zip with cargo | release workflow, README "From a release" |
| Platform check | `platform_kind` names Linux and macOS both "unix"; WSL1 and native Windows are refused | `setup.sh` `check_platform` |

## 5. Data placement and sync

- **Domains are files, not a column.** `work.db`, `personal.db`, `shared.db`. The work Mac runs
  `setup.sh --domains work,shared`; the Debian home machine runs `--domains personal,shared`. A missing file is
  skipped by reads (search, the hook) and refused by `add --to`; only `init` creates one.
- **Sync moves JSON lines, never `.db` files.** Each domain is configured with a git remote (domains may share one);
  `lessons sync` exports to `<domain>.jsonl`, fetches, merges three-way in process, and pushes. `shared` is the domain both
  machines hold, so it is how a lesson learned at work reaches home.
- **The work repo stays private.** A sync that includes `work` refuses a remote it finds public. When
  `work` has a remote of its own, that remote must be ssh, and sync refuses it if a key configured for another
  domain can read it (`src/sync/access.rs` `decide_access`; README "FAQ").

## 6. Verification

| Check | Command | Covers |
| --- | --- | --- |
| Rust suite, macOS | `cargo test` | binary on the work host |
| Rust suite, Debian | `scripts/test-debian.sh` (Docker, `rust:1`) | binary on the home OS |
| Release build and smoke tests | `.github/workflows/release.yml` (`rust:1.95-bookworm`, `debian:bookworm-slim`) | prebuilt zip and source zip |
| Setup logic | `bash scripts/setup.sh --test` | platform check, skill and plugin install, MCP note, sync config |
| Installer logic | `bash install.sh --test` | dependency checks for Linux and Darwin, simulated in temp trees |
| opencode plugin | `node --test integrations/opencode/lessons-hook.test.js` | both plugin generations |

Not verified by any automated check: a live opencode 2 session using the `prompt` hook, a live Claude Code session
running the hook entry, and a live `install.sh` run on a fresh macOS host.
