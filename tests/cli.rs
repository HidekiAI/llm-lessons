//! End-to-end tests: run the real `lessons` binary against a throwaway LESSONS_HOME.

use std::io::{ErrorKind, Write};
use std::path::Path;
use std::process::{Command, Output, Stdio};

/// A `lessons` command isolated from the developer's own data, log setting and editor.
fn lessons_command(lessons_home: &Path) -> Command {
    let mut mut_command = Command::new(env!("CARGO_BIN_EXE_lessons"));
    mut_command
        .env("LESSONS_HOME", lessons_home)
        .env_remove("LESSONS_LOG")
        .env_remove("VISUAL")
        .env_remove("EDITOR");
    mut_command
}

fn run_lessons(lessons_home: &Path, args: &[&str]) -> Output {
    lessons_command(lessons_home)
        .args(args)
        .output()
        .expect("run lessons")
}

fn run_lessons_with_stdin(lessons_home: &Path, args: &[&str], stdin_text: &str) -> Output {
    let mut mut_child = lessons_command(lessons_home)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn lessons");
    // A command that exits without reading its stdin (a mistyped hook command) closes the pipe: a broken-pipe error is
    // the command's answer, not a test failure, and it only shows up when the child wins the race.
    let write_result = mut_child
        .stdin
        .take()
        .expect("stdin")
        .write_all(stdin_text.as_bytes());
    assert!(
        write_result.is_ok()
            || write_result
                .as_ref()
                .is_err_and(|write_error| write_error.kind() == ErrorKind::BrokenPipe),
        "write stdin: {write_result:?}"
    );
    mut_child.wait_with_output().expect("wait for lessons")
}

fn stdout_of(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}

fn stderr_of(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

/// Runs a command that must succeed and returns its stdout.
fn expect_success(output: Output) -> String {
    assert!(
        output.status.success(),
        "command failed: {}",
        stderr_of(&output)
    );
    stdout_of(&output)
}

fn init_all(lessons_home: &Path) {
    expect_success(run_lessons(lessons_home, &["init"]));
}

/// One DB file per domain; `lessons init` with no flag creates all of them.
const DOMAIN_FILE_NAMES: &[&str] = &["work.db", "personal.db", "shared.db"];

/// A ULID is 26 Crockford base32 characters.
const ULID_TEXT_CHARS: usize = 26;

/// A made-up lesson, used as the round-trip fixture.
const FIRST_LESSON_ARGS: [&str; 16] = [
    "add",
    "--to",
    "shared",
    "--title",
    "CI build cannot pull from the private registry",
    "--problem",
    "pull_image: not_found_or_no_access for example-org/widget-api",
    "--root-cause",
    "The CI runner's registry token had expired; a local docker login does not apply to CI runners",
    "--resolution",
    "Rotated the registry token and stored it as a CI secret",
    "--failed",
    "Retrying the pull; re-running docker login locally; clearing the build cache",
    "--tags",
    "docker registry ssh",
    "--verbose",
];

#[test]
fn init_creates_all_three_files_and_is_safe_to_repeat() {
    let temp_dir = tempfile::tempdir().unwrap();
    let first_run: String = expect_success(run_lessons(temp_dir.path(), &["init"]));
    assert_eq!(
        first_run.matches("created").count(),
        DOMAIN_FILE_NAMES.len(),
        "{first_run}"
    );
    DOMAIN_FILE_NAMES.iter().for_each(|file_name| {
        assert!(
            temp_dir.path().join(file_name).exists(),
            "{file_name} missing"
        )
    });
    let second_run: String = expect_success(run_lessons(temp_dir.path(), &["init"]));
    assert_eq!(
        second_run.matches("ready").count(),
        DOMAIN_FILE_NAMES.len(),
        "{second_run}"
    );
}

#[test]
fn init_with_one_domain_creates_only_that_file() {
    let temp_dir = tempfile::tempdir().unwrap();
    expect_success(run_lessons(temp_dir.path(), &["init", "--domain", "work"]));
    assert!(temp_dir.path().join("work.db").exists());
    assert!(!temp_dir.path().join("personal.db").exists());
    assert!(!temp_dir.path().join("shared.db").exists());
}

#[test]
fn add_without_to_is_refused() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let output: Output = run_lessons(temp_dir.path(), &["add", "--title", "t", "--problem", "p"]);
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("--to"),
        "{}",
        stderr_of(&output)
    );
}

#[test]
fn add_to_a_missing_file_points_at_init_and_creates_nothing() {
    let temp_dir = tempfile::tempdir().unwrap();
    let output: Output = run_lessons(
        temp_dir.path(),
        &["add", "--to", "work", "--title", "t", "--problem", "p"],
    );
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("lessons init --domain work"),
        "{}",
        stderr_of(&output)
    );
    assert!(!temp_dir.path().join("work.db").exists());
}

#[test]
fn add_without_title_or_problem_is_refused() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let output: Output = run_lessons(
        temp_dir.path(),
        &["add", "--to", "shared", "--title", "only a title"],
    );
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("--problem"),
        "{}",
        stderr_of(&output)
    );
}

