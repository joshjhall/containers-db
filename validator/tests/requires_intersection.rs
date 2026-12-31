//! Rule 6: the catalog's `requires[]` edges are satisfiable together.
//!
//! Each case lists version files as `(tool, version, edges on cli_b)`. An
//! edge is a constraint, or an exact pin when written `pin X`.

use std::collections::BTreeSet;
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use db_validator::{catalog, rules};
use serde_json::json;
use tempfile::TempDir;

type Doc<'a> = (&'a str, &'a str, &'a [&'a str]);

fn repo(docs: &[Doc]) -> (TempDir, Vec<PathBuf>) {
    let tmp = TempDir::new().unwrap();
    let mut files = Vec::new();
    let mut tools = BTreeSet::from(["cli_a", "cli_b", "cli_c"]);
    tools.extend(docs.iter().map(|(tool, ..)| tool));
    for tool in tools {
        let dir = tmp.path().join("tools").join(tool);
        fs::create_dir_all(dir.join("versions")).unwrap();
        let index = json!({ "schemaVersion": 1, "id": tool, "kind": "cli" });
        fs::write(dir.join("index.json"), index.to_string()).unwrap();
    }
    for (tool, version, constraints) in docs {
        let requires: Vec<_> = constraints
            .iter()
            .map(|c| match c.strip_prefix("pin ") {
                Some(pin) => json!({ "tool": "cli_b", "version": pin }),
                None => json!({ "tool": "cli_b", "version_constraint": c }),
            })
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

fn set_cli_b_style(tmp: &TempDir, style: &str) {
    let index = json!({
        "schemaVersion": 1, "id": "cli_b", "kind": "cli", "version_style": style
    });
    fs::write(tmp.path().join("tools/cli_b/index.json"), index.to_string()).unwrap();
}

fn diagnostics(docs: &[Doc]) -> Vec<String> {
    diagnostics_in(&repo(docs).0)
}

fn diagnostics_in(tmp: &TempDir) -> Vec<String> {
    let cat = catalog::load(tmp.path()).unwrap();
    rules::check_all(tmp.path(), &cat, None)
        .unwrap()
        .iter()
        .map(ToString::to_string)
        .collect()
}

/// The one diagnostic must name each conflicting range, so a reader can find
/// every side.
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

/// The tool in between accepts both sides, so each has to be compared with all
/// the others and not only with its neighbour.
#[test]
fn a_conflict_between_non_adjacent_tools_fails() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["<2.0"]),
            ("cli_c", "1.0.0", &[">=1.0"]),
            ("cli_d", "1.0.0", &[">=3.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (<2.0); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=1.0); \
         tools/cli_d/versions/1.0.0.json:/requires/0 (>=3.0)",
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

/// cli_c needs cli_a's first version and cli_d its second. Every two tools
/// can agree, but no one version of cli_a suits both.
#[test]
fn tools_needing_different_versions_of_another_fail() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["<2.0"]),
            ("cli_a", "2.0.0", &[">=3.0"]),
            ("cli_c", "1.0.0", &[">=1.0, <3.0"]),
            ("cli_d", "1.0.0", &[">=2.0, <4.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (<2.0); \
         tools/cli_a/versions/2.0.0.json:/requires/0 (>=3.0); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=1.0, <3.0); \
         tools/cli_d/versions/1.0.0.json:/requires/0 (>=2.0, <4.0)",
    );
}

/// A pin narrows its version like a range does, so it is no way out of a
/// conflict it does not itself satisfy.
#[test]
fn a_pin_counts_as_an_exact_range() {
    assert_unsatisfiable(
        &[
            ("cli_a", "0.9.0", &["pin 1.7.0"]),
            ("cli_a", "1.0.0", &[">=4.0"]),
            ("cli_c", "1.0.0", &[">=2.0, <3.0"]),
        ],
        "tools/cli_a/versions/0.9.0.json:/requires/0 (1.7.0); \
         tools/cli_a/versions/1.0.0.json:/requires/0 (>=4.0); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=2.0, <3.0)",
    );
    let docs: &[Doc] = &[
        ("cli_a", "0.9.0", &["pin 2.5.0"]),
        ("cli_c", "1.0.0", &[">=2.0, <3.0"]),
    ];
    assert_eq!(diagnostics(docs), [""; 0]);
}

/// Rule 4 accepts any opaque literal, so rule 6 must too. If it gave up on
/// one that is no valid expression, the conflict would go unreported.
#[test]
fn an_opaque_pin_is_taken_literally() {
    let (tmp, _) = repo(&[
        ("cli_a", "1.0.0", &["pin 3.1~rc1"]),
        ("cli_c", "1.0.0", &["pin 3.1"]),
    ]);
    set_cli_b_style(&tmp, "opaque");
    assert_eq!(
        diagnostics_in(&tmp),
        [
            "[catalog-wide]: requires[] intersection on `cli_b` is unsatisfiable — \
          tools/cli_a/versions/1.0.0.json:/requires/0 (3.1~rc1); \
          tools/cli_c/versions/1.0.0.json:/requires/0 (3.1)"
        ]
    );
}

#[test]
fn a_calver_pin_is_an_exact_range() {
    for (range, conflicts) in [(">=2026.01", 0), (">=2027.01", 1)] {
        let (tmp, _) = repo(&[
            ("cli_a", "1.0.0", &["pin 2026.04"]),
            ("cli_c", "1.0.0", &[range]),
        ]);
        set_cli_b_style(&tmp, "calver");
        let found = diagnostics_in(&tmp);
        assert_eq!(found.len(), conflicts, "{range}: {found:?}");
        assert!(
            found
                .iter()
                .all(|d| d.contains("intersection on `cli_b` is unsatisfiable")),
            "{range}: {found:?}"
        );
    }
}

#[test]
fn a_prerelease_pin_is_an_exact_range() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["pin 2.0.0-rc.1"]),
            ("cli_c", "1.0.0", &[">=2.1.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (2.0.0-rc.1); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=2.1.0)",
    );
}

/// The tier examples name no tool, so each is a consumer of its own. Were they
/// one tool's versions, their conflict would pass as a choice between them.
#[test]
fn files_outside_a_versions_directory_are_separate_consumers() {
    let (tmp, _) = repo(&[]);
    fs::create_dir_all(tmp.path().join("fixtures")).unwrap();
    for (tier, range) in [(1, ">=2.0"), (2, "<1.0")] {
        let requires = json!([{ "tool": "cli_b", "version_constraint": range }]);
        let doc = json!({ "requires": requires, "install_methods": [] });
        let path = tmp.path().join(format!("fixtures/tier{tier}-example.json"));
        fs::write(path, doc.to_string()).unwrap();
    }
    assert_eq!(
        diagnostics_in(&tmp),
        [
            "[catalog-wide]: requires[] intersection on `cli_b` is unsatisfiable — \
          fixtures/tier1-example.json:/requires/0 (>=2.0); \
          fixtures/tier2-example.json:/requires/0 (<1.0)"
        ]
    );
}

/// No host sees both edges, but the version picker applies each everywhere.
#[test]
fn platform_narrowed_edges_still_intersect() {
    let (tmp, files) = repo(&[("cli_a", "1.0.0", &[])]);
    let doc = json!({
        "requires": [
            { "tool": "cli_b", "version": "1.0.0", "platforms": ["debian"] },
            { "tool": "cli_b", "version": "2.0.0", "platforms": ["alpine"] }
        ],
        "install_methods": []
    });
    fs::write(&files[0], doc.to_string()).unwrap();
    let found = diagnostics_in(&tmp);
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(
        found[0].contains("intersection on `cli_b` is unsatisfiable"),
        "{found:?}"
    );
}

/// Rule 4 reports the bad edge. Rule 6 cannot judge the target without it, so
/// it stays quiet even though the other two edges conflict.
#[test]
fn an_unparseable_edge_leaves_only_the_parse_diagnostic() {
    for (edge, message) in [
        (">>1", "unparseable constraint `>>1`"),
        ("pin >1", "unparseable version literal `>1`"),
    ] {
        let found = diagnostics(&[
            ("cli_a", "1.0.0", &[">=2.0"]),
            ("cli_b", "1.0.0", &[edge]),
            ("cli_c", "1.0.0", &["<1.0"]),
        ]);
        assert_eq!(found.len(), 1, "{found:?}");
        assert!(found[0].contains(message), "{found:?}");
    }
}

/// An unparseable edge silences its own target only.
#[test]
fn an_unparseable_edge_does_not_hide_another_targets_conflict() {
    let (tmp, files) = repo(&[("cli_a", "1.0.0", &[]), ("cli_b", "1.0.0", &[])]);
    for (file, requires) in files.iter().zip([
        json!([
            { "tool": "cli_b", "version_constraint": ">>1" },
            { "tool": "cli_c", "version_constraint": ">=2.0" }
        ]),
        json!([{ "tool": "cli_c", "version_constraint": "<1.0" }]),
    ]) {
        let doc = json!({ "requires": requires, "install_methods": [] });
        fs::write(file, doc.to_string()).unwrap();
    }
    let found = diagnostics_in(&tmp);
    assert_eq!(found.len(), 2, "{found:?}");
    assert!(
        found[0].contains("unparseable constraint `>>1`"),
        "{found:?}"
    );
    assert!(
        found[1].contains("intersection on `cli_c` is unsatisfiable"),
        "{found:?}"
    );
}

/// Releases that repeat a range are named once, by the first of them.
#[test]
fn a_repeated_range_is_named_once() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["<2.0"]),
            ("cli_a", "2.0.0", &["<2.0"]),
            ("cli_c", "1.0.0", &[">=3.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (<2.0); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=3.0)",
    );
}

/// Only the last of 12 tools conflicts, so trying each combination would take
/// 5^12 attempts. One compatible range on that tool resolves it.
#[test]
fn many_tools_with_many_ranges_are_judged_quickly() {
    let mut edges = Vec::new();
    for tool in 0..12 {
        for release in 0..5 {
            let range = if tool == 11 {
                format!("<0.{}", release + 1)
            } else {
                let n = tool * 5 + release;
                format!(">=1.{n}, <3.{n}")
            };
            edges.push((format!("many_{tool:02}"), format!("{release}.0.0"), range));
        }
    }
    let judge = |edges: &[(String, String, String)]| {
        let ranges: Vec<[&str; 1]> = edges.iter().map(|(.., r)| [r.as_str()]).collect();
        let docs: Vec<Doc> = edges
            .iter()
            .zip(&ranges)
            .map(|((tool, version, _), range)| (tool.as_str(), version.as_str(), &range[..]))
            .collect();
        let (tmp, _) = repo(&docs);
        let start = Instant::now();
        let found = diagnostics_in(&tmp);
        let took = start.elapsed();
        assert!(took < Duration::from_secs(1), "took {took:?}");
        found
    };

    let found = judge(&edges);
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(
        found[0].contains("intersection on `cli_b` is unsatisfiable"),
        "{found:?}"
    );

    edges.last_mut().unwrap().2 = ">=2.0".to_string();
    assert_eq!(judge(&edges), [""; 0]);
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

/// Nothing else has to constrain the target for this to be a conflict.
#[test]
fn a_range_that_contradicts_itself_fails() {
    let edges = "tools/cli_a/versions/1.0.0.json:/requires/0 (>=3.0, <1.0)";
    let broken: Doc = ("cli_a", "1.0.0", &[">=3.0, <1.0"]);
    assert_unsatisfiable(&[broken], edges);
    assert_unsatisfiable(&[broken, ("cli_a", "2.0.0", &[])], edges);

    // Allows exactly one version, which is enough.
    let docs: &[Doc] = &[("cli_a", "1.0.0", &[">=1.0.0, <=1.0.0"])];
    assert_eq!(diagnostics(docs), [""; 0]);
}

#[test]
fn a_calver_range_that_contradicts_itself_fails() {
    let (tmp, _) = repo(&[("cli_a", "1.0.0", &[">=2027.01, <2026.01"])]);
    set_cli_b_style(&tmp, "calver");
    assert_eq!(
        diagnostics_in(&tmp),
        [
            "[catalog-wide]: requires[] intersection on `cli_b` is unsatisfiable — \
          tools/cli_a/versions/1.0.0.json:/requires/0 (>=2027.01, <2026.01)"
        ]
    );
}

/// A later, looser bound must not replace the tighter one.
#[test]
fn a_repeated_calver_bound_does_not_hide_a_contradiction() {
    for range in [
        ">=2027.01, >=2025.01, <2026.01",
        ">=2027.01, <2026.01, <2028.01",
    ] {
        let (tmp, _) = repo(&[("cli_a", "1.0.0", &[range])]);
        set_cli_b_style(&tmp, "calver");
        assert_eq!(
            diagnostics_in(&tmp),
            [format!(
                "[catalog-wide]: requires[] intersection on `cli_b` is unsatisfiable — \
                 tools/cli_a/versions/1.0.0.json:/requires/0 ({range})"
            )]
        );
    }
}

/// `<=1.2` and `=1.2` allow every 1.2 patch, not only 1.2.0, and no 1.3.
#[test]
fn a_partial_upper_bound_covers_its_whole_series() {
    for upper in ["<=1.2", "=1.2"] {
        let alone = format!(">=1.2.5, {upper}");
        assert_eq!(diagnostics(&[("cli_a", "1.0.0", &[&alone])]), [""; 0]);
        let docs: &[Doc] = &[
            ("cli_a", "1.0.0", &[">=1.2.3"]),
            ("cli_c", "1.0.0", &[upper]),
        ];
        assert_eq!(diagnostics(docs), [""; 0]);
        assert_unsatisfiable(
            &[
                ("cli_a", "1.0.0", &[">=1.3.0"]),
                ("cli_c", "1.0.0", &[upper]),
            ],
            &format!(
                "tools/cli_a/versions/1.0.0.json:/requires/0 (>=1.3.0); \
                 tools/cli_c/versions/1.0.0.json:/requires/0 ({upper})"
            ),
        );
    }
}

#[test]
fn a_partial_exact_bound_starts_at_its_series() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["<1.2.0"]),
            ("cli_c", "1.0.0", &["=1.2"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (<1.2.0); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (=1.2)",
    );
}

/// The range `=1.2` is a whole series, but the pin `1.2` is 1.2.0.
#[test]
fn a_partial_pin_is_one_version() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &["pin 1.2"]),
            ("cli_c", "1.0.0", &[">=1.2.5"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (1.2); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (>=1.2.5)",
    );
}

