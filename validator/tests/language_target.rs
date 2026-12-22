//! Language targets end to end: a selected language version resolves to a
//! tool version and a config value, plus validator rule 8, which guards the
//! data that makes the first part trustworthy.

mod common;

use std::fs;
use std::path::{Path, PathBuf};

use containers_common::tooldb::{Tool, ToolVersion, newest_compatible};
use containers_common::version::Version;
use db_validator::{catalog, rules};
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use tempfile::TempDir;

fn read<T: DeserializeOwned>(path: &Path) -> T {
    let text = fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

fn write(path: &Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, value.to_string()).unwrap();
}

/// What a consumer does with a selected language version: the tool version to
/// install, and the value for its config key.
fn resolve(root: &Path, tool: &str, language_version: &str) -> (Option<String>, String) {
    let index: Tool = read(&root.join(format!("tools/{tool}/index.json")));
    let target = index.language_target.expect("language_target");
    let language: Tool = read(&root.join(format!("tools/{}/index.json", target.tool)));
    let language_style = language.version_style.unwrap_or_default();
    let selected = Version::parse(language_version, language_style).unwrap();

    let versions: Vec<ToolVersion> = fs::read_dir(root.join(format!("tools/{tool}/versions")))
        .unwrap()
        .map(|entry| read(&entry.unwrap().path()))
        .collect();
    let picked = newest_compatible(
        &versions,
        index.version_style.unwrap_or_default(),
        &target.tool,
        &selected,
        language_style,
    )
    .unwrap();
    (
        picked.map(|v| v.version.clone()),
        target.config.render(&selected).unwrap(),
    )
}

/// The real ruby and rubocop entries, copied so a test can change them.
fn ruby_catalog() -> TempDir {
    let tmp = TempDir::new().unwrap();
    for tool in ["ruby", "rubocop"] {
        let from = common::repo_root().join("tools").join(tool);
        let index: Value = read(&from.join("index.json"));
        write(&tmp.path().join(format!("tools/{tool}/index.json")), &index);
        for entry in fs::read_dir(from.join("versions")).unwrap() {
            let mut doc: Value = read(&entry.unwrap().path());
            // The build dependencies are not copied, so rule 1 would flag them.
            doc["install_methods"] = json!([]);
            let version = doc["version"].as_str().unwrap().to_owned();
            write(&version_file(&tmp, tool, &version), &doc);
        }
    }
    tmp
}

fn version_file(tmp: &TempDir, tool: &str, version: &str) -> PathBuf {
    tmp.path()
        .join(format!("tools/{tool}/versions/{version}.json"))
}

fn set(path: &Path, pointer: &str, value: Value) {
    let mut doc: Value = read(path);
    *doc.pointer_mut(pointer).unwrap() = value;
    write(path, &doc);
}

fn diagnostics(root: &Path) -> Vec<String> {
    let cat = catalog::load(root).unwrap();
    rules::check_all(root, &cat, None)
        .unwrap()
        .iter()
        .map(ToString::to_string)
        .collect()
}

#[test]
fn catalog_resolves_ruby_4_0_to_rubocop_and_its_target() {
    let (version, target) = resolve(&common::repo_root(), "rubocop", "4.0.10");
    // The catalogued default is the newest, so a version bump updates both.
    let index: Tool = read(&common::repo_root().join("tools/rubocop/index.json"));
    assert!(version.is_some());
    assert_eq!(version, index.default_version);
    assert_eq!(target, "4.0");
}

#[test]
fn catalog_has_no_rubocop_for_a_ruby_below_every_requirement() {
    assert_eq!(resolve(&common::repo_root(), "rubocop", "1.9.3").0, None);
}

#[test]
fn an_older_ruby_resolves_to_the_last_rubocop_that_supports_it() {
    let tmp = ruby_catalog();
    // rubocop 1.50.2 is the last release whose gemspec admits Ruby 2.6.
    let newest = version_file(&tmp, "rubocop", "1.93.0");
    let mut doc: Value = read(&newest);
    doc["version"] = "1.50.2".into();
    doc["requires"][0]["version_constraint"] = ">=2.6.0".into();
    write(&version_file(&tmp, "rubocop", "1.50.2"), &doc);

    assert_eq!(
        resolve(tmp.path(), "rubocop", "2.6.10"),
        (Some("1.50.2".into()), "2.6".into())
    );
    assert_eq!(
        resolve(tmp.path(), "rubocop", "4.0.10"),
        (Some("1.93.0".into()), "4.0".into())
    );
}