#[test]
fn add_with_flags_then_show_as_text_and_json() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let add_output: Output = run_lessons(temp_dir.path(), &FIRST_LESSON_ARGS);
    assert!(
        stderr_of(&add_output).contains("insert "),
        "--verbose should journal the insert"
    );
    let lesson_id: String = expect_success(add_output).trim().to_string();
    assert_eq!(
        lesson_id.len(),
        ULID_TEXT_CHARS,
        "not a ULID: {lesson_id:?}"
    );

    let shown_text: String = expect_success(run_lessons(temp_dir.path(), &["show", &lesson_id]));
    assert!(
        shown_text.starts_with(&format!("{lesson_id} [shared] CI build cannot")),
        "{shown_text}"
    );
    assert!(
        shown_text.contains("not_found_or_no_access"),
        "{shown_text}"
    );

    let shown_json: String = expect_success(run_lessons(
        temp_dir.path(),
        &["show", &lesson_id, "--format", "json"],
    ));
    let lesson_json: serde_json::Value = serde_json::from_str(&shown_json).expect("valid JSON");
    assert_eq!(lesson_json["domain"], "shared");
    assert_eq!(lesson_json["id"], lesson_id.as_str());
    assert_eq!(lesson_json["tags"], "docker registry ssh");
    assert_eq!(
        lesson_json["failed_tries"],
        "Retrying the pull; re-running docker login locally; clearing the build cache"
    );
    assert_eq!(lesson_json["context"], serde_json::Value::Null);
    assert_eq!(lesson_json["hits"], 0);
}

#[test]
fn add_json_from_stdin_then_show() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_json: &str =
        r#"{"title":"from an LLM","problem":"ld: library not found","tags":"linker"}"#;
    let lesson_id: String = expect_success(run_lessons_with_stdin(
        temp_dir.path(),
        &["add", "--to", "work", "--json", "-"],
        lesson_json,
    ))
    .trim()
    .to_string();
    let shown_text: String = expect_success(run_lessons(temp_dir.path(), &["show", &lesson_id]));
    assert!(shown_text.contains("[work] from an LLM"), "{shown_text}");
}

#[test]
fn add_json_with_an_unknown_key_is_refused() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let output: Output = run_lessons_with_stdin(
        temp_dir.path(),
        &["add", "--to", "work", "--json", "-"],
        r#"{"title":"t","problem":"p","rootcause":"typo"}"#,
    );
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("rootcause"),
        "{}",
        stderr_of(&output)
    );
}

#[test]
fn add_json_cannot_be_combined_with_field_flags() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let output: Output = run_lessons_with_stdin(
        temp_dir.path(),
        &["add", "--to", "work", "--json", "-", "--title", "t"],
        "{}",
    );
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("cannot be used with"),
        "{}",
        stderr_of(&output)
    );
}

#[test]
fn show_of_an_unknown_id_fails_and_names_the_files_searched() {
    let temp_dir = tempfile::tempdir().unwrap();
    expect_success(run_lessons(
        temp_dir.path(),
        &["init", "--domain", "shared"],
    ));
    let output: Output = run_lessons(temp_dir.path(), &["show", "01NOSUCHID"]);
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("no lesson with id 01NOSUCHID in shared"),
        "{}",
        stderr_of(&output)
    );
}

/// Adds a minimal lesson and returns its id.
fn add_lesson(lessons_home: &Path, domain: &str, title: &str, tags: &str) -> String {
    expect_success(run_lessons(
        lessons_home,
        &[
            "add",
            "--to",
            domain,
            "--title",
            title,
            "--problem",
            "p",
            "--tags",
            tags,
        ],
    ))
    .trim()
    .to_string()
}

#[test]
fn update_replaces_and_clears_fields_in_whichever_file_holds_the_lesson() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_id: String = add_lesson(temp_dir.path(), "work", "old title", "rust");
    let update_output: String = expect_success(run_lessons(
        temp_dir.path(),
        &["update", &lesson_id, "--title", "new title", "--tags", ""],
    ));
    assert!(update_output.contains("[work]"), "{update_output}");
    let lesson_json: serde_json::Value = serde_json::from_str(&expect_success(run_lessons(
        temp_dir.path(),
        &["show", &lesson_id, "--format", "json"],
    )))
    .unwrap();
    assert_eq!(lesson_json["title"], "new title");
    assert_eq!(lesson_json["tags"], serde_json::Value::Null);
    assert_eq!(lesson_json["problem"], "p");
}

#[test]
fn update_without_fields_or_of_an_unknown_id_fails() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_id: String = add_lesson(temp_dir.path(), "shared", "t", "x");
    assert!(
        !run_lessons(temp_dir.path(), &["update", &lesson_id])
            .status
            .success()
    );
    let unknown_output: Output =
        run_lessons(temp_dir.path(), &["update", "01NOSUCHID", "--title", "t"]);
    assert!(
        stderr_of(&unknown_output).contains("no lesson with id 01NOSUCHID"),
        "{}",
        stderr_of(&unknown_output)
    );
}

