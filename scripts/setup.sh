#!/usr/bin/env bash
# Installs `lessons`, creates the chosen DB files, sets up their sync, and gives agents the CLI skill (MCP with --mcp).
#
#   scripts/setup.sh --domains work,shared [--agents opencode,claude] [--mcp] [--no-skills] [--dry-run]
#                    [--remote URL --ssh-key PATH [--update live|on-demand] [--pull-every-minutes N] | --no-sync]
#   scripts/setup.sh --test        # run this script's own checks; touches only temp dirs
#
# --domains is required: only the files this machine should hold are created, so a work laptop
# never gets a personal.db by accident. In a terminal, without --remote or --no-sync, it asks per
# domain for the sync repo URL (Enter = do not sync it), the SSH key, and the update mode. The
# answers are APPENDED to $LESSONS_HOME/config.toml; an existing [sync.<domain>] is never edited.
# Each step is logged to stderr and to $LOG_FILE. Written for bash 3.2 too (the macOS default).
set -euo pipefail

unset GREP_OPTIONS GREP_COLOR GREP_COLORS
grep() { command grep --color=never "$@"; }

# --test must touch nothing of the user's, and log_step appends to a log under XDG_STATE_HOME: point it at a temp dir.
if [[ "${1:-}" == --test ]]; then
    test_state_dir="$(mktemp -d "${TMPDIR:-/tmp}/lessons-setup-state.XXXXXX")"
    trap 'rm -rf "$test_state_dir"' EXIT # single quotes: expanded when the trap runs, so no quote in the path can break it
    export XDG_STATE_HOME="$test_state_dir"
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly KNOWN_DOMAINS="work personal shared"
readonly KNOWN_AGENTS="opencode claude"
readonly MCP_SERVER_NAME="lessons"
readonly SKILL_NAME="lessons"
# The skill this repo ships, copied into each agent's skills directory by install_skill.
readonly SKILL_SOURCE="$REPO_ROOT/skills/$SKILL_NAME/SKILL.md"

# The opencode plugin this repo ships: it runs the prompt hook before each message (opencode has no hook config of its own).
readonly PLUGIN_NAME="lessons-hook.js"
readonly PLUGIN_SOURCE="$REPO_ROOT/integrations/opencode/$PLUGIN_NAME"
readonly EXIT_USAGE=2
readonly EXIT_FAILURE=1
readonly KNOWN_UPDATE_MODES="live on-demand"
readonly DEFAULT_UPDATE_MODE="live"
readonly DEFAULT_PULL_EVERY_MINUTES=10
# 18 digits always fit a bash integer (signed 64-bit) and the config's u64.
readonly MAX_MINUTES_DIGITS=18
# The usage text is the comment block at the top of this file, lines 2 to 11.
readonly USAGE_FIRST_LINE=2
readonly USAGE_LAST_LINE=11
# A per-user log directory: a fixed name in a shared /tmp could be pre-planted as a symlink.
readonly LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lessons"
readonly LOG_FILE="$LOG_DIR/setup.log"
# The status of a command killed by SIGALRM: 128 plus signal 14.
readonly EXIT_TIMED_OUT=142

dry_run=false
# Registering the MCP server is opt-in: by default agents reach lessons through the CLI skill and the prompt hook.
register_mcp=false
# How long a read-only MCP registration check may take; not readonly, so --test can shorten it.
mcp_check_timeout_seconds=10
debug=false

log_step() {
    mkdir -p "$LOG_DIR"
    printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE" >&2
}

log_debug() {
    if [[ "$debug" == true ]]; then
        printf '[%s] DEBUG: %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2
    fi
}

usage() {
    sed -n "${USAGE_FIRST_LINE},${USAGE_LAST_LINE}p" "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit "$EXIT_USAGE"
}

# --- Sync configuration -----------------------------------------------------------------------

# True when the script may ask questions: stdin is a terminal. --test sets LESSONS_SETUP_ASSUME_TTY=1
# to drive the questions with piped answers.
can_prompt() {
    [[ -t 0 || "${LESSONS_SETUP_ASSUME_TTY:-}" == 1 ]]
}

# Asks `question` on stderr and prints the answer, or `default_answer` when the answer is empty.
ask() {
    local question="$1" default_answer="$2" typed_answer=""
    if [[ -n "$default_answer" ]]; then
        printf '%s [%s]: ' "$question" "$default_answer" >&2
    else
        printf '%s: ' "$question" >&2
    fi
    IFS= read -r typed_answer || true # end of input counts as an empty answer
    printf '%s\n' "${typed_answer:-$default_answer}"
}

# Prints the keys found in `ssh_dir`, one per line: the private key when it sits beside its .pub,
# else the .pub itself (a key whose private half only an agent holds, such as 1Password).
list_ssh_keys() {
    local ssh_dir="$1" public_key_path
    for public_key_path in "$ssh_dir"/*.pub; do
        [[ -e "$public_key_path" ]] || continue # the glob matched nothing
        if [[ -e "${public_key_path%.pub}" ]]; then
            printf '%s\n' "${public_key_path%.pub}"
        else
            printf '%s\n' "$public_key_path"
        fi
    done
}

# Asks for a key: a number from the list of `ssh_dir` keys, or a path typed out. Prints the path.
ask_ssh_key() {
    local domain_name="$1" ssh_dir="$2" key_index=0 key_path chosen_key
    local -a found_keys=()
    while IFS= read -r key_path; do found_keys+=("$key_path"); done < <(list_ssh_keys "$ssh_dir")
    for key_path in ${found_keys[@]+"${found_keys[@]}"}; do
        key_index=$((key_index + 1))
        printf '  %s) %s\n' "$key_index" "$key_path" >&2
    done
    chosen_key="$(ask "SSH key for $domain_name (a number above, or a path)" "")"
    case "$chosen_key" in
        '')
            printf 'setup: an SSH key is required to sync %s\n' "$domain_name" >&2
            return 1
            ;;
        *[!0-9]*) printf '%s\n' "$chosen_key" ;; # a path
        *)
            if [[ "$chosen_key" -ge 1 && "$chosen_key" -le "${#found_keys[@]}" ]]; then
                printf '%s\n' "${found_keys[$((chosen_key - 1))]}"
            else
                printf 'setup: no key number %s\n' "$chosen_key" >&2
                return 1
            fi
            ;;
    esac
}

# A value as a TOML basic string: backslashes and double quotes escaped.
toml_string() {
    local raw_value="$1"
    raw_value="${raw_value//\\/\\\\}"
    printf '"%s"' "${raw_value//\"/\\\"}"
}

# Prints one [sync.<domain>] section.
sync_section_text() {
    local domain_name="$1" remote_url="$2" ssh_key="$3" update_mode="$4" pull_minutes="$5"
    printf '\n[sync.%s]\nremote = %s\nssh_key = %s\nupdate = %s\npull_every_minutes = %s\n' \
        "$domain_name" "$(toml_string "$remote_url")" "$(toml_string "$ssh_key")" "$(toml_string "$update_mode")" "$pull_minutes"
}

lower_text() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# `user@host` or `host`, with only the host part lower-cased: a user name is case-sensitive.
lower_host() {
    local authority="$1"
    case "$authority" in
        *@*) printf '%s@%s' "${authority%@*}" "$(lower_text "${authority##*@}")" ;;
        *) lower_text "$authority" ;;
    esac
}

trim_trailing_slashes() {
    local trimmed_text="$1"
    while [[ "$trimmed_text" == */ ]]; do trimmed_text="${trimmed_text%/}"; done
    printf '%s' "$trimmed_text"
}