#[test]
fn rule_8_accepts_the_catalogued_entries() {
    assert_eq!(diagnostics(ruby_catalog().path()), [""; 0]);
}

#[test]
fn rule_8_accepts_pinned_and_platform_narrowed_edges() {
    for edge in [
        json!({ "tool": "ruby", "version": "4.0.10" }),
        json!({ "tool": "ruby", "version_constraint": ">=2.7.0", "platforms": ["debian"] }),
    ] {
        let tmp = ruby_catalog();
        let file = version_file(&tmp, "rubocop", "1.93.0");
        set(&file, "/requires", json!([edge]));
        assert_eq!(diagnostics(tmp.path()), [""; 0], "{edge}");
    }
}

#[test]
fn rule_8_rejects_an_id_that_differs_from_its_directory() {
    let tmp = ruby_catalog();
    let index = tmp.path().join("tools/rubocop/index.json");
    set(&index, "/id", "rubocop2".into());
    assert_eq!(
        diagnostics(tmp.path()),
        ["tools/rubocop/index.json:/id: id `rubocop2` differs from its directory name"]
    );
}

/// A copied file that still names another tool is judged by its directory.
#[test]
fn rule_8_does_not_trust_the_tool_field() {
    let tmp = ruby_catalog();
    let file = version_file(&tmp, "rubocop", "1.93.0");
    set(&file, "/requires", json!([]));
    set(&file, "/tool", "ruby".into());
    let found = diagnostics(tmp.path());
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(
        found[0].contains("`rubocop` targets language `ruby`"),
        "{found:?}"
    );
}

#[test]
fn rule_8_rejects_a_version_without_a_usable_edge_on_the_language() {
    let ignored_edges = [
        json!([]),
        json!([{ "tool": "ruby" }]),
        json!([{ "tool": "ruby", "version_constraint": ">=2.7.0", "required": false }]),
        json!([{ "tool": "rubocop", "version_constraint": ">=1.0.0" }]),
    ];
    for requires in ignored_edges {
        let tmp = ruby_catalog();
        let file = version_file(&tmp, "rubocop", "1.93.0");
        set(&file, "/requires", requires.clone());
        let expected = "tools/rubocop/versions/1.93.0.json:/requires: `rubocop` targets \
                        language `ruby`, so this version needs a required `requires[]` edge \
                        on it with a `version` or `version_constraint`";
        assert_eq!(diagnostics(tmp.path()), [expected], "{requires}");

        // `--only` on that file reports it too.
        let cat = catalog::load(tmp.path()).unwrap();
        let only = rules::check_all(tmp.path(), &cat, Some(&file)).unwrap();
        assert_eq!(only.len(), 1, "{requires}: {only:?}");
    }
}

#[test]
fn rule_8_rejects_a_target_that_is_not_a_language() {
    for (target, problem) in [
        ("perl", "references unknown tool id \"perl\""),
        ("rubocop", "`rubocop` is kind `cli`, not `language`"),
    ] {
        let tmp = ruby_catalog();
        let index = tmp.path().join("tools/rubocop/index.json");
        set(&index, "/language_target/tool", target.into());
        let found = diagnostics(tmp.path());
        let expected = format!("tools/rubocop/index.json:/language_target/tool: {problem}");
        assert!(found.contains(&expected), "{target}: {found:?}");

        // The index is not the file `--only` was asked about.
        let cat = catalog::load(tmp.path()).unwrap();
        let file = version_file(&tmp, "rubocop", "1.93.0");
        let only = rules::check_all(tmp.path(), &cat, Some(&file)).unwrap();
        assert!(
            only.iter().all(|d| d.pointer != "/language_target/tool"),
            "{target}: {only:?}"
        );
    }
}