#[test]
fn hit_counts_up() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_id: String = add_lesson(temp_dir.path(), "personal", "t", "x");
    expect_success(run_lessons(temp_dir.path(), &["hit", &lesson_id]));
    let second_hit: String = expect_success(run_lessons(temp_dir.path(), &["hit", &lesson_id]));
    assert!(second_hit.contains("[personal]: 2 hits"), "{second_hit}");
}

#[test]
fn bypassed_and_its_remind_alias_count_up_and_show_the_count() {
    const BYPASSED_AFTER_TWO_BUMPS: i64 = 2;
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_id: String = add_lesson(temp_dir.path(), "work", "t", "x");
    expect_success(run_lessons(temp_dir.path(), &["bypassed", &lesson_id]));
    let second_bump: String = expect_success(run_lessons(temp_dir.path(), &["remind", &lesson_id]));
    assert!(second_bump.contains("[work]: 2 bypassed"), "{second_bump}");

    let shown_text: String = expect_success(run_lessons(temp_dir.path(), &["show", &lesson_id]));
    assert!(shown_text.contains("0 hits, 2 bypassed"), "{shown_text}");
    let shown_json: String = expect_success(run_lessons(
        temp_dir.path(),
        &["show", &lesson_id, "--format", "json"],
    ));
    let lesson_json: serde_json::Value = serde_json::from_str(&shown_json).expect("valid JSON");
    assert_eq!(lesson_json["bypassed"], BYPASSED_AFTER_TWO_BUMPS);
}

#[test]
fn show_prints_the_last_bypassed_time_only_once_it_is_set() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_id: String = add_lesson(temp_dir.path(), "work", "t", "x");
    let fn_show_json = || -> serde_json::Value {
        let shown_json: String = expect_success(run_lessons(
            temp_dir.path(),
            &["show", &lesson_id, "--format", "json"],
        ));
        serde_json::from_str(&shown_json).expect("valid JSON")
    };
    let fn_show_text =
        || -> String { expect_success(run_lessons(temp_dir.path(), &["show", &lesson_id])) };

    assert!(!fn_show_text().contains("(last "), "never bumped");
    assert_eq!(fn_show_json()["last_bypassed_at"], serde_json::Value::Null);

    expect_success(run_lessons(temp_dir.path(), &["bypassed", &lesson_id]));
    let stamp_json: serde_json::Value = fn_show_json()["last_bypassed_at"].clone();
    let stamp: &str = stamp_json.as_str().expect("a time once bumped");
    let shown_text: String = fn_show_text();
    assert!(
        shown_text.contains(&format!("1 bypassed (last {stamp})")),
        "{shown_text}"
    );
}

#[test]
fn hit_and_bypassed_of_an_unknown_id_fail_with_the_same_message() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let fn_unknown_id_stderr = |subcommand: &str| -> String {
        let output: Output = run_lessons(temp_dir.path(), &[subcommand, "01NOSUCHID"]);
        assert!(!output.status.success(), "{subcommand} must fail");
        stderr_of(&output)
    };
    let hit_stderr: String = fn_unknown_id_stderr("hit");
    assert!(
        hit_stderr.contains("no lesson with id 01NOSUCHID"),
        "{hit_stderr}"
    );
    assert_eq!(fn_unknown_id_stderr("bypassed"), hit_stderr);
}

#[test]
fn retire_checks_the_replacement_exists_and_is_not_itself() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let old_id: String = add_lesson(temp_dir.path(), "work", "old", "x");
    let new_id: String = add_lesson(temp_dir.path(), "shared", "new", "x");

    let typo_output: Output =
        run_lessons(temp_dir.path(), &["retire", &old_id, "--by", "01NOSUCHID"]);
    assert!(
        stderr_of(&typo_output).contains("the replacement"),
        "{}",
        stderr_of(&typo_output)
    );
    let self_output: Output = run_lessons(temp_dir.path(), &["retire", &old_id, "--by", &old_id]);
    assert!(
        stderr_of(&self_output).contains("cannot replace itself"),
        "{}",
        stderr_of(&self_output)
    );

    // The replacement lives in another file: retire must still accept it.
    expect_success(run_lessons(
        temp_dir.path(),
        &["retire", &old_id, "--by", &new_id],
    ));
    let shown_text: String = expect_success(run_lessons(temp_dir.path(), &["show", &old_id]));
    assert!(
        shown_text.contains(&format!("superseded by {new_id}")),
        "{shown_text}"
    );
    let listed: String = expect_success(run_lessons(temp_dir.path(), &["list"]));
    assert!(
        listed.contains(&format!("{old_id} [work] old (retired)")),
        "{listed}"
    );
}

