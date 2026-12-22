//! Rule 6: the catalog's `requires[]` edges are satisfiable together.
//!
//! Each case lists version files as `(tool, version, constraints on cli_b)`.

use std::fs;
use std::path::PathBuf;

use db_validator::{catalog, rules};
use serde_json::json;
use tempfile::TempDir;

type Doc<'a> = (&'a str, &'a str, &'a [&'a str]);

fn repo(docs: &[Doc]) -> (TempDir, Vec<PathBuf>) {
    let tmp = TempDir::new().unwrap();
    let mut files = Vec::new();
    for tool in ["cli_a", "cli_b", "cli_c"] {
        let dir = tmp.path().join("tools").join(tool);
        fs::create_dir_all(dir.join("versions")).unwrap();
        let index = json!({ "schemaVersion": 1, "id": tool, "kind": "cli" });
        fs::write(dir.join("index.json"), index.to_string()).unwrap();
    }
    for (tool, version, constraints) in docs {
        let requires: Vec<_> = constraints
            .iter()
            .map(|c| json!({ "tool": "cli_b", "version_constraint": c }))
            .collect();
        let doc = json!({
            "schemaVersion": 1, "tool": tool, "version": version,
            "requires": requires, "install_methods": []
        });
        let path = tmp
            .path()
            .join(format!("tools/{tool}/versions/{version}.json"));
        fs::write(&path, doc.to_string()).unwrap();
        files.push(path);
    }
    (tmp, files)
}

fn diagnostics(docs: &[Doc]) -> Vec<String> {
    let (tmp, _) = repo(docs);
    let cat = catalog::load(tmp.path()).unwrap();
    rules::check_all(tmp.path(), &cat, None)
        .unwrap()
        .iter()
        .map(ToString::to_string)
        .collect()
}

/// The one diagnostic must name every conflicting edge, so a reader can find
/// each side.
fn assert_unsatisfiable(docs: &[Doc], edges: &str) {
    assert_eq!(
        diagnostics(docs),
        [format!(
            "[catalog-wide]: requires[] intersection on `cli_b` is unsatisfiable — {edges}"
        )]
    );
}

#[test]
fn compatible_tools_pass() {
    let docs: &[Doc] = &[
        ("cli_a", "1.0.0", &[">=1.7, <3"]),
        ("cli_c", "0.5.0", &[">=1.8.5"]),
    ];
    assert_eq!(diagnostics(docs), [""; 0]);
}

#[test]
fn disjoint_tools_fail() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &[">=2.0"]),
            ("cli_c", "0.5.0", &["<1.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (>=2.0); \
         tools/cli_c/versions/0.5.0.json:/requires/0 (<1.0)",
    );
}

/// Only one version of a tool is ever installed, so its versions are
/// alternatives: a release that drops an old language is not a conflict.
#[test]
fn disjoint_versions_of_one_tool_pass() {
    let docs: &[Doc] = &[
        ("cli_a", "1.0.0", &["<2.0"]),
        ("cli_a", "2.0.0", &[">=2.0"]),
    ];
    assert_eq!(diagnostics(docs), [""; 0]);
}

/// cli_a's first version conflicts with cli_c, so the check has to go on to
/// its second.
#[test]
fn another_version_can_resolve_a_conflict() {
    let docs: &[Doc] = &[
        ("cli_a", "1.0.0", &["<2.0"]),
        ("cli_a", "2.0.0", &[">=2.0"]),
        ("cli_c", "1.0.0", &[">=3.0"]),
    ];
    assert_eq!(diagnostics(docs), [""; 0]);
}

#[test]
fn a_version_without_an_edge_resolves_a_conflict() {
    let docs: &[Doc] = &[
        ("cli_a", "1.0.0", &["<2.0"]),
        ("cli_a", "2.0.0", &[]),
        ("cli_c", "1.0.0", &[">=3.0"]),
    ];
    assert_eq!(diagnostics(docs), [""; 0]);
}

#[test]
fn no_version_resolving_a_conflict_fails() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["<2.0"]),
            ("cli_a", "2.0.0", &[">=2.0, <3.0"]),
            ("cli_c", "1.0.0", &[">=3.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (<2.0); \
         tools/cli_a/versions/2.0.0.json:/requires/0 (>=2.0, <3.0); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=3.0)",
    );
}

/// A file that contradicts itself is broken whatever its siblings say.
#[test]
fn disjoint_edges_in_one_file_fail() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &[">=2.0", "<1.0"]),
            ("cli_a", "2.0.0", &[]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (>=2.0); \
         tools/cli_a/versions/1.0.0.json:/requires/1 (<1.0)",
    );
}

/// `--only` sees one file, so a cross-file conflict is out of its reach.
#[test]
fn only_mode_skips_cross_file_conflicts() {
    let (tmp, files) = repo(&[
        ("cli_a", "1.0.0", &[">=2.0"]),
        ("cli_c", "0.5.0", &["<1.0"]),
    ]);
    let cat = catalog::load(tmp.path()).unwrap();
    assert_eq!(rules::check_all(tmp.path(), &cat, None).unwrap().len(), 1);
    let only = rules::check_all(tmp.path(), &cat, Some(&files[0])).unwrap();
    assert!(only.is_empty(), "{only:?}");
}