/// `>1.2` starts at 1.3.0, so nothing is left below that.
#[test]
fn a_partial_lower_bound_excludes_its_whole_series() {
    let docs: &[Doc] = &[
        ("cli_a", "1.0.0", &[">1.2"]),
        ("cli_c", "1.0.0", &["<=1.3.0"]),
    ];
    assert_eq!(diagnostics(docs), [""; 0]);
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &[">1.2"]),
            ("cli_c", "1.0.0", &["<1.3.0"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (>1.2); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (<1.3.0)",
    );
}

/// Only cli_a's range accepts 1.2.3-alpha. The other two accept nothing in
/// common, and cli_a naming a pre-release does not change that.
#[test]
fn a_pre_release_range_does_not_reconcile_two_others() {
    assert_unsatisfiable(
        &[
            ("cli_a", "1.0.0", &[">=1.2.3-alpha"]),
            ("cli_c", "1.0.0", &["<1.2.3"]),
            ("cli_d", "1.0.0", &[">1.2.2"]),
        ],
        "tools/cli_a/versions/1.0.0.json:/requires/0 (>=1.2.3-alpha); \
         tools/cli_c/versions/1.0.0.json:/requires/0 (<1.2.3); \
         tools/cli_d/versions/1.0.0.json:/requires/0 (>1.2.2)",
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