#[test]
fn list_merges_files_newest_first_and_filters_by_domain_and_tag() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let first_id: String = add_lesson(temp_dir.path(), "work", "first", "ssh");
    let second_id: String = add_lesson(temp_dir.path(), "shared", "second", "rust");
    let third_id: String = add_lesson(temp_dir.path(), "personal", "third", "ssh");

    let fn_listed_ids = |args: &[&str]| -> Vec<String> {
        expect_success(run_lessons(temp_dir.path(), args))
            .lines()
            .map(|line| line.split(' ').next().unwrap_or("").to_string())
            .collect()
    };
    // ULIDs created in the same second still sort by creation, so newest-first is deterministic.
    assert_eq!(
        fn_listed_ids(&["list"]),
        vec![third_id.clone(), second_id.clone(), first_id.clone()]
    );
    assert_eq!(
        fn_listed_ids(&["list", "--limit", "2"]),
        vec![third_id.clone(), second_id.clone()]
    );
    assert_eq!(
        fn_listed_ids(&["list", "--in", "work,shared"]),
        vec![second_id, first_id.clone()]
    );
    assert_eq!(
        fn_listed_ids(&["list", "--tag", "ssh"]),
        vec![third_id, first_id]
    );

    let bad_domain: Output = run_lessons(temp_dir.path(), &["list", "--in", "work,home"]);
    assert!(
        stderr_of(&bad_domain).contains("unknown domain `home`"),
        "{}",
        stderr_of(&bad_domain)
    );
}

/// Lessons in work and shared only, as on a work laptop; personal.db is absent.
fn work_laptop_home() -> (tempfile::TempDir, String, String) {
    let temp_dir = tempfile::tempdir().unwrap();
    expect_success(run_lessons(temp_dir.path(), &["init", "--domain", "work"]));
    expect_success(run_lessons(
        temp_dir.path(),
        &["init", "--domain", "shared"],
    ));
    let shared_id: String = expect_success(run_lessons(temp_dir.path(), &FIRST_LESSON_ARGS))
        .trim()
        .to_string();
    let work_id: String = add_lesson(
        temp_dir.path(),
        "work",
        "ssh agent refuses deploy key",
        "ssh",
    );
    (temp_dir, shared_id, work_id)
}

fn search_ids(lessons_home: &Path, args: &[&str]) -> Vec<String> {
    let search_json: String = expect_success(run_lessons(lessons_home, args));
    let hits: Vec<serde_json::Value> = serde_json::from_str(&search_json).expect("search JSON");
    hits.iter()
        .map(|hit| hit["id"].as_str().unwrap_or("").to_string())
        .collect()
}

#[test]
fn search_finds_the_first_lesson_by_its_exact_error_code() {
    let (temp_dir, shared_id, _work_id) = work_laptop_home();
    let search_text: String = expect_success(run_lessons(
        temp_dir.path(),
        &["search", "not_found_or_no_access"],
    ));
    assert!(
        search_text.starts_with(&format!("{shared_id} [shared] CI build cannot")),
        "{search_text}"
    );
    assert!(search_text.contains("fix"), "{search_text}");
}

#[test]
fn search_spans_files_skips_the_missing_one_and_honours_in() {
    let (temp_dir, shared_id, work_id) = work_laptop_home();
    let both_ids: Vec<String> = search_ids(temp_dir.path(), &["search", "ssh", "--format", "json"]);
    let mut mut_found_ids: Vec<String> = both_ids;
    mut_found_ids.sort();
    let mut mut_expected_ids: Vec<String> = vec![shared_id, work_id.clone()];
    mut_expected_ids.sort();
    assert_eq!(
        mut_found_ids, mut_expected_ids,
        "one hit from each file, nothing else"
    );
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &["search", "ssh", "--in", "work", "--format", "json"]
        ),
        vec![work_id]
    );
    assert!(
        !temp_dir.path().join("personal.db").exists(),
        "search must not create the missing file"
    );
}

#[test]
fn search_json_carries_domain_and_score() {
    let (temp_dir, _shared_id, _work_id) = work_laptop_home();
    let search_json: String = expect_success(run_lessons(
        temp_dir.path(),
        &["search", "ssh", "--in", "work", "--format", "json"],
    ));
    let hits: Vec<serde_json::Value> = serde_json::from_str(&search_json).unwrap();
    assert_eq!(hits[0]["domain"], "work");
    assert!(hits[0]["score"].is_f64(), "{search_json}");
}

#[test]
fn search_uses_default_search_from_config() {
    let (temp_dir, _shared_id, work_id) = work_laptop_home();
    std::fs::write(
        temp_dir.path().join("config.toml"),
        "default_search = [\"work\"]\n",
    )
    .unwrap();
    assert_eq!(
        search_ids(temp_dir.path(), &["search", "ssh", "--format", "json"]),
        vec![work_id]
    );
}

#[test]
fn search_hides_a_retired_lesson() {
    let (temp_dir, shared_id, work_id) = work_laptop_home();
    expect_success(run_lessons(
        temp_dir.path(),
        &["retire", &shared_id, "--by", &work_id],
    ));
    assert_eq!(
        search_ids(temp_dir.path(), &["search", "ssh", "--format", "json"]),
        vec![work_id]
    );
}