# A remote in the form the lessons config compares remotes in (src/config.rs normalize_remote):
# host lower-cased, a trailing / and .git removed, a portless ssh:// URL written in the scp form.
normalized_remote() {
    local remote_url="$1" scheme_part after_scheme authority path_part
    remote_url="${remote_url#"${remote_url%%[![:space:]]*}"}" # trim leading space
    remote_url="${remote_url%"${remote_url##*[![:space:]]}"}" # trim trailing space
    case "$remote_url" in
        *://*)
            scheme_part="$(lower_text "${remote_url%%://*}")"
            after_scheme="${remote_url#*://}"
            authority="${after_scheme%%/*}"
            path_part="${after_scheme#"$authority"}"
            path_part="${path_part#/}"
            if [[ "$scheme_part" == ssh && "$authority" != *:* ]]; then
                remote_url="$(lower_host "$authority"):$path_part"
            else
                remote_url="$scheme_part://$(lower_host "$authority")/$path_part"
            fi
            ;;
        *:*) # scp-like user@host:path when no / comes before the first :, else a local path, left as it is
            [[ "${remote_url%%:*}" == */* ]] || remote_url="$(lower_host "${remote_url%%:*}"):${remote_url#*:}"
            ;;
    esac
    remote_url="$(trim_trailing_slashes "$remote_url")"
    trim_trailing_slashes "${remote_url%.git}"
    printf '\n'
}

# Prints the lines of [sync.<domain>] in `config_path`, header first, CR line endings removed; nothing
# when it is missing. A header still matches with surrounding spaces or a trailing # comment.
sync_section_lines() {
    local config_path="$1" domain_name="$2"
    [[ -f "$config_path" ]] || return 0
    awk -v section="[sync.$domain_name]" '
        { sub(/\r$/, "") }
        /^[ \t]*\[/ {
            header = $0
            sub(/[ \t]*#.*$/, "", header); sub(/^[ \t]+/, "", header); sub(/[ \t]+$/, "", header)
            in_section = (header == section)
        }
        in_section { print }' "$config_path"
}

# Prints `key`'s value from the [sync.<domain>] section of `config_path`, or nothing when the file, the section
# or the key is missing.
existing_sync_value() {
    local config_path="$1" domain_name="$2" key_name="$3"
    # Reads a "basic" string (only \\ and \" decoded; any other escape prints nothing) or a 'literal'
    # one; whatever follows the value, such as a comment, is ignored. Anything else prints nothing.
    # It reads to the end instead of `exit`: closing the pipe early could fail the writer under pipefail.
    sync_section_lines "$config_path" "$domain_name" | awk -v key="$key_name" -v squote="'" '
        !value_done && NR > 1 && match($0, "^[ \t]*" key "[ \t]*=[ \t]*") { # NR 1 is the header line
            rest = substr($0, RLENGTH + 1)
            if (match(rest, "^" squote "[^" squote "]*" squote)) { print substr(rest, 2, RLENGTH - 2); value_done = 1; next }
            if (!match(rest, /^"([^"\\]|\\.)*"/)) { value_done = 1; next }
            decoded = ""
            for (char_pos = 2; char_pos < RLENGTH; char_pos++) {
                current_char = substr(rest, char_pos, 1)
                if (current_char == "\\") {
                    char_pos++
                    current_char = substr(rest, char_pos, 1)
                    if (current_char != "\\" && current_char != "\"") { value_done = 1; next }
                }
                decoded = decoded current_char
            }
            print decoded
            value_done = 1
        }'
}

# True when `config_path` has a [sync.<domain>] header, even one whose values cannot be read.
has_sync_section() {
    local config_path="$1" domain_name="$2"
    [[ -n "$(sync_section_lines "$config_path" "$domain_name")" ]]
}

# True for a whole number of minutes, 1 or more, short enough for a bash and a u64 integer.
is_valid_minutes() {
    [[ "$1" =~ ^[1-9][0-9]*$ && ${#1} -le $MAX_MINUTES_DIGITS ]]
}

is_known_update_mode() {
    case " $KNOWN_UPDATE_MODES " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

# Checks the sync flags before anything runs, so a bad combination has no side effects.
validate_sync_flags() {
    local flag_remote="$1" flag_key="$2" flag_mode="$3" flag_minutes="$4"
    if [[ -n "$flag_remote" && -z "$flag_key" ]]; then
        printf 'setup: --remote needs --ssh-key\n' >&2
        return 1
    fi
    if [[ -n "$flag_mode" ]] && ! is_known_update_mode "$flag_mode"; then
        printf 'setup: unknown --update "%s"; expected one of: %s\n' "$flag_mode" "$KNOWN_UPDATE_MODES" >&2
        return 1
    fi
    if [[ -n "$flag_minutes" ]] && ! is_valid_minutes "$flag_minutes"; then
        printf 'setup: --pull-every-minutes must be a whole number of 1 or more (at most %s digits), not "%s"\n' "$MAX_MINUTES_DIGITS" "$flag_minutes" >&2
        return 1
    fi
}

# Decides the [sync] sections for `domain_names`, from flags or, in a terminal, from answers, and
# prints them. Domains given the same remote get the same key, because one clone has one key. A
# domain that already has a section in `config_path` is shown its current remote and key and asked
# whether to keep or change; on "change" it is re-prompted like a new domain. A domain with no
# existing section is asked fresh. Domains given the same remote get the same key, because one clone
# has one key.
# Arguments: config path, remote, key, mode, minutes (empty when not given as flags), then the domains.
decide_sync_sections() {
    local config_path="$1" flag_remote="$2" flag_key="$3" flag_mode="$4" flag_minutes="$5"
    shift 5
    local domain_name remote_url ssh_key update_mode pull_minutes previous_remote="" remote_index existing_remote
    local -a seen_remotes=() seen_keys=()
    local ssh_dir="${LESSONS_SETUP_SSH_DIR:-$HOME/.ssh}"
    local answer
    log_debug "decide_sync_sections: config_path='$config_path' flags remote='$flag_remote' key='$flag_key' domains=$*"
    for domain_name in "$@"; do
        if has_sync_section "$config_path" "$domain_name"; then
            existing_remote="$(existing_sync_value "$config_path" "$domain_name" remote)"
            log_step "sync: $config_path already has [sync.$domain_name] for ${existing_remote:-a remote this script cannot read}"
            if [[ -z "$existing_remote" ]]; then
                log_step "sync: [sync.$domain_name] has no readable remote; it will be re-asked like a new domain"
            else
                answer="y" # not interactive: the existing section is kept
                can_prompt && answer="$(ask "Keep sync for $domain_name as-is? (y = keep, n = change URL and key)" "y")"
                case "$answer" in
                    N | n | [Nn][Oo]) ;; # fall through to the questions below, like a new domain
                    *) # anything but a no keeps the section, so a typo never edits the config
                        log_step "sync: [sync.$domain_name] kept as it is"
                        seen_remotes+=("$(normalized_remote "$existing_remote")")
                        seen_keys+=("$(existing_sync_value "$config_path" "$domain_name" ssh_key)")
                        previous_remote="$existing_remote"
                        continue
                        ;;
                esac
            fi
        fi
        if [[ -n "$flag_remote" ]]; then
            remote_url="$flag_remote"
        elif can_prompt; then
            if [[ -n "$previous_remote" ]]; then
                remote_url="$(ask "Sync repo URL for $domain_name (Enter = the same repo, - = do not sync $domain_name)" "$previous_remote")"
            else
                remote_url="$(ask "Sync repo URL for $domain_name (Enter = do not sync $domain_name)" "")"
            fi
        else
            remote_url=""
        fi
        if [[ -z "$remote_url" || "$remote_url" == - ]]; then
            log_step "sync: $domain_name not synced on this machine"
            continue
        fi
        ssh_key=""
        for remote_index in ${seen_remotes[@]+"${!seen_remotes[@]}"}; do
            [[ "${seen_remotes[$remote_index]}" == "$(normalized_remote "$remote_url")" ]] && ssh_key="${seen_keys[$remote_index]}"
        done
        if [[ -z "$ssh_key" ]]; then
            if [[ -n "$flag_key" ]]; then
                ssh_key="$flag_key"
            else
                ssh_key="$(ask_ssh_key "$domain_name" "$ssh_dir")" || return 1
            fi
        fi
        if [[ -n "$flag_remote" ]]; then
            update_mode="${flag_mode:-$DEFAULT_UPDATE_MODE}"
            pull_minutes="${flag_minutes:-$DEFAULT_PULL_EVERY_MINUTES}"
        else
            # Asked again until valid; at end of input `ask` gives the default, which is valid, so this ends.
            update_mode="$(ask "Update mode for $domain_name ($KNOWN_UPDATE_MODES)" "${flag_mode:-$DEFAULT_UPDATE_MODE}")"
            until is_known_update_mode "$update_mode"; do
                printf 'setup: unknown update mode "%s"; expected one of: %s\n' "$update_mode" "$KNOWN_UPDATE_MODES" >&2
                update_mode="$(ask "Update mode for $domain_name ($KNOWN_UPDATE_MODES)" "${flag_mode:-$DEFAULT_UPDATE_MODE}")"
            done
            pull_minutes="$(ask "Pull at most every N minutes for $domain_name" "${flag_minutes:-$DEFAULT_PULL_EVERY_MINUTES}")"
            until is_valid_minutes "$pull_minutes"; do
                printf 'setup: pull every N minutes must be a whole number of 1 or more (at most %s digits), not "%s"\n' "$MAX_MINUTES_DIGITS" "$pull_minutes" >&2
                pull_minutes="$(ask "Pull at most every N minutes for $domain_name" "${flag_minutes:-$DEFAULT_PULL_EVERY_MINUTES}")"
            done
        fi
        seen_remotes+=("$(normalized_remote "$remote_url")")
        seen_keys+=("$ssh_key")
        previous_remote="$remote_url"
        sync_section_text "$domain_name" "$remote_url" "$ssh_key" "$update_mode" "$pull_minutes"
    done
}

# Appends `sections_text` to `config_path`, skipping any [sync.<domain>] the file already has (that
# one is shown, never edited). A domain that was re-prompted to change has its old section removed
# from config_path first, then the new section is appended. An existing file is backed up first;
# its path is printed on stdout ("none" when there was no file). Under --dry-run it only logs what
# it would write.
append_sync_sections() {
    local config_path="$1" sections_text="$2" backup_path="none" section_name section_domain
    local new_text="" section_line
    local -a replace_domains=()
    while IFS= read -r section_line; do
        case "$section_line" in
            '[sync.'*']')
                section_name="$section_line"
                section_domain="${section_name#\[sync.}" # [sync.work] -> work
                section_domain="${section_domain%\]}"
                if has_sync_section "$config_path" "$section_domain"; then
                    replace_domains+=("$section_domain")
                    log_step "sync: $config_path already has $section_name; it will be replaced:"
                    sync_section_lines "$config_path" "$section_domain" | tee -a "$LOG_FILE" >&2
                fi
                new_text+=$'\n'"$section_line"$'\n'
                ;;
            '') ;;
            *) new_text+="$section_line"$'\n' ;;
        esac
    done <<<"$sections_text"
    if [[ -z "$new_text" ]]; then
        log_step "sync: nothing to add to $config_path"
        printf '%s\n' "$backup_path"
        return 0
    fi
    if [[ "$dry_run" == true ]]; then
        log_step "sync: would write to $config_path:$new_text"
        printf '%s\n' "$backup_path"
        return 0
    fi
    mkdir -p "$(dirname "$config_path")"
    if [[ -f "$config_path" ]]; then
        backup_path="$config_path.bak-$(date -u +%Y%m%dT%H%M%SZ)"
        cp -p "$config_path" "$backup_path"
        log_step "sync: backed up $config_path to $backup_path"
        # Remove sections that are being replaced from the existing config before appending. A replaced
        # section ends at the next table header of ANY kind, so a following [hook] or [mcp] is kept. A header
        # is read as in sync_section_lines (CR, comment and blanks ignored); a line with a comma or an equals
        # sign, such as an array element, is never a header. awk also keeps a last line with no newline.
        # Known limit, only for hand-edited files: a bare [x] line inside a multi-line array ends the skip, and
        # a [sync.<domain>.sub] table is not removed with its parent; a result that does not load is restored.
        if [[ ${#replace_domains[@]} -gt 0 ]]; then
            local kept_text replaced_csv end_marker='__LESSONS_AWK_DONE__'
            replaced_csv="$(printf '%s,' "${replace_domains[@]}")"
            kept_text="$(
                awk -v replaced_csv="$replaced_csv" '
                    BEGIN {
                        domain_count = split(replaced_csv, replaced_domains, ",")
                        for (domain_index = 1; domain_index <= domain_count; domain_index++)
                            if (replaced_domains[domain_index] != "") replaced_headers["[sync." replaced_domains[domain_index] "]"] = 1
                    }
                    {
                        header = $0
                        sub(/\r$/, "", header); sub(/[ \t]*#.*$/, "", header); sub(/^[ \t]+/, "", header); sub(/[ \t]+$/, "", header)
                        if (header ~ /^\[\[?[^][,=]+\]\]?$/) skipping = (header in replaced_headers)
                    }
                    !skipping { print }' "$config_path" && printf '%s' "$end_marker" # printed only when awk succeeded
            )"
            if [[ "$kept_text" != *"$end_marker" ]]; then # awk failed: leave the config as it is rather than truncate it
                log_step "ERROR: could not remove the replaced sections from $config_path; it was left as it is (backup: $backup_path)"
                return 1
            fi
            printf '%s' "${kept_text%"$end_marker"}" >"$config_path" # the marker keeps trailing newlines that $(...) would strip
        fi
    else
        printf '# lessons settings; see docs/config.sample.toml for every key.\n' >"$config_path"
    fi
    printf '%s' "$new_text" >>"$config_path"
    log_step "sync: appended to $config_path:$new_text"
    printf '%s\n' "$backup_path"
}

# Decides, appends and validates the [sync] sections for the given domains.
# Arguments: lessons binary, LESSONS_HOME, remote, key, mode, minutes, then the domains.
configure_sync() {
    local lessons_binary="$1" lessons_home="$2" flag_remote="$3" flag_key="$4" flag_mode="$5" flag_minutes="$6"
    shift 6
    local config_path="$lessons_home/config.toml" sections_text backup_path rc
    log_debug "configure_sync: flags remote='$flag_remote' key='$flag_key' mode='$flag_mode' minutes='$flag_minutes' domains=$*"
    if [[ -z "$flag_remote" ]] && ! can_prompt; then
        log_step "sync: not a terminal and no --remote given; sync left unconfigured (see docs/config.sample.toml)"
        return 0
    fi
    validate_sync_flags "$flag_remote" "$flag_key" "$flag_mode" "$flag_minutes" || return 1
    sections_text="$(decide_sync_sections "$config_path" "$flag_remote" "$flag_key" "$flag_mode" "$flag_minutes" "$@")" || return 1
    if [[ -z "$sections_text" ]]; then
        log_step "sync: no domain to sync"
        return 0
    fi
    log_debug "configure_sync: sections_text to append:"$'\n'"$sections_text"
    backup_path="$(append_sync_sections "$config_path" "$sections_text")" || return 1
    log_debug "configure_sync: backup_path='$backup_path'"
    if [[ "$dry_run" == true ]]; then
        return 0
    fi
    validate_config "$lessons_binary" "$lessons_home" "$config_path" "$backup_path"
    rc=$?
    if [[ "$rc" -eq 2 ]]; then
        # User chose to keep partial config despite validation failure
        log_step "sync: $config_path kept despite validation failure (rc=2)"
        log_debug "configure_sync: kept partial config rc=2"
        return 0
    fi
    if [[ "$rc" -ne 0 ]]; then
        # validate_config returned 1 (forgotten/new file removed) or other failure
        log_debug "configure_sync: validation failed rc=$rc"
        return 1
    fi
    # rc == 0 : config is valid, continue
    log_debug "configure_sync: config valid rc=0"
    return 0
}

# Loads the config through lessons itself, so a misspelled key fails now, not at the first sync.
# `lessons search` without --in reads config.toml (for default_search), and with it every [sync]
# rule; `list` does not read the config at all. On failure the user is asked whether to keep the
# partial config or forget it all; if non-interactive, or the user chooses to forget, the file is
# put back the way it was. Returns 0 if valid, 1 if forgotten, 2 if kept-but-invalid.
validate_config() {
    local lessons_binary="$1" lessons_home="$2" config_path="$3" backup_path="$4"
    if LESSONS_HOME="$lessons_home" "$lessons_binary" search setup-config-check --limit 1 >/dev/null; then
        log_step "sync: $config_path loads"
        log_debug "validate_config: loaded rc=0"
        return 0
    fi
    if [[ "$backup_path" == none ]]; then
        rm -f "$config_path"
        log_step "ERROR: $config_path did not load; it was new, so it was removed"
        log_debug "validate_config: forgotten rc=1"
        return 1
    fi
    # Offer to keep the partial config if interactive; otherwise always restore the backup.
    if can_prompt; then
        local answer
        answer="$(ask "Config validation failed. Keep partial config? (y/N)" "")"
        if [[ "${answer:-}" =~ ^[Yy]$ ]]; then
            log_step "sync: $config_path kept despite validation failure"
            log_debug "validate_config: kept-but-invalid rc=2"
            return 2
        fi
    fi
    cp -p "$backup_path" "$config_path"
    log_step "ERROR: $config_path did not load; restored from $backup_path"
    log_debug "validate_config: restored backup rc=1"
    return 1
}

# Names the platform from `uname -s`, `uname -r` and $WSL_DISTRO_NAME: "unix" (Linux, macOS), "wsl2", "wsl1" or "windows"
# (Git Bash, MSYS, Cygwin). Only unix and wsl2 are supported: on Windows `lessons` is built and run inside WSL2, as a
# Linux program; a native Windows build is not supported yet.
platform_kind() {
    local kernel_name="$1" kernel_release="$2" wsl_distro="$3"
    case "$kernel_name" in
        MINGW* | MSYS* | CYGWIN*) printf 'windows\n' ;;
        *)
            # WSL1 reports a kernel with a capital M, `4.4.0-19041-Microsoft`; WSL2 kernels say `microsoft-standard-WSL2` in
            # lower case, and a custom one may drop the `WSL2`. A WSL distro with any other kernel is a WSL2 as well.
            case "$kernel_release" in
                *WSL2* | *microsoft*) printf 'wsl2\n' ;;
                *Microsoft*) printf 'wsl1\n' ;;
                *)
                    case "$wsl_distro" in
                        '') printf 'unix\n' ;;
                        *) printf 'wsl2\n' ;;
                    esac
                    ;;
            esac
            ;;
    esac
}

# Refuses a platform `lessons` is not built for, and warns when the data would sit on the Windows drive from WSL2.
check_platform() {
    local kernel_name="$1" kernel_release="$2" wsl_distro="$3" lessons_home="$4" kind
    kind="$(platform_kind "$kernel_name" "$kernel_release" "$wsl_distro")"
    case "$kind" in
        windows)
            printf 'setup: native Windows is not supported; install WSL2 and run this script inside it.\n' >&2
            return 1
            ;;
        wsl1)
            printf 'setup: this is WSL1; lessons needs WSL2 (run `wsl --set-version <distro> 2` from Windows).\n' >&2
            return 1
            ;;
        wsl2)
            case "$lessons_home" in
                /mnt/[a-z] | /mnt/[a-z]/*) log_step "WARNING: $lessons_home is on the Windows drive; keep LESSONS_HOME inside the Linux filesystem (file modes and SQLite locking are unreliable there)" ;;
                *) ;;
            esac
            ;;
        *) ;;
    esac
}

# Prints each word of the comma list `csv_text` on its own line, failing on a word that is not
# in `known_words`. `list_name` only labels the error.
validated_list() {
    local list_name="$1" csv_text="$2" known_words="$3"
    local requested_word
    local -a requested_words=()
    IFS=',' read -r -a requested_words <<<"$csv_text"
    for requested_word in ${requested_words[@]+"${requested_words[@]}"}; do
        case " $known_words " in
            *" $requested_word "*) printf '%s\n' "$requested_word" ;;
            *)
                printf 'setup: unknown %s "%s"; expected one of: %s\n' "$list_name" "$requested_word" "$known_words" >&2
                return 1
                ;;
        esac
    done
}

# Prints the command that registers the MCP server with `agent_name`, one word per line, so the
# same words are both run and checked by --test.
agent_register_command() {
    local agent_name="$1" lessons_binary="$2"
    case "$agent_name" in
        opencode) printf '%s\n' opencode mcp add --global "$MCP_SERVER_NAME" -- "$lessons_binary" mcp ;;
        claude) printf '%s\n' claude mcp add --scope user "$MCP_SERVER_NAME" -- "$lessons_binary" mcp ;;
        *)
            printf 'setup: no register command for agent "%s"\n' "$agent_name" >&2
            return 1
            ;;
    esac
}

# Runs a command, or only logs it under --dry-run.
run_step() {
    log_step "run: $*"
    if [[ "$dry_run" == true ]]; then
        return 0
    fi
    "$@"
}

register_agent() {
    local agent_name="$1" lessons_binary="$2"
    local command_word
    local -a command_words=()
    if ! command -v "$agent_name" >/dev/null 2>&1; then
        log_step "skip $agent_name: not installed"
        return 0
    fi
    while IFS= read -r command_word; do
        command_words+=("$command_word")
    done < <(agent_register_command "$agent_name" "$lessons_binary")
    # A failed registration (already registered, an older CLI) must not undo the steps before it.
    if ! run_step "${command_words[@]}"; then
        log_step "WARNING: registering with $agent_name failed; see the README to add it by hand"
    fi
}

# Runs one detection command with stdin closed, stderr dropped and a time bound, so a hung or prompting agent CLI
# cannot stall setup. perl because macOS has no `timeout`; the alarm survives exec, so SIGALRM kills the command itself.
# The braces also hide the shell's own "Alarm clock" job message; perl's, the command's and that message are dropped,
# while the timeout warning after them still reaches the terminal. A missing perl is logged and reads as "not
# registered", the safe direction. Prints the command's stdout.
run_bounded_detection() {
    local detection_status=0
    if ! command -v perl >/dev/null 2>&1; then
        log_step "WARNING: perl not found, so '$*' was not run; treated as not registered"
        return 1
    fi
    { perl -e 'alarm shift; exec @ARGV or exit 127' "$mcp_check_timeout_seconds" "$@" </dev/null; } 2>/dev/null \
        || detection_status=$?
    [[ $detection_status -ne $EXIT_TIMED_OUT ]] \
        || log_step "WARNING: '$*' gave no answer in ${mcp_check_timeout_seconds}s; treated as not registered"
    return "$detection_status"
}

# Without --mcp, setup registers nothing, and a lessons MCP server an earlier run registered stays in place: setup only
# logs how to remove it. Detection is read-only and runs directly, not through run_step, so a dry run still reports it.
# A failed or unexpected detection counts as "not registered": a note is never worth failing setup over.
note_existing_mcp_registration() {
    local agent_name="$1" listed_servers removal_hint
    if ! command -v "$agent_name" >/dev/null 2>&1; then
        log_step "skip $agent_name MCP check: not installed"
        return 0
    fi
    case "$agent_name" in
        claude)
            run_bounded_detection claude mcp get "$MCP_SERVER_NAME" >/dev/null || return 0 # exit 0 only when registered
            removal_hint="claude mcp remove $MCP_SERVER_NAME --scope user"
            ;;
        opencode)
            # shortcut: the `opencode mcp list` format is assumed (no registration was at hand to check); confirm it on
            # the first real registration. Captured first, so an early grep exit cannot fail the pipe under pipefail.
            listed_servers="$(run_bounded_detection opencode mcp list)" || return 0
            # The name as a whole whitespace-bounded token: `my-lessons` or `lessons-x` is not ours.
            grep -qE "(^|[[:space:]])$MCP_SERVER_NAME([[:space:]:]|\$)" <<<"$listed_servers" || return 0
            removal_hint="delete the $MCP_SERVER_NAME entry under mcp in opencode.jsonc (opencode has no mcp remove)"
            ;;
        *) return 0 ;;
    esac
    log_step "note: $agent_name still has the $MCP_SERVER_NAME MCP server registered; setup leaves it (--mcp registers it). To remove it: $removal_hint"
}

# The directory `agent_name` loads the skill from: its skills directory plus the skill's own name. Prints one absolute
# path, or fails for an agent with no skills directory or a base that is not an absolute path.
skill_install_dir() {
    # Each agent has its own skills root; opencode follows XDG_CONFIG_HOME when it is set, Claude Code uses ~/.claude.
    # An unknown agent is an error, never a guessed path (the caller would then write into it). So is a base that is
    # not absolute: an empty HOME would aim at the filesystem root, a relative XDG_CONFIG_HOME at the current directory.
    local agent_name="$1" skills_base
    case "${HOME:-}" in
        /?*) ;;
        *)
            printf 'setup: HOME is empty or not an absolute path\n' >&2
            return 1
            ;;
    esac
    case "$agent_name" in
        claude) skills_base="$HOME/.claude/skills" ;;
        opencode) skills_base="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/skills" ;;
        *)
            printf 'setup: no skills directory for agent "%s"\n' "$agent_name" >&2
            return 1
            ;;
    esac
    case "$skills_base" in
        /*) printf '%s\n' "$skills_base/$SKILL_NAME" ;;
        *)
            printf 'setup: the skills directory "%s" is not an absolute path; check XDG_CONFIG_HOME\n' "$skills_base" >&2
            return 1
            ;;
    esac
}

# What to do about the skill in `target_dir`: prints `install`, `skip-exists` or `skip-symlink`. Pure: it only looks.
# The symlink check covers the skill directory and every directory above it up to HOME (or up to / when the target is
# outside HOME). Not guarded: a link above HOME, and another process creating SKILL.md between this check and the copy.
skill_install_decision() {
    # The second argument is the file that marks "already installed" (the skill's SKILL.md unless a caller says otherwise).
    # A symlink anywhere between HOME and the skill directory points into some other repository, such as the owner's own
    # skills or dotfiles repo: writing there would put files in that repo, so it wins over everything. An existing
    # SKILL.md, even a dangling link, is never overwritten. Name the two facts, then one `case` over both, with a failing
    # default arm so a new combination cannot fall through silently.
    local target_dir="$1" marker_file_name="${2:-SKILL.md}" tree_kind=plain skill_file_kind walked_path home_root="${HOME:-/}"
    home_root="${home_root%"${home_root##*[!/]}"}" # trailing slashes of HOME (one or many) would never equal what dirname prints
    walked_path="$target_dir"
    while [[ "$walked_path" != "$home_root" && "$walked_path" != / && "$walked_path" != . ]]; do
        [[ -L "$walked_path" ]] && tree_kind="link"
        walked_path="$(dirname "$walked_path")"
    done
    skill_file_kind="$([[ -e "$target_dir/$marker_file_name" || -L "$target_dir/$marker_file_name" ]] && echo there || echo none)"
    case "$tree_kind/$skill_file_kind" in
        link/*) printf '%s\n' skip-symlink ;;
        plain/there) printf '%s\n' skip-exists ;;
        plain/none) printf '%s\n' install ;;
        *) # defensive: the two facts only take the values above, so this arm cannot be reached today
            printf 'setup: unexpected skill facts "%s"\n' "$tree_kind/$skill_file_kind" >&2
            return 1
            ;;
    esac
}

# Copies the shipped skill into `agent_name`'s skills directory unless the decision says to leave it. Returns 0 for
# a skip or a failed copy (this step must not undo the steps before it); 1 only for an agent with no skills directory
# or a decision that failed.
install_skill() {
    # Same shape as register_agent: skip an agent that is not installed, then act on the decision. The decision is
    # captured first and checked, so a failing decision stops the step instead of falling through the `case`. The copy
    # goes through run_step, so --dry-run only logs it.
    local agent_name="$1" target_dir decision
    if ! command -v "$agent_name" >/dev/null 2>&1; then
        log_step "skip skill for $agent_name: not installed"
        return 0
    fi
    target_dir="$(skill_install_dir "$agent_name")" || return 1
    decision="$(skill_install_decision "$target_dir")" || return 1
    case "$decision" in
        install)
            if ! run_step mkdir -p "$target_dir" || ! run_step cp -- "$SKILL_SOURCE" "$target_dir/SKILL.md"; then
                log_step "WARNING: installing the skill for $agent_name failed; copy $SKILL_SOURCE to $target_dir by hand"
            fi
            ;;
        skip-exists) log_step "skip skill for $agent_name: $target_dir/SKILL.md already exists, left as it is" ;;
        skip-symlink) log_step "skip skill for $agent_name: a symlink on $target_dir or a directory above it (up to HOME), left alone" ;;
    esac
}

# Copies the opencode hook plugin into opencode's plugins directory, with the same guards as install_skill: never
# overwrites, leaves a symlinked plugins directory (or any directory above it up to HOME) alone, and returns 0 for a
# skip or a failed copy. Only opencode has this plugin; the other agent gets its hook from its own settings.
install_hook_plugin() {
    local agent_name="$1" plugins_dir decision
    if [[ "$agent_name" != opencode ]]; then
        return 0
    fi
    if ! command -v opencode >/dev/null 2>&1; then
        log_step "skip hook plugin for opencode: not installed"
        return 0
    fi
    case "${HOME:-}" in
        /?*) ;;
        *)
            printf 'setup: HOME is empty or not an absolute path\n' >&2
            return 1
            ;;
    esac
    plugins_dir="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/plugins"
    case "$plugins_dir" in
        /*) ;;
        *)
            printf 'setup: the plugins directory "%s" is not an absolute path; check XDG_CONFIG_HOME\n' "$plugins_dir" >&2
            return 1
            ;;
    esac
    decision="$(skill_install_decision "$plugins_dir" "$PLUGIN_NAME")" || return 1
    case "$decision" in
        install)
            if ! run_step mkdir -p "$plugins_dir" || ! run_step cp -- "$PLUGIN_SOURCE" "$plugins_dir/$PLUGIN_NAME"; then
                log_step "WARNING: installing the hook plugin failed; copy $PLUGIN_SOURCE to $plugins_dir by hand"
            fi
            ;;
        skip-exists) log_step "skip hook plugin: $plugins_dir/$PLUGIN_NAME already exists, left as it is" ;;
        skip-symlink) log_step "skip hook plugin: a symlink on $plugins_dir or a directory above it (up to HOME), left alone; link $PLUGIN_SOURCE there yourself" ;;
    esac
}

run_setup() {
    local domains_csv="$1" agents_csv="$2" flag_remote="$3" flag_key="$4" flag_mode="$5" flag_minutes="$6" skip_sync="$7" skip_skills="$8" debug="$9"
    local domain_name agent_name
    local -a domain_names=() agent_names=()
    check_platform "$(uname -s)" "$(uname -r)" "${WSL_DISTRO_NAME:-}" "${LESSONS_HOME:-$HOME/.lessons}" || exit "$EXIT_USAGE"
    # Validate first, in the current shell: inside the process substitutions below a failure would
    # be invisible to set -e.
    validated_list domain "$domains_csv" "$KNOWN_DOMAINS" >/dev/null || exit "$EXIT_USAGE"
    validated_list agent "$agents_csv" "$KNOWN_AGENTS" >/dev/null || exit "$EXIT_USAGE"
    while IFS= read -r domain_name; do domain_names+=("$domain_name"); done < <(validated_list domain "$domains_csv" "$KNOWN_DOMAINS")
    while IFS= read -r agent_name; do agent_names+=("$agent_name"); done < <(validated_list agent "$agents_csv" "$KNOWN_AGENTS")
    if [[ ${#domain_names[@]} -eq 0 ]]; then
        printf 'setup: --domains needs at least one domain (%s)\n' "$KNOWN_DOMAINS" >&2
        exit "$EXIT_USAGE"
    fi

    # Bad sync flags are refused before anything is installed or created.
    if [[ "$skip_sync" != true ]]; then
        validate_sync_flags "$flag_remote" "$flag_key" "$flag_mode" "$flag_minutes" || exit "$EXIT_USAGE"
    fi

    log_step "setup: repo $REPO_ROOT, domains ${domain_names[*]}, agents ${agent_names[*]:-none}, log $LOG_FILE"
    local lessons_binary bundled_binary="$REPO_ROOT/bin/lessons" user_bin_dir="$HOME/.local/bin"
    if [[ -f "$bundled_binary" && -x "$bundled_binary" ]]; then # -x alone is also true for a directory
        # A release zip carries a prebuilt binary, so no cargo is needed. install (not cp) sets mode 755 and replaces
        # the file, so a running MCP server keeps its old copy instead of failing with "Text file busy".
        lessons_binary="$user_bin_dir/lessons"
        run_step mkdir -p "$user_bin_dir"
        run_step install -m 755 "$bundled_binary" "$lessons_binary"
        [[ ":$PATH:" == *":$user_bin_dir:"* ]] ||
            log_step "WARNING: $user_bin_dir is not on PATH; to run lessons by name, add this line to your shell config: export PATH=\"\$HOME/.local/bin:\$PATH\""
    else
        if ! command -v cargo >/dev/null 2>&1; then
            # A dry run only shows the steps, so it goes on without cargo.
            if [[ "$dry_run" != true ]]; then
                log_step "ERROR: cargo not found; install Rust from https://rustup.rs"
                exit "$EXIT_FAILURE"
            fi
            log_step "note: cargo not found; a real run needs it (https://rustup.rs)"
        fi
        run_step cargo install --locked --path "$REPO_ROOT"
        # Where `cargo install` puts the binary: CARGO_INSTALL_ROOT, else CARGO_HOME, else ~/.cargo.
        lessons_binary="${CARGO_INSTALL_ROOT:-${CARGO_HOME:-$HOME/.cargo}}/bin/lessons"
    fi
    for domain_name in "${domain_names[@]}"; do
        run_step "$lessons_binary" init --domain "$domain_name"
    done
    if [[ "$skip_sync" != true ]]; then
        configure_sync "$lessons_binary" "${LESSONS_HOME:-$HOME/.lessons}" "$flag_remote" "$flag_key" "$flag_mode" "$flag_minutes" \
            "${domain_names[@]}" || exit "$EXIT_FAILURE"
    fi
    for agent_name in ${agent_names[@]+"${agent_names[@]}"}; do
        case "$register_mcp" in
            true) register_agent "$agent_name" "$lessons_binary" ;;
            *) note_existing_mcp_registration "$agent_name" ;;
        esac
    done
    if [[ "$skip_skills" != true ]]; then
        # The skill goes to every chosen agent, after the MCP registration or note; --no-skills skips this whole step.
        for agent_name in ${agent_names[@]+"${agent_names[@]}"}; do
            # A skill that cannot be installed must not stop the rest of setup (set -e would, on a return of 1).
            install_skill "$agent_name" || log_step "WARNING: no skill installed for $agent_name"
            install_hook_plugin "$agent_name" || log_step "WARNING: no hook plugin installed for $agent_name"
        done
    fi
    log_step "setup: done"
}

# The skill-install checks, run by --test in throwaway HOME dirs with a fake agent on the PATH. Called from
# run_self_test, whose check_equal and failure count it uses. Each guard of install_skill has a check that goes red
# when the guard is removed.
run_skill_self_test() {
    local test_root fake_bin bare_bin agent_name tool_name tool_path none_log
    test_root="$(mktemp -d "${TMPDIR:-/tmp}/lessons-setup-skill.XXXXXX")"
    # shellcheck disable=SC2064 # expand test_root now: it is local and gone when the trap runs
    trap "rm -rf '$test_root'" RETURN
    fake_bin="$test_root/bin"
    bare_bin="$test_root/bare"
    mkdir -p "$fake_bin" "$bare_bin"
    for agent_name in claude opencode; do
        printf '#!/bin/sh\nexit 0\n' >"$fake_bin/$agent_name"
        chmod +x "$fake_bin/$agent_name"
    done
    # A PATH with the tools install_skill needs but no agent, whatever is installed on this host.
    for tool_name in mkdir date tee dirname cp cat; do
        tool_path="$(command -v "$tool_name")"
        ln -s "$tool_path" "$bare_bin/$tool_name"
    done

    check_equal "skill dir: claude, opencode by default, opencode under XDG_CONFIG_HOME, in that order" \
        "/h/.claude/skills/lessons /h/.config/opencode/skills/lessons /x/opencode/skills/lessons" \
        "$(HOME=/h XDG_CONFIG_HOME='' skill_install_dir claude) $(HOME=/h XDG_CONFIG_HOME='' skill_install_dir opencode) $(HOME=/h XDG_CONFIG_HOME=/x skill_install_dir opencode)"
    check_equal "skill dir: an unknown agent has none, prints no path and says why" "refused 1" \
        "$(HOME=/h skill_install_dir cursor >/dev/null 2>&1 && echo accepted || echo refused) $(HOME=/h skill_install_dir cursor 2>&1 | grep -c "no skills directory for agent")"
    check_equal "skill dir: an empty or relative HOME, or a relative XDG_CONFIG_HOME, is refused" "refused refused refused" \
        "$(HOME='' XDG_CONFIG_HOME='' skill_install_dir claude >/dev/null 2>&1 && echo accepted || echo refused) $(HOME=rel XDG_CONFIG_HOME='' skill_install_dir opencode >/dev/null 2>&1 && echo accepted || echo refused) $(HOME=/h XDG_CONFIG_HOME=rel skill_install_dir opencode >/dev/null 2>&1 && echo accepted || echo refused)"

    # The decision: a symlink anywhere in the agent's tree wins, then an existing SKILL.md, else install.
    mkdir -p "$test_root/d-there/skills/lessons" "$test_root/d-other/skills" "$test_root/d-real/skills/lessons"
    : >"$test_root/d-there/skills/lessons/SKILL.md"
    ln -s "$test_root/d-real/skills" "$test_root/d-other/linked"
    : >"$test_root/d-real/skills/lessons/SKILL.md"
    mkdir -p "$test_root/d-dangling/skills/lessons"
    ln -s "$test_root/nowhere" "$test_root/d-dangling/skills/lessons/SKILL.md"
    check_equal "skill decision: fresh, existing, symlinked parent (even with a SKILL.md inside), dangling SKILL.md" \
        "install skip-exists skip-symlink skip-exists" \
        "$(HOME="$test_root" skill_install_decision "$test_root/d-fresh/skills/lessons") $(HOME="$test_root" skill_install_decision "$test_root/d-there/skills/lessons") $(HOME="$test_root" skill_install_decision "$test_root/d-other/linked/lessons") $(HOME="$test_root" skill_install_decision "$test_root/d-dangling/skills/lessons")"
    mkdir -p "$test_root/d-lesson-link/skills" "$test_root/d-root-real/skills" "$test_root/d-elsewhere/lessons"
    ln -s "$test_root/d-elsewhere/lessons" "$test_root/d-lesson-link/skills/lessons"
    ln -s "$test_root/d-root-real" "$test_root/d-agent-root-link"
    check_equal "skill decision: the skill directory itself or the agent's root being a symlink is skipped too" \
        "skip-symlink skip-symlink" \
        "$(HOME="$test_root" skill_install_decision "$test_root/d-lesson-link/skills/lessons") $(HOME="$test_root" skill_install_decision "$test_root/d-agent-root-link/skills/lessons")"

    # install_skill end to end, in a throwaway HOME with a fake agent on the PATH.
    local home_fresh="$test_root/h-fresh" home_link="$test_root/h-link" home_dry="$test_root/h-dry" home_none="$test_root/h-none" home_fail="$test_root/h-fail"
    mkdir -p "$home_fresh" "$home_link/.claude" "$home_dry" "$home_none" "$home_fail/.claude/skills"
    (HOME="$home_fresh" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude) >/dev/null 2>&1 || true
    check_equal "install_skill: a fresh HOME gets the shipped skill, byte for byte" "same" \
        "$(cmp -s "$SKILL_SOURCE" "$home_fresh/.claude/skills/lessons/SKILL.md" && echo same || echo different)"
    mkdir -p "$home_fresh/.claude/skills/lessons"
    printf 'edited by the user\n' >"$home_fresh/.claude/skills/lessons/SKILL.md"
    (HOME="$home_fresh" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude) >/dev/null 2>&1 || true
    check_equal "install_skill: a second run never overwrites an existing SKILL.md (back-to-back)" "edited by the user" \
        "$(cat "$home_fresh/.claude/skills/lessons/SKILL.md")"
    mkdir -p "$test_root/other-repo-skills"
    ln -s "$test_root/other-repo-skills" "$home_link/.claude/skills"
    (HOME="$home_link" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude) >/dev/null 2>&1 || true
    check_equal "install_skill: a skills directory that is a symlink into another repository is left untouched" "0" \
        "$(find "$test_root/other-repo-skills" -mindepth 1 | wc -l | tr -d ' ')"
    (HOME="$home_dry" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" dry_run=true install_skill claude) >/dev/null 2>&1 || true
    check_equal "install_skill: --dry-run writes nothing" "0" "$(find "$home_dry" -mindepth 1 | wc -l | tr -d ' ')"
    none_log="$(HOME="$home_none" XDG_CONFIG_HOME='' PATH="$bare_bin" install_skill claude 2>&1)" || true
    check_equal "install_skill: an agent that is not installed gets nothing and the log says so" "0 1" \
        "$(find "$home_none" -mindepth 1 | wc -l | tr -d ' ') $(printf '%s\n' "$none_log" | grep -c 'skip skill for claude: not installed')"
    # A target that is a regular file makes mkdir fail whoever runs the test (a root user could still write into a read-only directory).
    : >"$home_fail/.claude/skills/lessons"
    check_equal "install_skill: a failed copy only warns and the step still returns 0" "0 1" \
        "$(
            install_output="$(HOME="$home_fail" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude 2>&1)"
            exit_code=$?
            printf '%s %s' "$exit_code" "$(printf '%s\n' "$install_output" | grep -c 'WARNING: installing the skill')"
        )"

    # install_hook_plugin end to end: fresh install is byte for byte, an existing file is kept, a symlinked plugins
    # directory is left alone, claude gets nothing, and --dry-run writes nothing.
    local home_plug="$test_root/h-plug" home_plug_link="$test_root/h-plug-link" home_plug_dry="$test_root/h-plug-dry" home_plug_claude="$test_root/h-plug-claude"
    mkdir -p "$home_plug" "$home_plug_link/.config/opencode" "$home_plug_dry" "$home_plug_claude" "$test_root/other-repo-plugins"
    (HOME="$home_plug" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_hook_plugin opencode) >/dev/null 2>&1 || true
    check_equal "install_hook_plugin: a fresh HOME gets the shipped plugin, byte for byte" "same" \
        "$(cmp -s "$PLUGIN_SOURCE" "$home_plug/.config/opencode/plugins/$PLUGIN_NAME" && echo same || echo different)"
    printf 'edited by the user\n' >"$home_plug/.config/opencode/plugins/$PLUGIN_NAME"
    (HOME="$home_plug" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_hook_plugin opencode) >/dev/null 2>&1 || true
    check_equal "install_hook_plugin: a second run never overwrites an existing plugin (back-to-back)" "edited by the user" \
        "$(cat "$home_plug/.config/opencode/plugins/$PLUGIN_NAME")"
    ln -s "$test_root/other-repo-plugins" "$home_plug_link/.config/opencode/plugins"
    (HOME="$home_plug_link" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_hook_plugin opencode) >/dev/null 2>&1 || true
    check_equal "install_hook_plugin: a plugins directory that is a symlink into another repository is left untouched" "0" \
        "$(find "$test_root/other-repo-plugins" -mindepth 1 | wc -l | tr -d ' ')"
    (HOME="$home_plug_claude" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_hook_plugin claude) >/dev/null 2>&1 || true
    check_equal "install_hook_plugin: claude has no plugin and gets nothing" "0" "$(find "$home_plug_claude" -mindepth 1 | wc -l | tr -d ' ')"
    (HOME="$home_plug_dry" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" dry_run=true install_hook_plugin opencode) >/dev/null 2>&1 || true
    local home_plug_none="$test_root/h-plug-none"
    mkdir -p "$home_plug_none"
    (HOME="$home_plug_none" XDG_CONFIG_HOME='' PATH="$bare_bin" install_hook_plugin opencode) >/dev/null 2>&1 || true
    check_equal "install_hook_plugin: opencode not installed gets nothing" "0" "$(find "$home_plug_none" -mindepth 1 | wc -l | tr -d ' ')"
    check_equal "install_hook_plugin: --dry-run writes nothing" "0" "$(find "$home_plug_dry" -mindepth 1 | wc -l | tr -d ' ')"

    # A symlink anywhere between HOME and the skill directory is skipped, not only the three nearest paths.
    local home_anc="$test_root/h-anc"
    mkdir -p "$home_anc" "$test_root/dotfiles-real/opencode/skills"
    ln -s "$test_root/dotfiles-real" "$home_anc/.config"
    check_equal "skill decision: a symlinked ancestor below HOME (here ~/.config) is skipped, and HOME's own parents are not looked at" \
        "skip-symlink" \
        "$(HOME="$home_anc" skill_install_decision "$home_anc/.config/opencode/skills/lessons")"
    (HOME="$home_anc" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill opencode) >/dev/null 2>&1 || true
    check_equal "install_skill: nothing is written through a symlinked ancestor" "0" \
        "$(find "$test_root/dotfiles-real/opencode/skills" -mindepth 1 | wc -l | tr -d ' ')"

    # The skips say so in the log, with the reason.
    check_equal "install_skill: an existing SKILL.md and a symlink are each logged as a skip with their reason" "1 1" \
        "$(
            exists_log="$(HOME="$home_fresh" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude 2>&1)"
            link_log="$(HOME="$home_link" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude 2>&1)"
            printf '%s %s' "$(printf '%s\n' "$exists_log" | grep -c 'already exists, left as it is')" "$(printf '%s\n' "$link_log" | grep -c 'symlink on')"
        )"

    # A skill that cannot be installed (here a relative XDG_CONFIG_HOME for opencode) must not stop the rest of setup.
    local refused_run
    refused_run="$(
        HOME="$test_root/h-run" XDG_CONFIG_HOME=relative PATH="$fake_bin:$PATH" bash "${BASH_SOURCE[0]}" --domains work --agents opencode,claude --no-sync --dry-run 2>&1 </dev/null
        printf 'exit=%s\n' "$?"
    )"
    check_equal "setup: a skill refused for one agent warns, the other agent still gets its skill, and setup finishes with exit 0" "1 1 1 1" \
        "$(printf '%s\n' "$refused_run" | grep -c 'WARNING: no skill installed for opencode') $(printf '%s\n' "$refused_run" | grep -c 'run: cp -- .*\.claude/skills/lessons/SKILL.md') $(printf '%s\n' "$refused_run" | grep -c 'setup: done') $(printf '%s\n' "$refused_run" | grep -c '^exit=0$')"

    # A HOME written with a trailing slash still ends the walk, so a symlink ABOVE it (here the parent of HOME) is never looked at.
    mkdir -p "$test_root/real-parent/h"
    ln -s "$test_root/real-parent" "$test_root/link-parent"
    check_equal "skill decision: a HOME with one or several trailing slashes ends the walk at HOME, a link above it does not count" \
        "install install" \
        "$(HOME="$test_root/link-parent/h/" skill_install_decision "$test_root/link-parent/h/.claude/skills/lessons") $(HOME="$test_root/link-parent/h//" skill_install_decision "$test_root/link-parent/h/.claude/skills/lessons")"

    # A decision that fails stops the step with a failure, instead of falling through the case and returning 0.
    check_equal "install_skill: a failing decision makes the step fail and copies nothing" "1 0" \
        "$(
            skill_install_decision() { return 1; }
            mkdir -p "$test_root/h-faildec"
            (HOME="$test_root/h-faildec" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" install_skill claude) >/dev/null 2>&1
            exit_code=$?
            printf '%s %s' "$exit_code" "$(find "$test_root/h-faildec" -mindepth 1 | wc -l | tr -d ' ')"
        )"

    # The whole script: --no-skills leaves the step out, the default includes it (a dry run logs the copy, and writes nothing).
    local with_skills without_skills
    mkdir -p "$test_root/h-run"
    with_skills="$(HOME="$test_root/h-run" PATH="$fake_bin:$PATH" bash "${BASH_SOURCE[0]}" --domains work --agents claude --no-sync --dry-run 2>&1 </dev/null || true)"
    without_skills="$(HOME="$test_root/h-run" PATH="$fake_bin:$PATH" bash "${BASH_SOURCE[0]}" --domains work --agents claude --no-sync --no-skills --dry-run 2>&1 </dev/null || true)"
    check_equal "setup: the skill is installed by default and --no-skills leaves it out" "1 0" \
        "$(printf '%s\n' "$with_skills" | grep -c 'run: cp -- .*skills/lessons/SKILL.md') $(printf '%s\n' "$without_skills" | grep -c 'skills/lessons')"
    check_equal "setup: a dry run of the whole script writes no skill file" "0" \
        "$(find "$test_root/h-run" -name SKILL.md | wc -l | tr -d ' ')"
    local with_plugin without_plugin
    with_plugin="$(HOME="$test_root/h-run" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" bash "${BASH_SOURCE[0]}" --domains work --agents opencode --no-sync --dry-run 2>&1 </dev/null || true)"
    without_plugin="$(HOME="$test_root/h-run" XDG_CONFIG_HOME='' PATH="$fake_bin:$PATH" bash "${BASH_SOURCE[0]}" --domains work --agents opencode --no-sync --no-skills --dry-run 2>&1 </dev/null || true)"
    check_equal "setup: the opencode hook plugin is installed by default and --no-skills leaves it out" "1 0" \
        "$(printf '%s\n' "$with_plugin" | grep -c 'run: cp -- .*lessons-hook\.js') $(printf '%s\n' "$without_plugin" | grep -c 'lessons-hook')"

    # The shipped file itself.
    check_equal "shipped skill: named lessons in its frontmatter" "name: lessons" "$(sed -n 2p "$SKILL_SOURCE")"
    check_equal "shipped skill: ASCII only, no absolute home path" "0 0" \
        "$(LC_ALL=C awk '/[\200-\377]/ { count++ } END { print count + 0 }' "$SKILL_SOURCE") $(grep -c -E '/Users/|/home/' "$SKILL_SOURCE" || true)"
    check_equal "usage names --no-skills" "1" \
        "$(sed -n "${USAGE_FIRST_LINE},${USAGE_LAST_LINE}p" "${BASH_SOURCE[0]}" | grep -c -e '--no-skills')"
    check_equal "usage names --mcp" "1" \
        "$(sed -n "${USAGE_FIRST_LINE},${USAGE_LAST_LINE}p" "${BASH_SOURCE[0]}" | grep -c -e '\[--mcp\]')"
}

# The release-zip checks, run by --test: a copy of this script in a temp tree shaped like the unpacked binary zip, run
# with a temp HOME and fake cargo, claude and lessons that log their calls. Called from run_self_test, whose check_equal
# and failure count it uses.
run_bundle_self_test() {
    local test_root bundle_root fake_bin home_dir installed_binary first_status second_status tool_name
    test_root="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/lessons-setup-bundle.XXXXXX")" && pwd)" # pwd drops the // a TMPDIR ending in / gives, as REPO_ROOT does
    # shellcheck disable=SC2064 # expand test_root now: it is local and gone when the trap runs
    trap "rm -rf '$test_root'" RETURN
    bundle_root="$test_root/bundle"
    fake_bin="$test_root/fake-bin"
    home_dir="$test_root/home"
    installed_binary="$home_dir/.local/bin/lessons"
    mkdir -p "$bundle_root/scripts" "$fake_bin" "$home_dir"
    cp "$REPO_ROOT/scripts/setup.sh" "$bundle_root/scripts/setup.sh"
    for tool_name in cargo claude; do
        printf '#!/bin/sh\necho "%s $*" >>"%s/calls.log"\n' "$tool_name" "$test_root" >"$fake_bin/$tool_name"
        chmod +x "$fake_bin/$tool_name"
    done
    fn_write_fake_lessons() { # the zip's prebuilt binary; the build label tells two zips apart, mode 700 so a plain cp shows
        mkdir -p "$bundle_root/bin"
        printf '#!/bin/sh\n# build %s\necho "$0 $*" >>"%s/calls.log"\n' "$1" "$test_root" >"$bundle_root/bin/lessons"
        chmod 700 "$bundle_root/bin/lessons"
    }
    fn_run_bundle_setup() { # the PATH for the run; setup's output goes to setup-output.txt, its exit status is printed
        HOME="$home_dir" XDG_STATE_HOME="$test_root/state" LESSONS_HOME="$test_root/lessons-home" PATH="$1" \
            bash "$bundle_root/scripts/setup.sh" --domains shared --agents claude --no-sync --no-skills "${@:2}" \
            >"$test_root/setup-output.txt" 2>&1 && echo 0 || echo $?
    }

    fn_write_fake_lessons one
    first_status="$(fn_run_bundle_setup "$home_dir/.local/bin2:$fake_bin:$PATH" --mcp)" # a lookalike entry must not count as ~/.local/bin
    check_equal "release zip: bin/lessons is installed to ~/.local/bin and cargo is never called" "0 build-one 0" \
        "$first_status $(grep -o 'build one' "$installed_binary" 2>/dev/null | tr ' ' -) $(grep -c '^cargo ' "$test_root/calls.log" 2>/dev/null)"
    check_equal "release zip: init and the MCP registration use ~/.local/bin/lessons (with --mcp)" "1 1" \
        "$(grep -cxF "$installed_binary init --domain shared" "$test_root/calls.log" 2>/dev/null) $(grep -cxF "claude mcp add --scope user lessons -- $installed_binary mcp" "$test_root/calls.log" 2>/dev/null)"
    check_equal "release zip: ~/.local/bin missing from PATH is warned about, with the line to add" "1 1" \
        "$(grep -c '\.local/bin is not on PATH' "$test_root/setup-output.txt") $(grep -cF 'export PATH="$HOME/.local/bin:$PATH"' "$test_root/setup-output.txt")"

    fn_write_fake_lessons two
    second_status="$(fn_run_bundle_setup "$home_dir/.local/bin:$fake_bin:$PATH")"
    check_equal "release zip: a second run installs the newer binary, mode 755" "0 build-two -rwxr-xr-x" \
        "$second_status $(grep -o 'build two' "$installed_binary" 2>/dev/null | tr ' ' -) $(ls -l "$installed_binary" 2>/dev/null | cut -c1-10)"
    check_equal "release zip: ~/.local/bin on PATH gives no warning" "0" \
        "$(grep -c '\.local/bin is not on PATH' "$test_root/setup-output.txt")"

    rm -rf "${bundle_root:?}/bin" "${test_root:?}/calls.log"
    mkdir -p "$bundle_root/bin/lessons" # a directory passes -x, so only the -f test keeps it off the bundle branch
    fn_run_bundle_setup "$fake_bin:$PATH" >/dev/null # fails after cargo, at init: the fake cargo builds nothing
    check_equal "no bin/lessons file (a directory there): setup still calls cargo install" "1" \
        "$(grep -cxF "cargo install --locked --path $bundle_root" "$test_root/calls.log" 2>/dev/null)"

    rm -rf "${bundle_root:?}/bin" "${test_root:?}/calls.log"
    fn_write_fake_lessons three
    chmod 644 "$bundle_root/bin/lessons" # a regular file passes -f, so only the -x test keeps it off the bundle branch
    fn_run_bundle_setup "$fake_bin:$PATH" >/dev/null # fails after cargo, at init, as above
    check_equal "bin/lessons not executable: setup calls cargo install" "1" \
        "$(grep -cxF "cargo install --locked --path $bundle_root" "$test_root/calls.log" 2>/dev/null)"

    # MCP is opt-in: a run without --mcp registers nothing, and --mcp --dry-run only logs the registration.
    rm -rf "${bundle_root:?}/bin" "${test_root:?}/calls.log"
    fn_write_fake_lessons four
    fn_run_bundle_setup "$home_dir/.local/bin:$fake_bin:$PATH" >/dev/null
    check_equal "no --mcp: no MCP registration is run" "0" \
        "$(grep -c 'claude mcp add' "$test_root/calls.log" 2>/dev/null)"
    rm -f "${test_root:?}/calls.log"
    fn_run_bundle_setup "$home_dir/.local/bin:$fake_bin:$PATH" --mcp --dry-run >/dev/null
    check_equal "--mcp --dry-run: the registration is logged, not run" "1 0" \
        "$(grep -c 'run: claude mcp add --scope user lessons' "$test_root/setup-output.txt") $(cat "$test_root/calls.log" 2>/dev/null | grep -c 'claude mcp add')"
}

# The checks for note_existing_mcp_registration, run by --test with fake claude and opencode that log their calls. The
# fake `claude mcp get` exits FAKE_MCP_GET_EXIT; the fake `opencode mcp list` prints FAKE_MCP_LIST. Either one never
# answers when its value is `hang`. The checks shorten the time bound to 1 second. Called from
# run_self_test, whose check_equal and failure count it uses.
run_mcp_note_self_test() {
    local test_root fake_bin first_note second_note
    test_root="$(mktemp -d "${TMPDIR:-/tmp}/lessons-setup-mcp.XXXXXX")"
    # shellcheck disable=SC2064 # expand test_root now: it is local and gone when the trap runs
    trap "rm -rf '$test_root'" RETURN
    fake_bin="$test_root/fake-bin"
    mkdir -p "$fake_bin"
    printf '#!/bin/sh\necho "claude $*" >>"%s/calls.log"\n[ "$1 $2" = "mcp get" ] && { [ "${FAKE_MCP_GET_EXIT:-1}" = hang ] && exec sleep 30; exit "${FAKE_MCP_GET_EXIT:-1}"; }\nexit 0\n' "$test_root" >"$fake_bin/claude"
    printf '#!/bin/sh\necho "opencode $*" >>"%s/calls.log"\n[ "$1 $2" = "mcp list" ] && { [ "$FAKE_MCP_LIST" = hang ] && exec sleep 30; printf "%%s\\n" "$FAKE_MCP_LIST"; }\nexit 0\n' "$test_root" >"$fake_bin/opencode"
    chmod +x "$fake_bin/claude" "$fake_bin/opencode"
    fn_note_output() { # agent, get-exit, list-text, dry-run, PATH: prints the note lines without their time prefix, then the status
        ( FAKE_MCP_GET_EXIT="$2" FAKE_MCP_LIST="$3" PATH="$5" dry_run="$4" mcp_check_timeout_seconds=1 \
            note_existing_mcp_registration "$1" ) 2>&1 \
            | sed 's/^\[[^]]*\] //'
        echo "status ${PIPESTATUS[0]}"
    }

    first_note="$(fn_note_output claude 0 '' true "$fake_bin:/usr/bin:/bin")"
    second_note="$(fn_note_output claude 0 '' true "$fake_bin:/usr/bin:/bin")"
    check_equal "mcp note: a claude registration is noted with its remove command, under --dry-run" "1 1 status 0" \
        "$(grep -c '^note: claude still has the lessons MCP server registered' <<<"$first_note") $(grep -cF 'To remove it: claude mcp remove lessons --scope user' <<<"$first_note") $(tail -n 1 <<<"$first_note")"
    check_equal "mcp note: a second run prints the same note, and nothing is removed" "same 0" \
        "$([[ "$first_note" == "$second_note" ]] && echo same || echo differs) $(grep -c 'mcp remove' "$test_root/calls.log")"
    check_equal "mcp note: detection exiting 1 or 2 gives no note and status 0, under --dry-run too" "status 0|status 0|status 0" \
        "$(fn_note_output claude 1 '' false "$fake_bin:/usr/bin:/bin")|$(fn_note_output claude 2 '' false "$fake_bin:/usr/bin:/bin")|$(fn_note_output claude 1 '' true "$fake_bin:/usr/bin:/bin")"
    check_equal "mcp note: opencode listing lessons is noted with the opencode.jsonc hint; an empty list gives none" "1 status 0" \
        "$(fn_note_output opencode 1 'lessons  /bin/lessons mcp' false "$fake_bin:/usr/bin:/bin" | grep -c 'opencode.jsonc') $(fn_note_output opencode 1 '' false "$fake_bin:/usr/bin:/bin")"
    check_equal "mcp note: only the whole name lessons counts in the opencode list, after a status glyph too" "0 0 1" \
        "$(fn_note_output opencode 1 'my-lessons  /bin/x' false "$fake_bin:/usr/bin:/bin" | grep -c '^note:') $(fn_note_output opencode 1 'lessons-x  /bin/x' false "$fake_bin:/usr/bin:/bin" | grep -c '^note:') $(fn_note_output opencode 1 '  * lessons connected' false "$fake_bin:/usr/bin:/bin" | grep -c '^note:')"
    first_note="$(fn_note_output claude hang '' false "$fake_bin:/usr/bin:/bin")"
    second_note="$(fn_note_output opencode 1 hang false "$fake_bin:/usr/bin:/bin")"
    check_equal "mcp note: a check that never answers is cut off and logged, with no note, no shell job line and status 0" \
        "claude 1 0 0 status 0|opencode 1 0 0 status 0" \
        "$(for agent_note in "claude:$first_note" "opencode:$second_note"; do
            printf '%s %s %s %s %s|' "${agent_note%%:*}" \
                "$(grep -cF "WARNING: '${agent_note%%:*} mcp " <<<"${agent_note#*:}")" \
                "$(grep -c '^note:' <<<"${agent_note#*:}")" \
                "$(grep -c 'Alarm clock' <<<"${agent_note#*:}")" \
                "$(tail -n 1 <<<"${agent_note#*:}")"
        done | sed 's/|$//')"
    rm -f "$test_root/calls.log"
    # A PATH with the fakes and the tools log_step needs, but no perl.
    mkdir -p "$test_root/no-perl-bin"
    for tool_name in mkdir date tee; do ln -s "$(command -v "$tool_name")" "$test_root/no-perl-bin/$tool_name"; done
    first_note="$(fn_note_output claude 0 '' false "$fake_bin:$test_root/no-perl-bin")"
    check_equal "mcp note: without perl the check is logged as not run, with no note, no call and status 0" "1 0 status 0 0" \
        "$(grep -cF "WARNING: perl not found, so 'claude mcp get lessons' was not run" <<<"$first_note") $(grep -c '^note:' <<<"$first_note") $(tail -n 1 <<<"$first_note") $(cat "$test_root/calls.log" 2>/dev/null | grep -c 'mcp get')"
    check_equal "mcp note: an agent that is not installed is logged as skipped, with no note and no call" "skip claude MCP check: not installed status 0 0" \
        "$(fn_note_output claude 0 '' false /usr/bin:/bin | tr '\n' ' ')$(cat "$test_root/calls.log" 2>/dev/null | wc -l | tr -d ' ')"
}

# The sync-configuration checks, run by --test with piped answers in throwaway LESSONS_HOME dirs.
# Called from run_self_test, whose check_equal and failure count it uses.
run_sync_self_test() {
    local test_root lessons_binary="${LESSONS_BIN:-$REPO_ROOT/target/debug/lessons}" config_text
    [[ -n "${LESSONS_BIN:-}" || ! -x "$REPO_ROOT/bin/lessons" ]] || lessons_binary="$REPO_ROOT/bin/lessons" # a release zip has no target/, only its prebuilt bin/lessons
    local prompt_text quiet_text loud_text invalid_dir
    test_root="$(mktemp -d "${TMPDIR:-/tmp}/lessons-setup-test.XXXXXX")"
    # shellcheck disable=SC2064 # expand test_root now: it is local and gone when the trap runs
    trap "rm -rf '$test_root'" RETURN
    readonly SYNC_TEST_REMOTE="git@github.com:owner/lessons-repo.git"
    if [[ ! -x "$lessons_binary" ]] && command -v cargo >/dev/null 2>&1; then
        (cd "$REPO_ROOT" && cargo build -q) # the validation checks need a real lessons binary
    fi
    fn_configure() { # LESSONS_HOME, then configure_sync's flag arguments and domains; answers on stdin
        local lessons_home="$1"
        shift
        LESSONS_SETUP_SSH_DIR="$test_root/no-ssh-dir" configure_sync "$lessons_binary" "$lessons_home" "$@" 2>/dev/null || true # a failure must show as a FAIL below, not end --test under set -e
    }

    mkdir -p "$test_root/created"
    printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main '' '' | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/created" "" "" "" "" work >/dev/null
    config_text="$(cat "$test_root/created/config.toml" 2>/dev/null)"
    check_equal "a missing config is created with the answers" "1 1" \
        "$(grep -cxF '[sync.work]' <<<"$config_text") $(grep -cxF 'ssh_key = "/keys/main"' <<<"$config_text")"

    mkdir -p "$test_root/shared-key"
    printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main '' '' '' '' '' '' '' | LESSONS_SETUP_ASSUME_TTY=1 \
        fn_configure "$test_root/shared-key" "" "" "" "" work personal shared >/dev/null
    check_equal "one URL for all three domains gives one shared key" "3" \
        "$(grep -cxF 'ssh_key = "/keys/main"' "$test_root/shared-key/config.toml" 2>/dev/null)"

    mkdir -p "$test_root/existing"
    printf '[sync.work]\nremote = "git@github.com:owner/kept.git"\nssh_key = "/keys/kept"\n' >"$test_root/existing/config.toml"
    printf '%s\n' "y" "$SYNC_TEST_REMOTE" /keys/main '' '' '' '' | LESSONS_SETUP_ASSUME_TTY=1 \
        fn_configure "$test_root/existing" "" "" "" "" work shared >/dev/null
    config_text="$(cat "$test_root/existing/config.toml")"
    check_equal "an existing section is untouched and a missing one is appended" "1 1 1" \
        "$(grep -cxF 'remote = "git@github.com:owner/kept.git"' <<<"$config_text") $(grep -cxF '[sync.shared]' <<<"$config_text") $(grep -cxF '[sync.work]' <<<"$config_text")"
    check_equal "an existing config is backed up before the append" "1" \
        "$(find "$test_root/existing" -name 'config.toml.bak-*' | grep -c .)"

    mkdir -p "$test_root/skipped"
    printf '\n' | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/skipped" "" "" "" "" work >/dev/null
    check_equal "Enter on the first URL question syncs nothing" "no file" \
        "$([[ -e "$test_root/skipped/config.toml" ]] && echo file || echo 'no file')"

    mkdir -p "$test_root/dash"
    printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main '' '' - | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/dash" "" "" "" "" work shared >/dev/null
    check_equal "- on a later URL question skips that domain" "1 0" \
        "$(grep -cxF '[sync.work]' "$test_root/dash/config.toml") $(grep -cxF '[sync.shared]' "$test_root/dash/config.toml")"

    mkdir -p "$test_root/flags"
    prompt_text="$(LESSONS_SETUP_ASSUME_TTY=1 LESSONS_SETUP_SSH_DIR="$test_root/no-ssh-dir" configure_sync "$lessons_binary" "$test_root/flags" \
        "$SYNC_TEST_REMOTE" /keys/main on-demand "" work shared </dev/null 2>&1 >/dev/null || true)"
    check_equal "flags given: nothing is asked" "0 2" \
        "$(grep -c 'Sync repo URL\|SSH key for\|Update mode for' <<<"$prompt_text") $(grep -cxF 'update = "on-demand"' "$test_root/flags/config.toml")"

    mkdir -p "$test_root/no-tty"
    printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main | fn_configure "$test_root/no-tty" "" "" "" "" work >/dev/null
    check_equal "no terminal and no --remote: nothing is asked or written" "no file" \
        "$([[ -e "$test_root/no-tty/config.toml" ]] && echo file || echo 'no file')"

    check_equal "remotes normalize like src/config.rs" \
        "git@github.com:Owner/Repo git@github.com:o/r https://github.com/o/r ./a/b:c" \
        "$(normalized_remote ' git@GitHub.com:Owner/Repo.git/ ') $(normalized_remote 'ssh://git@GITHUB.com/o/r.git') $(normalized_remote 'HTTPS://GitHub.COM/o/r//') $(normalized_remote './a/b:c')"

    mkdir -p "$test_root/same-remote"
    printf '[sync.work]\nremote = "git@github.com:owner/lessons-repo"\nssh_key = "/keys/kept"\n' >"$test_root/same-remote/config.toml"
    prompt_text="$(printf '%s\n' "y" "$SYNC_TEST_REMOTE" '' '' | LESSONS_SETUP_ASSUME_TTY=1 LESSONS_SETUP_SSH_DIR="$test_root/no-ssh-dir" \
        configure_sync "$lessons_binary" "$test_root/same-remote" "" "" "" "" work shared 2>&1 >/dev/null || true)"
    check_equal "an existing section is asked keep-or-change once, and its key is lent to the same remote" "1 0 2" \
        "$(grep -c 'Keep sync for work' <<<"$prompt_text") $(grep -c 'SSH key for' <<<"$prompt_text") $(grep -cxF 'ssh_key = "/keys/kept"' "$test_root/same-remote/config.toml")"

    mkdir -p "$test_root/change"
    printf '[sync.work]\nremote = "git@github.com:owner/old.git"\nssh_key = "/keys/old"\n\n[mcp]\ndomains = ["work"]\n\n[sync.shared]\nremote = "git@github.com:owner/shared-kept.git"\nssh_key = "/keys/shared"\n' >"$test_root/change/config.toml"
    printf '%s\n' n git@github.com:owner/new.git /keys/new '' '' y | LESSONS_SETUP_ASSUME_TTY=1 \
        fn_configure "$test_root/change" "" "" "" "" work shared >/dev/null
    config_text="$(cat "$test_root/change/config.toml")"
    check_equal "n replaces only that section: new remote once, old gone, [mcp] and [sync.shared] kept" "1 0 1 1 1" \
        "$(grep -cxF 'remote = "git@github.com:owner/new.git"' <<<"$config_text") $(grep -cF 'owner/old.git' <<<"$config_text") $(grep -cxF '[mcp]' <<<"$config_text") $(grep -cxF 'remote = "git@github.com:owner/shared-kept.git"' <<<"$config_text") $(grep -cxF '[sync.work]' <<<"$config_text")"

    mkdir -p "$test_root/change-edge"
    printf '[sync.work] # note\r\nremote = "git@github.com:owner/old.git"\r\nssh_key = "/keys/old"\r\n\r\n  [mcp] # keep me\r\ndomains = ["work"]\r\n[hook]\r\nmax_results = 5' >"$test_root/change-edge/config.toml" # CRLF, comments, an indented header, no final newline
    printf '%s\n' n git@github.com:owner/new.git /keys/new '' '' | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/change-edge" "" "" "" "" work >/dev/null
    config_text="$(tr -d '\r' <"$test_root/change-edge/config.toml")"
    check_equal "n on a CRLF header with a comment: old gone, [mcp] kept, last line without newline kept" "1 0 1 1 1 1" \
        "$(grep -cxF 'remote = "git@github.com:owner/new.git"' <<<"$config_text") $(grep -cF 'owner/old.git' <<<"$config_text") $(grep -cE '^[[:space:]]*\[mcp\]' <<<"$config_text") $(grep -cxF 'domains = ["work"]' <<<"$config_text") $(grep -cxF '[hook]' <<<"$config_text") $(grep -cxF 'max_results = 5' <<<"$config_text")"

    mkdir -p "$test_root/no-word" "$test_root/double-bracket"
    printf '[sync.work]\nremote = "git@github.com:owner/old.git"\nssh_key = "/keys/old"\n' >"$test_root/no-word/config.toml"
    printf '%s\n' no git@github.com:owner/new.git /keys/new '' '' | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/no-word" "" "" "" "" work >/dev/null
    check_equal "no (the whole word) changes the section like n" "1" \
        "$(grep -cxF 'remote = "git@github.com:owner/new.git"' "$test_root/no-word/config.toml")"
    printf '[sync.work]\nremote = "git@github.com:owner/old.git"\nssh_key = "/keys/old"\n\n[[hook]]\nname = "keepme"\n\n\n' >"$test_root/double-bracket/config.toml"
    printf '%s\n' n git@github.com:owner/new.git /keys/new '' '' | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/double-bracket" "" "" "" "" work >/dev/null
    check_equal "a [[table]] ends the replaced section, and trailing blank lines are kept" "1 1 3" \
        "$(grep -cxF '[[hook]]' "$test_root/double-bracket/config.toml") $(grep -cxF 'name = "keepme"' "$test_root/double-bracket/config.toml") $(grep -c '^$' "$test_root/double-bracket/config.toml")"

    mkdir -p "$test_root/change-crlf"
    printf '[sync.work]\r\nremote = "git@github.com:owner/old.git"\r\nssh_key = "/keys/old"\r\n[mcp]\r\ndomains = ["work"]\r\n' >"$test_root/change-crlf/config.toml" # a bare CRLF header: only the CR strip can match it
    printf '%s\n' n git@github.com:owner/new.git /keys/new '' '' | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/change-crlf" "" "" "" "" work >/dev/null
    config_text="$(tr -d '\r' <"$test_root/change-crlf/config.toml")"
    check_equal "n on a bare CRLF header: old section gone, [mcp] kept" "0 1" \
        "$(grep -cF 'owner/old.git' <<<"$config_text") $(grep -cxF '[mcp]' <<<"$config_text")"

    mkdir -p "$test_root/awk-fails" "$test_root/awk-shim"
    printf '#!/bin/bash\ncase "$*" in *replaced_csv*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v awk)" >"$test_root/awk-shim/awk" # fails only the removal call
    chmod +x "$test_root/awk-shim/awk"
    printf '[sync.work]\nremote = "git@github.com:owner/old.git"\nssh_key = "/keys/old"\n[mcp]\ndomains = ["work"]\n' >"$test_root/awk-fails/config.toml"
    cp "$test_root/awk-fails/config.toml" "$test_root/awk-fails.before"
    printf '%s\n' n git@github.com:owner/new.git /keys/new '' '' | PATH="$test_root/awk-shim:$PATH" LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/awk-fails" "" "" "" "" work >/dev/null
    check_equal "a failing awk leaves the config as it was, never truncated" "same" \
        "$(cmp -s "$test_root/awk-fails/config.toml" "$test_root/awk-fails.before" && echo same || echo changed)"

    mkdir -p "$test_root/yes-word"
    printf '[sync.work]\nremote = "git@github.com:owner/kept.git"\nssh_key = "/keys/kept"\n' >"$test_root/yes-word/config.toml"
    cp "$test_root/yes-word/config.toml" "$test_root/yes-word.before"
    printf '%s\n' yes | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/yes-word" "" "" "" "" work >/dev/null
    check_equal "yes (or a typo) keeps the section; only n changes it" "same" \
        "$(cmp -s "$test_root/yes-word/config.toml" "$test_root/yes-word.before" && echo same || echo changed)"

    mkdir -p "$test_root/invalid-keep" "$test_root/invalid-forget"
    for invalid_dir in invalid-keep invalid-forget; do
        printf 'bogus_key = 1\n' >"$test_root/$invalid_dir/config.toml"
        cp "$test_root/$invalid_dir/config.toml" "$test_root/$invalid_dir.before"
    done
    printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main '' '' y | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/invalid-keep" "" "" "" "" work >/dev/null
    printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main '' '' n | LESSONS_SETUP_ASSUME_TTY=1 fn_configure "$test_root/invalid-forget" "" "" "" "" work >/dev/null
    check_equal "a config that fails validation: y keeps the new section, anything else restores the backup" "1 same" \
        "$(grep -cxF '[sync.work]' "$test_root/invalid-keep/config.toml") $(cmp -s "$test_root/invalid-forget/config.toml" "$test_root/invalid-forget.before" && echo same || echo changed)"

    debug=false
    quiet_text="$(log_debug 'hidden' 2>&1)"
    debug=true
    loud_text="$(log_debug 'shown' 2>&1)"
    debug=false
    check_equal "log_debug prints only under --debug" "0 1" \
        "$(grep -c . <<<"$quiet_text") $(grep -c 'DEBUG: shown' <<<"$loud_text")"

    mkdir -p "$test_root/by-number/ssh"
    touch "$test_root/by-number/ssh/id_first" "$test_root/by-number/ssh/id_first.pub" "$test_root/by-number/ssh/id_second.pub"
    printf '%s\n' "$SYNC_TEST_REMOTE" 2 '' '' | LESSONS_SETUP_ASSUME_TTY=1 LESSONS_SETUP_SSH_DIR="$test_root/by-number/ssh" \
        configure_sync "$lessons_binary" "$test_root/by-number" "" "" "" "" work >/dev/null 2>&1 || true
    check_equal "a key chosen by number; an agent-only key keeps its .pub path" "1" \
        "$(grep -cxF "ssh_key = \"$test_root/by-number/ssh/id_second.pub\"" "$test_root/by-number/config.toml" 2>/dev/null)"

    check_equal "TOML strings escape backslashes and quotes" '"C:\\keys\\a\"b"' "$(toml_string 'C:\keys\a"b')"

    mkdir -p "$test_root/dry-run"
    dry_run=true
    fn_configure "$test_root/dry-run" "$SYNC_TEST_REMOTE" /keys/main "" "" work </dev/null >/dev/null
    dry_run=false
    check_equal "--dry-run writes no config" "no file" \
        "$([[ -e "$test_root/dry-run/config.toml" ]] && echo file || echo 'no file')"

    mkdir -p "$test_root/refused-state" "$test_root/refused-home"
    fn_refused() { # expected error text, then setup.sh arguments; "refused" only for exit 2 with that text
        local expected_error="$1" exit_code=0 error_text
        shift
        error_text="$(HOME="$test_root/refused-home" XDG_STATE_HOME="$test_root/refused-state" LESSONS_HOME="$test_root/refused-home" \
            bash "${BASH_SOURCE[0]}" --domains work --dry-run "$@" 2>&1 >/dev/null </dev/null)" || exit_code=$?
        [[ "$exit_code" -eq "$EXIT_USAGE" && "$error_text" == *"$expected_error"* ]] && printf 'refused' || printf 'ran'
    }
    check_equal "bad sync flags are refused before any step runs" "refused refused refused refused refused" \
        "$(fn_refused 'needs --ssh-key' --remote "$SYNC_TEST_REMOTE") $(fn_refused 'unknown --update' --remote "$SYNC_TEST_REMOTE" --ssh-key /k --update hourly) $(fn_refused 'whole number' --remote "$SYNC_TEST_REMOTE" --ssh-key /k --pull-every-minutes 0) $(fn_refused 'whole number' --remote "$SYNC_TEST_REMOTE" --ssh-key /k --pull-every-minutes ten) $(fn_refused 'whole number' --remote "$SYNC_TEST_REMOTE" --ssh-key /k --pull-every-minutes 9999999999999999999)"

    mkdir -p "$test_root/bad-answers"
    prompt_text="$(printf '%s\n' "$SYNC_TEST_REMOTE" /keys/main hourly on-demand 0 7 | LESSONS_SETUP_ASSUME_TTY=1 LESSONS_SETUP_SSH_DIR="$test_root/no-ssh-dir" \
        configure_sync "$lessons_binary" "$test_root/bad-answers" "" "" "" "" work 2>&1 >/dev/null || true)"
    check_equal "a bad typed mode or minutes is asked again" "1 1 1 1" \
        "$(grep -c 'unknown update mode "hourly"' <<<"$prompt_text") $(grep -c 'not "0"' <<<"$prompt_text") $(grep -cxF 'update = "on-demand"' "$test_root/bad-answers/config.toml" 2>/dev/null) $(grep -cxF 'pull_every_minutes = 7' "$test_root/bad-answers/config.toml" 2>/dev/null)"

    printf '%s\n' '[sync.work]' 'remote="git@github.com:o/tight"' "ssh_key = 'C:\\lit'  # 'note'" '[sync.shared]' \
        'remote = "git@github.com:o/r" # "note"' 'ssh_key = "C:\\keys\\a\"b"' '[sync.personal]' 'ssh_key = "a\tb"' >"$test_root/values.toml"
    check_equal "existing values: any spacing, comments ignored, literal and basic strings decoded, other escapes unread" \
        'git@github.com:o/tight|C:\lit|git@github.com:o/r|C:\keys\a"b||' \
        "$(existing_sync_value "$test_root/values.toml" work remote)|$(existing_sync_value "$test_root/values.toml" work ssh_key)|$(existing_sync_value "$test_root/values.toml" shared remote)|$(existing_sync_value "$test_root/values.toml" shared ssh_key)|$(existing_sync_value "$test_root/values.toml" personal ssh_key)|$(existing_sync_value "$test_root/values.toml" personal remote)"

    printf '[sync.workx]\nremote = "x"\n[sync.work]   \nremote = "spaced"\nremote = "duplicate"\n  [sync.shared] # note\nremote = "commented"\r\n[sync.personal]\r\nremote = "crlf"\r\n' >"$test_root/headers.toml"
    fn_section_state() { # domain; prints "<found|missing>:<remote>"
        has_sync_section "$test_root/headers.toml" "$1" && printf 'found' || printf 'missing'
        printf ':%s' "$(existing_sync_value "$test_root/headers.toml" "$1" remote)"
    }
    check_equal "headers match with trailing spaces, a comment or CRLF, and never by prefix" \
        "found:spaced found:commented found:crlf" "$(fn_section_state work) $(fn_section_state shared) $(fn_section_state personal)"

    if [[ -x "$lessons_binary" ]]; then
        mkdir -p "$test_root/restored"
        printf 'default_search = ["work"]\n' >"$test_root/restored/config.toml"
        cp -p "$test_root/restored/config.toml" "$test_root/restored/original.toml"
        printf '\n[sync.work]\nremtoe = "typo"\n' >>"$test_root/restored/config.toml"
        validate_config "$lessons_binary" "$test_root/restored" "$test_root/restored/config.toml" "$test_root/restored/original.toml" 2>/dev/null || true
        check_equal "a failed validation restores the backup" "default_search = [\"work\"]" "$(cat "$test_root/restored/config.toml")"

        mkdir -p "$test_root/invalid"
        printf '[sync.work]\nremote = "git@github.com:owner/r.git"\nssh_key = "/keys/main"\nremtoe = "typo"\n' >"$test_root/invalid/config.toml"
        check_equal "a misspelled key fails validation and a new file is removed" "refused no file" \
            "$(validate_config "$lessons_binary" "$test_root/invalid" "$test_root/invalid/config.toml" none 2>/dev/null && echo loaded || echo refused) $([[ -e "$test_root/invalid/config.toml" ]] && echo file || echo 'no file')"
        check_equal "a valid appended config passes validation" "loaded" \
            "$(validate_config "$lessons_binary" "$test_root/created" "$test_root/created/config.toml" none 2>/dev/null && echo loaded || echo refused)"
    else
        printf 'SKIP validation checks: no lessons binary at %s and no cargo to build it\n' "$lessons_binary"
    fi
}

# --test: checks the pure parts (argument validation, the registration commands) and the sync
# configuration in throwaway dirs. Touches nothing of the user's.
run_self_test() {
    local failures=0
    check_equal() {
        local check_name="$1" expected_text="$2" actual_text="$3"
        if [[ "$expected_text" == "$actual_text" ]]; then
            printf 'PASS %s\n' "$check_name"
        else
            printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$check_name" "$expected_text" "$actual_text"
            failures=$((failures + 1))
        fi
    }
    check_equal "domains split in order" "work shared" "$(validated_list domain work,shared "$KNOWN_DOMAINS" | tr '\n' ' ' | sed 's/ $//')"
    check_equal "unknown domain refused" "refused" "$(validated_list domain work,home "$KNOWN_DOMAINS" >/dev/null 2>&1 && echo accepted || echo refused)"
    check_equal "unknown agent refused" "refused" "$(validated_list agent cursor "$KNOWN_AGENTS" >/dev/null 2>&1 && echo accepted || echo refused)"
    check_equal "empty agent list is allowed" "" "$(validated_list agent "" "$KNOWN_AGENTS")"
    check_equal "opencode registers globally" "opencode mcp add --global lessons -- /bin/lessons mcp" \
        "$(agent_register_command opencode /bin/lessons | tr '\n' ' ' | sed 's/ $//')"
    check_equal "claude registers for the user" "claude mcp add --scope user lessons -- /bin/lessons mcp" \
        "$(agent_register_command claude /bin/lessons | tr '\n' ' ' | sed 's/ $//')"
    check_equal "--test logs into a temp directory, not the user's state directory" "yes" \
        "$([[ "$LOG_FILE" == "${test_state_dir:-unset}"/* ]] && echo yes || echo no)"
    check_equal "platform: Linux and macOS are unix" "unix unix" \
        "$(platform_kind Linux 6.1.0-18-amd64 '') $(platform_kind Darwin 25.1.0 '')"
    check_equal "platform: WSL2 by its kernel or a custom kernel in a WSL distro; a Microsoft kernel without WSL2 is WSL1" "wsl2 wsl2 wsl1 wsl1" \
        "$(platform_kind Linux 5.15.153.1-microsoft-standard-WSL2 '') $(platform_kind Linux 6.6.0-custom Debian) $(platform_kind Linux 4.4.0-19041-Microsoft Debian) $(platform_kind Linux 4.4.0-19041-Microsoft '')"
    check_equal "platform: a distro name that mentions Microsoft or WSL2 does not change the verdict" "wsl2 wsl2 unix" \
        "$(platform_kind Linux 6.6.0-custom Microsoft-Debian) $(platform_kind Linux 6.6.0-custom WSL2-Ubuntu) $(platform_kind Linux 6.1.0 '')"
    check_equal "platform: a custom WSL2 kernel that says microsoft but not WSL2 is still WSL2" "wsl2 wsl2" \
        "$(platform_kind Linux 6.6.0-microsoft-custom Debian) $(platform_kind Linux 6.6.0-microsoft-custom '')"
    check_equal "platform: Git Bash, MSYS and Cygwin are native Windows" "windows windows windows" \
        "$(platform_kind MINGW64_NT-10.0-22631 3.5.4 '') $(platform_kind MSYS_NT-10.0 3.5.4 '') $(platform_kind CYGWIN_NT-10.0 3.5.4 '')"
    check_equal "platform: Windows and WSL1 are refused with a pointer to WSL2, WSL2 and Unix pass" "refused refused ok ok" \
        "$(check_platform MINGW64_NT '' '' /x >/dev/null 2>&1 && echo ok || echo refused) $(check_platform Linux 4.4.0-Microsoft Debian /x >/dev/null 2>&1 && echo ok || echo refused) $(check_platform Linux 5.15-microsoft-standard-WSL2 Debian /home/u/.lessons >/dev/null 2>&1 && echo ok || echo refused) $(check_platform Darwin 25.1.0 '' /Users/u/.lessons >/dev/null 2>&1 && echo ok || echo refused)"
    check_equal "platform: a WSL2 LESSONS_HOME on the Windows drive is warned about, also the drive root itself" "1 1 0" \
        "$(check_platform Linux 5.15-microsoft-standard-WSL2 Debian /mnt/c/Users/u/.lessons 2>&1 | grep -c 'Windows drive') $(check_platform Linux 5.15-microsoft-standard-WSL2 Debian /mnt/c 2>&1 | grep -c 'Windows drive') $(check_platform Linux 5.15-microsoft-standard-WSL2 Debian /home/u/.lessons 2>&1 | grep -c 'Windows drive')"
    run_skill_self_test
    run_bundle_self_test
    run_mcp_note_self_test
    run_sync_self_test
    if [[ "$failures" -eq 0 ]]; then
        printf 'setup self-test: all checks passed\n'
    else
        printf 'setup self-test: %s check(s) failed\n' "$failures"
        exit "$EXIT_FAILURE"
    fi
}

main() {
    local domains_csv="" agents_csv="" flag_remote="" flag_key="" flag_mode="" flag_minutes="" skip_sync=false skip_skills=false debug=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --domains)
                domains_csv="${2:-}"
                shift 2 || usage
                ;;
            --agents)
                agents_csv="${2:-}"
                shift 2 || usage
                ;;
            --remote)
                flag_remote="${2:-}"
                shift 2 || usage
                ;;
            --ssh-key)
                flag_key="${2:-}"
                shift 2 || usage
                ;;
            --update)
                flag_mode="${2:-}"
                shift 2 || usage
                ;;
            --pull-every-minutes)
                flag_minutes="${2:-}"
                shift 2 || usage
                ;;
            --no-sync)
                skip_sync=true
                shift
                ;;
            --no-skills)
                skip_skills=true
                shift
                ;;
            --mcp)
                register_mcp=true
                shift
                ;;
            --dry-run)
                dry_run=true
                shift
                ;;
            --debug)
                debug=true
                shift
                ;;
            --test)
                run_self_test
                return 0
                ;;
            -h | --help) usage ;;
            *)
                printf 'setup: unknown option %s\n' "$1" >&2
                usage
                ;;
        esac
    done
    [[ -n "$domains_csv" ]] || usage
    run_setup "$domains_csv" "$agents_csv" "$flag_remote" "$flag_key" "$flag_mode" "$flag_minutes" "$skip_sync" "$skip_skills" "$debug"
}

main "$@"