#[test]
fn search_survives_hostile_text_and_prints_nothing_when_nothing_is_searchable() {
    let (temp_dir, _shared_id, _work_id) = work_laptop_home();
    [
        "say \"hi",
        "NOT ssh",
        "-flag (foo",
        "title:ssh*",
        "^ssh AND",
    ]
    .iter()
    .for_each(|hostile_text| {
        expect_success(run_lessons(temp_dir.path(), &["search", hostile_text]));
    });
    assert_eq!(
        expect_success(run_lessons(temp_dir.path(), &["search", "the a of"])),
        ""
    );
    assert_eq!(
        expect_success(run_lessons(
            temp_dir.path(),
            &["search", "!!!", "--format", "json"]
        ))
        .trim(),
        "[]"
    );
}

#[test]
fn search_raw_passes_fts5_syntax_and_reports_a_bad_expression() {
    let (temp_dir, _shared_id, work_id) = work_laptop_home();
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &["search", "ssh NOT docker", "--raw", "--format", "json"]
        ),
        vec![work_id]
    );
    let bad_output: Output = run_lessons(temp_dir.path(), &["search", "say \"hi", "--raw"]);
    assert!(!bad_output.status.success());
    assert!(
        stderr_of(&bad_output).contains("invalid FTS5 query from --raw"),
        "{}",
        stderr_of(&bad_output)
    );
}

/// The words every reminder-ranking fixture lesson shares with the query.
const REMINDER_QUERY: &str = "registry token rotation expired";

/// Adds a shared lesson with the given title and problem and returns its id.
fn add_titled(lessons_home: &Path, title: &str, problem: &str) -> String {
    expect_success(run_lessons(
        lessons_home,
        &[
            "add",
            "--to",
            "shared",
            "--title",
            title,
            "--problem",
            problem,
        ],
    ))
    .trim()
    .to_string()
}

/// A home where the best text match is never reminded and the worst text match was reminded once.
/// Returns `(best_id, reminded_id)`; unrelated lessons keep the query words out of most lessons.
fn home_with_a_reminded_weak_match() -> (tempfile::TempDir, String, String) {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let best_id: String = add_titled(temp_dir.path(), REMINDER_QUERY, "strong match");
    let reminded_id: String = add_titled(
        temp_dir.path(),
        "the reminded lesson",
        &format!("long problem text in which the {REMINDER_QUERY} at last"),
    );
    ["printer jam", "paper stuck", "toner low"]
        .iter()
        .for_each(|title| {
            add_titled(temp_dir.path(), title, "unrelated");
        });
    expect_success(run_lessons(temp_dir.path(), &["bypassed", &reminded_id]));
    (temp_dir, best_id, reminded_id)
}

#[test]
fn search_without_by_reminders_keeps_text_score_order() {
    let (temp_dir, best_id, reminded_id) = home_with_a_reminded_weak_match();
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &["search", REMINDER_QUERY, "--format", "json"]
        ),
        vec![best_id.clone(), reminded_id]
    );
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &["search", REMINDER_QUERY, "--limit", "1", "--format", "json"]
        ),
        vec![best_id],
        "the reminded lesson stays below the limit"
    );
}

#[test]
fn search_by_reminders_prints_the_reminded_lesson_first_in_json_and_text() {
    let (temp_dir, _best_id, reminded_id) = home_with_a_reminded_weak_match();
    let reminder_args: &[&str] = &["search", REMINDER_QUERY, "--by-reminders", "--limit", "1"];
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &[reminder_args, &["--format", "json"]].concat()
        ),
        vec![reminded_id.clone()]
    );
    let search_text: String = expect_success(run_lessons(temp_dir.path(), reminder_args));
    assert!(search_text.starts_with(&reminded_id), "{search_text}");
    assert!(
        search_ids(
            temp_dir.path(),
            &[
                "search",
                REMINDER_QUERY,
                "--by-reminders",
                "--limit",
                "0",
                "--format",
                "json"
            ]
        )
        .is_empty(),
        "limit 0 prints nothing"
    );
}

#[test]
fn search_by_reminders_with_raw_skips_the_relevance_filter() {
    // A prefix query: its one plain term ("rotat") is no whole word of any lesson, so a filter would drop both.
    let (temp_dir, best_id, reminded_id) = home_with_a_reminded_weak_match();
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &[
                "search",
                "rotat*",
                "--raw",
                "--by-reminders",
                "--format",
                "json"
            ]
        ),
        vec![reminded_id, best_id]
    );
}

#[test]
fn search_by_reminders_twice_returns_the_same_score_order_on_a_full_tie() {
    // Equal reminder counts (none) and stamps (none); added worst match first, so ids run against score order.
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let worst_id: String = add_titled(
        temp_dir.path(),
        "weakest",
        &format!("long problem text in which the {REMINDER_QUERY} at last"),
    );
    let middle_id: String = add_titled(temp_dir.path(), "middle", &format!("the {REMINDER_QUERY}"));
    let best_id: String = add_titled(temp_dir.path(), REMINDER_QUERY, "strong match");
    ["printer jam", "paper stuck", "toner low"]
        .iter()
        .for_each(|title| {
            add_titled(temp_dir.path(), title, "unrelated");
        });
    let fn_by_reminders_ids = || {
        search_ids(
            temp_dir.path(),
            &[
                "search",
                REMINDER_QUERY,
                "--by-reminders",
                "--format",
                "json",
            ],
        )
    };
    let first_run: Vec<String> = fn_by_reminders_ids();
    assert_eq!(first_run, vec![best_id, middle_id, worst_id]);
    assert_eq!(fn_by_reminders_ids(), first_run);
}

#[test]
fn move_carries_a_lesson_to_another_file_and_search_follows_it() {
    let (temp_dir, _shared_id, work_id) = work_laptop_home();
    let move_output: String = expect_success(run_lessons(
        temp_dir.path(),
        &["move", &work_id, "--to", "shared"],
    ));
    assert_eq!(
        move_output.trim(),
        format!("moved {work_id} [work] -> [shared]")
    );
    let shown_text: String = expect_success(run_lessons(temp_dir.path(), &["show", &work_id]));
    assert!(
        shown_text.contains("[shared] ssh agent refuses deploy key"),
        "{shown_text}"
    );
    assert!(
        search_ids(
            temp_dir.path(),
            &["search", "agent", "--in", "work", "--format", "json"]
        )
        .is_empty()
    );
    assert_eq!(
        search_ids(
            temp_dir.path(),
            &["search", "agent", "--in", "shared", "--format", "json"]
        ),
        vec![work_id]
    );
}

#[test]
fn move_refuses_the_same_file_a_missing_target_and_an_unknown_id() {
    let (temp_dir, shared_id, _work_id) = work_laptop_home();
    let same_file: Output = run_lessons(temp_dir.path(), &["move", &shared_id, "--to", "shared"]);
    assert!(
        stderr_of(&same_file).contains("is already in shared"),
        "{}",
        stderr_of(&same_file)
    );
    let missing_target: Output =
        run_lessons(temp_dir.path(), &["move", &shared_id, "--to", "personal"]);
    assert!(
        stderr_of(&missing_target).contains("lessons init --domain personal"),
        "{}",
        stderr_of(&missing_target)
    );
    assert!(!temp_dir.path().join("personal.db").exists());
    let unknown_id: Output = run_lessons(temp_dir.path(), &["move", "01NOSUCHID", "--to", "work"]);
    assert!(
        stderr_of(&unknown_id).contains("no lesson with id 01NOSUCHID"),
        "{}",
        stderr_of(&unknown_id)
    );
}

/// Every hook run must exit 0, whatever happens: exit 2 would block the user's prompt.
fn expect_hook_exit_zero(output: &Output) {
    assert_eq!(
        output.status.code(),
        Some(0),
        "hook exited non-zero; stderr: {}",
        stderr_of(output)
    );
}

#[test]
fn hook_prints_lessons_for_a_matching_prompt() {
    let (temp_dir, shared_id, _work_id) = work_laptop_home();
    let hook_json: &str = r#"{"session_id":"s1","hook_event_name":"UserPromptSubmit","cwd":"/src/x","prompt":"pull fails: not_found_or_no_access"}"#;
    let output: Output =
        run_lessons_with_stdin(temp_dir.path(), &["hook", "user-prompt-submit"], hook_json);
    expect_hook_exit_zero(&output);
    let hook_text: String = stdout_of(&output);
    assert!(
        hook_text.starts_with("Relevant past lessons (from lessons db):\n"),
        "{hook_text}"
    );
    assert!(
        hook_text.contains(&format!("(id {shared_id})")),
        "{hook_text}"
    );
}

#[test]
fn hook_prints_nothing_and_exits_zero_without_a_match_or_without_any_db() {
    let (temp_dir, _shared_id, _work_id) = work_laptop_home();
    let no_match: Output = run_lessons_with_stdin(
        temp_dir.path(),
        &["hook", "user-prompt-submit"],
        r#"{"prompt":"bake a cake"}"#,
    );
    expect_hook_exit_zero(&no_match);
    assert_eq!(stdout_of(&no_match), "");

    let empty_home = tempfile::tempdir().unwrap();
    let no_db: Output = run_lessons_with_stdin(
        empty_home.path(),
        &["hook", "user-prompt-submit"],
        r#"{"prompt":"registry"}"#,
    );
    expect_hook_exit_zero(&no_db);
    assert_eq!(stdout_of(&no_db), "");
}

#[test]
fn hook_exits_zero_on_bad_stdin_and_says_why_on_stderr() {
    let temp_dir = tempfile::tempdir().unwrap();
    let output: Output =
        run_lessons_with_stdin(temp_dir.path(), &["hook", "user-prompt-submit"], "not json");
    expect_hook_exit_zero(&output);
    assert_eq!(stdout_of(&output), "");
    assert!(
        stderr_of(&output).contains("cannot parse the hook JSON"),
        "{}",
        stderr_of(&output)
    );
}

#[test]
fn a_mistyped_hook_command_still_exits_zero() {
    let temp_dir = tempfile::tempdir().unwrap();
    let output: Output =
        run_lessons_with_stdin(temp_dir.path(), &["hook", "user-prompt-sumbit"], "{}");
    expect_hook_exit_zero(&output);
    assert!(
        stderr_of(&output).contains("lessons hook:"),
        "{}",
        stderr_of(&output)
    );
    // A global flag before the subcommand must not hide that this is a hook call.
    let flag_first: Output = run_lessons_with_stdin(
        temp_dir.path(),
        &["--verbose", "hook", "user-prompt-sumbit"],
        "{}",
    );
    expect_hook_exit_zero(&flag_first);
    // Outside `hook`, a usage error still fails loudly.
    assert!(
        !run_lessons(temp_dir.path(), &["serach", "x"])
            .status
            .success()
    );
}

#[test]
fn hook_never_reads_personal_even_when_the_file_exists() {
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    add_lesson(
        temp_dir.path(),
        "personal",
        "private registry note",
        "registry",
    );
    let output: Output = run_lessons_with_stdin(
        temp_dir.path(),
        &["hook", "user-prompt-submit"],
        r#"{"prompt":"registry"}"#,
    );
    expect_hook_exit_zero(&output);
    assert_eq!(stdout_of(&output), "");
}

#[test]
fn each_command_shows_its_own_help_line() {
    let temp_dir = tempfile::tempdir().unwrap();
    let help_text: String = expect_success(run_lessons(temp_dir.path(), &["--help"]));
    // clap aligns the columns, so compare each line with its spacing collapsed.
    let fn_help_line_of = |command_name: &str| -> String {
        help_text
            .lines()
            .map(|line| line.split_whitespace().collect::<Vec<&str>>().join(" "))
            .find(|line| line.starts_with(&format!("{command_name} ")))
            .unwrap_or_default()
    };
    assert!(
        fn_help_line_of("move").starts_with("move Move a lesson to another DB file"),
        "{help_text}"
    );
    assert!(
        fn_help_line_of("retire").starts_with("retire Hide a lesson from search"),
        "{help_text}"
    );
}

#[test]
fn mcp_server_speaks_json_rpc_lines_over_stdio_and_exits_when_stdin_closes() {
    let (temp_dir, shared_id, _work_id) = work_laptop_home();
    let client_messages: String = [
        r#"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}"#,
        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        r#"{"jsonrpc":"2.0","id":"list","method":"tools/list"}"#,
        r#"{"jsonrpc":"2.0","id":"search","method":"tools/call","params":{"name":"search_lessons","arguments":{"query":"not_found_or_no_access"}}}"#,
    ]
    .join("\n");
    let output: Output = run_lessons_with_stdin(temp_dir.path(), &["mcp"], &client_messages);
    assert!(output.status.success(), "stderr: {}", stderr_of(&output));
    // stdout must hold only MCP messages: one JSON object per line, one per request (not per notification).
    let replies: Vec<serde_json::Value> = stdout_of(&output)
        .lines()
        .map(|reply_line| {
            serde_json::from_str(reply_line).expect("stdout line is not a JSON message")
        })
        .collect();
    let reply_ids: Vec<&str> = replies
        .iter()
        .filter_map(|reply| reply["id"].as_str())
        .collect();
    assert_eq!(reply_ids, vec!["init", "list", "search"]);
    let search_reply: &serde_json::Value = replies
        .iter()
        .find(|reply| reply["id"] == "search")
        .expect("a reply to the search request");
    let search_text: &str = search_reply["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_default();
    assert!(search_text.contains(&shared_id), "{search_text}");
}

#[test]
fn field_values_may_start_with_a_hyphen() {
    // Pasted error text and command lines often start with `-`; clap must not read them as options.
    let temp_dir = tempfile::tempdir().unwrap();
    init_all(temp_dir.path());
    let lesson_id: String = expect_success(run_lessons(
        temp_dir.path(),
        &[
            "add",
            "--to",
            "shared",
            "--title",
            "-F /dev/null isolates ssh keys",
            "--problem",
            "--verbose was read as a flag",
            "--failed",
            "-o IdentityFile=none",
            "--root-cause",
            "-i adds to the config keys",
            "--context",
            "-repo",
            "--tags",
            "-ssh",
            "--env",
            "-OpenSSH_10",
        ],
    ))
    .trim()
    .to_string();
    expect_success(run_lessons(
        temp_dir.path(),
        &["update", &lesson_id, "--resolution", "-F /dev/null"],
    ));
    let lesson_json: serde_json::Value = serde_json::from_str(&expect_success(run_lessons(
        temp_dir.path(),
        &["show", &lesson_id, "--format", "json"],
    )))
    .unwrap();
    assert_eq!(lesson_json["title"], "-F /dev/null isolates ssh keys");
    assert_eq!(lesson_json["problem"], "--verbose was read as a flag");
    assert_eq!(lesson_json["failed_tries"], "-o IdentityFile=none");
    assert_eq!(lesson_json["resolution"], "-F /dev/null");
    assert_eq!(lesson_json["root_cause"], "-i adds to the config keys");
    assert_eq!(lesson_json["context"], "-repo");
    assert_eq!(lesson_json["tags"], "-ssh");
    assert_eq!(lesson_json["env_versions"], "-OpenSSH_10");
    // The documented cost: a flag-like word right after a field flag is that flag's value, not a flag.
    expect_success(run_lessons(
        temp_dir.path(),
        &["update", &lesson_id, "--failed", "--tags"],
    ));
    let literal_json: serde_json::Value = serde_json::from_str(&expect_success(run_lessons(
        temp_dir.path(),
        &["show", &lesson_id, "--format", "json"],
    )))
    .unwrap();
    assert_eq!(literal_json["failed_tries"], "--tags");
    assert_eq!(literal_json["tags"], "-ssh", "the tags were not touched");
}

#[cfg(unix)]
mod editor {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    // The binary's own constants are out of reach of an integration test, so they are named here.
    const EXECUTABLE_SCRIPT_MODE: u32 = 0o755; // rwx for the owner, r-x for group and others
    const OWNER_ONLY_FILE_MODE: u32 = 0o600; // rw for the owner, nothing for group or others
    const PERMISSION_BITS: u32 = 0o777; // mode() also carries the file type; keep only these

    /// Writes a fake editor: a shell script that overwrites the file it is given with `edited_toml`.
    fn fake_editor(script_dir: &Path, edited_toml: &str) -> std::path::PathBuf {
        let script_path = script_dir.join("fake-editor.sh");
        std::fs::write(
            &script_path,
            format!("#!/bin/sh\ncat > \"$1\" <<'EOF'\n{edited_toml}\nEOF\n"),
        )
        .unwrap();
        std::fs::set_permissions(
            &script_path,
            std::fs::Permissions::from_mode(EXECUTABLE_SCRIPT_MODE),
        )
        .unwrap();
        script_path
    }

    fn leftover_templates(temp_root: &Path) -> usize {
        std::fs::read_dir(temp_root)
            .unwrap()
            .filter(|dir_entry| {
                dir_entry
                    .as_ref()
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .starts_with("lessons-")
            })
            .count()
    }

    fn run_add_edit(lessons_home: &Path, temp_root: &Path, editor_path: &Path) -> Output {
        lessons_command(lessons_home)
            .env("EDITOR", editor_path)
            .env("TMPDIR", temp_root) // std::env::temp_dir() reads TMPDIR, so templates land where the test can see them
            .args(["add", "--to", "shared", "--edit"])
            .output()
            .expect("run lessons")
    }

    #[test]
    fn add_edit_stores_what_the_editor_wrote_and_removes_the_template() {
        let lessons_home = tempfile::tempdir().unwrap();
        let temp_root = tempfile::tempdir().unwrap();
        init_all(lessons_home.path());
        let editor_path = fake_editor(
            temp_root.path(),
            "title = \"from the editor\"\nproblem = \"typed in vi\"",
        );
        let lesson_id: String = expect_success(run_add_edit(
            lessons_home.path(),
            temp_root.path(),
            &editor_path,
        ))
        .trim()
        .to_string();
        let shown_text: String =
            expect_success(run_lessons(lessons_home.path(), &["show", &lesson_id]));
        assert!(
            shown_text.contains("[shared] from the editor"),
            "{shown_text}"
        );
        assert_eq!(leftover_templates(temp_root.path()), 0);
    }

    #[test]
    fn add_edit_keeps_the_template_when_the_lesson_is_refused() {
        let lessons_home = tempfile::tempdir().unwrap();
        let temp_root = tempfile::tempdir().unwrap();
        init_all(lessons_home.path());
        let editor_path = fake_editor(
            temp_root.path(),
            "title = \"no problem filled in\"\nproblem = \"\"",
        );
        let output: Output = run_add_edit(lessons_home.path(), temp_root.path(), &editor_path);
        assert!(!output.status.success());
        assert!(
            stderr_of(&output).contains("kept at"),
            "{}",
            stderr_of(&output)
        );
        assert_eq!(leftover_templates(temp_root.path()), 1);
        let template_mode: u32 = std::fs::read_dir(temp_root.path())
            .unwrap()
            .map(|dir_entry| dir_entry.unwrap())
            .find(|dir_entry| {
                dir_entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with("lessons-")
            })
            .map(|dir_entry| dir_entry.metadata().unwrap().permissions().mode() & PERMISSION_BITS)
            .expect("kept template");
        assert_eq!(
            template_mode, OWNER_ONLY_FILE_MODE,
            "the template may hold private text: owner only"
        );
    }
}
