//! Pins node's platform shape: the 18-cell base-image matrix, the per-arch
//! glibc tarball methods, and the alpine source-build method (#483).
//!
//! The scanner has no per-tool version template — `render_version` clones
//! the newest cataloged file on the new release's line (`template_for`) —
//! so the catalog data *is* the template. A cataloged file that drops a
//! cell, or a build dependency that loses its `purpose: build` scope, would
//! be carried into every release the scanner adds after it on that line. These tests read the real catalog rather than a fixture for
//! exactly that reason. See docs/source-build-musl.md.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use chrono::{TimeZone, Utc};
use scanner::adapter::{ToolIndex, UpstreamVersion};
use scanner::generate::{render_version, template_for};
use serde_json::{Value, json};

const GLIBC_OS: [&str; 3] = ["debian", "ubuntu", "rhel"];

/// Every `(os, os_version, arch)` cell node must claim. Alpine cells may be
/// `unsupported` (the python floor), but never absent.
fn expected_cells() -> BTreeSet<(String, String, String)> {
    let releases = [
        ("debian", "12"),
        ("debian", "13"),
        ("ubuntu", "24.04"),
        ("ubuntu", "26.04"),
        ("alpine", "3.22"),
        ("alpine", "3.23"),
        ("alpine", "3.24"),
        ("rhel", "9"),
        ("rhel", "10"),
    ];
    releases
        .iter()
        .flat_map(|(os, v)| {
            ["amd64", "arm64"].map(|arch| (os.to_string(), v.to_string(), arch.to_string()))
        })
        .collect()
}

fn node_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../tools/node")
}

fn read_json(path: &Path) -> Value {
    let bytes = std::fs::read(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    serde_json::from_slice(&bytes).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// `(tool, purpose)` pairs of a method's dependencies, in order. An absent
/// `purpose` is reported as the schema default, `both`.
fn deps(method: &Value, label: &str) -> Vec<(String, String)> {
    method["dependencies"]
        .as_array()
        .unwrap_or_else(|| panic!("{label}: no dependencies"))
        .iter()
        .map(|d| {
            (
                d["tool"].as_str().unwrap().to_string(),
                d["purpose"].as_str().unwrap_or("both").to_string(),
            )
        })
        .collect()
}

fn owned(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs
        .iter()
        .map(|(t, p)| (t.to_string(), p.to_string()))
        .collect()
}

/// `stale_versions` are version strings no unsupported reason may contain:
/// the document's own version, plus (for a rendered release) the template's.
fn assert_node_shape(doc: &Value, label: &str, stale_versions: &[&str]) {
    let rows = doc["support_matrix"]
        .as_array()
        .unwrap_or_else(|| panic!("{label}: no support_matrix"));
    let cells: BTreeSet<_> = rows
        .iter()
        .map(|r| {
            let os = r["os"].as_str().unwrap();
            // glibc cells are always claimed. An alpine cell may be refused
            // by the python floor, but then it must say why: luggage surfaces
            // the reason in its UnsupportedPlatform error.
            match r["status"].as_str().unwrap() {
                "supported" => {}
                "unsupported" if os == "alpine" => {
                    let reason = r["reason"].as_str().unwrap_or_default();
                    assert!(
                        !reason.is_empty(),
                        "{label}: unsupported alpine row has no reason: {r}"
                    );
                    // render_version rewrites only whole-string version
                    // matches, so a version inside the reason would survive
                    // the clone and name the wrong release.
                    for v in stale_versions {
                        assert!(
                            !reason.contains(v),
                            "{label}: reason embeds {v} and would go stale on render: {r}"
                        );
                    }
                }
                other => panic!("{label}: {os} row has status {other}: {r}"),
            }
            (
                os.to_string(),
                r["os_version"].as_str().unwrap().to_string(),
                r["arch"].as_str().unwrap().to_string(),
            )
        })
        .collect();
    assert_eq!(cells, expected_cells(), "{label}: support_matrix cells");
    assert_eq!(rows.len(), 18, "{label}: duplicate support_matrix rows");

    let methods = doc["install_methods"]
        .as_array()
        .unwrap_or_else(|| panic!("{label}: no install_methods"));
    let names: Vec<&str> = methods
        .iter()
        .map(|m| m["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        ["node-tarball-amd64", "node-tarball-arm64", "node-source"],
        "{label}: install_methods"
    );

    // glibc: the official tarball, one method per arch. libatomic on both
    // arches from node 25.0.0, the first release whose tarballs link
    // libatomic.so.1 (readelf NEEDED: every cataloged 25.x/26.x links it on
    // arm64, and 25.0.0/26.13.1 on x64; sampled 18-24 do not). The x64 gap
    // failed `node --version` on every glibc amd64 cell (containers#1888).
    // Earlier releases must not pull it in.
    let major: u64 = doc["version"]
        .as_str()
        .and_then(|v| v.split('.').next())
        .and_then(|m| m.parse().ok())
        .unwrap_or_else(|| panic!("{label}: unparsable version"));
    for (method, arch) in methods[..2].iter().zip(["amd64", "arm64"]) {
        let name = format!("{label}: {}", method["name"]);
        assert_eq!(method["method_kind"], "binary-tarball", "{name}");
        assert_eq!(method["platform"]["os"], json!(GLIBC_OS), "{name} os");
        assert_eq!(method["platform"]["arch"], json!([arch]), "{name} arch");
        let want: &[(&str, &str)] = if major >= 25 {
            &[("ca_certificates", "both"), ("libatomic", "runtime")]
        } else {
            &[("ca_certificates", "both")]
        };
        assert_eq!(deps(method, &name), owned(want), "{name} dependencies");
    }

    // alpine: nodejs.org publishes no musl tarball, so build from the
    // official source tarball, verified against the same SHASUMS256.txt.
    let source = &methods[2];
    let name = format!("{label}: node-source");
    assert_eq!(source["method_kind"], "source-build", "{name}");
    assert_eq!(source["platform"]["os"], "alpine", "{name} os");
    assert_eq!(
        source["platform"]["arch"],
        json!(["amd64", "arm64"]),
        "{name} arch"
    );
    assert_eq!(
        source["source_url_template"], "https://nodejs.org/dist/v{version}/node-v{version}.tar.xz",
        "{name} source_url_template"
    );
    assert_eq!(
        source["verification"], methods[0]["verification"],
        "{name} must verify exactly as the glibc tarball does"
    );
    // Tier 1: SHASUMS256.txt is checked against its detached signature with
    // the pinned keyring, then the artifact against the manifest. Pinning
    // methods[0] pins all three through the equalities above and below.
    assert_eq!(
        methods[0]["verification"],
        json!({
            "algorithm": "gpg",
            "checksum_manifest": true,
            "checksum_url_template": "https://nodejs.org/dist/v{version}/SHASUMS256.txt",
            "gpg_keyring": "keyrings/nodejs.asc",
            "signature_url_template": "https://nodejs.org/dist/v{version}/SHASUMS256.txt.sig",
            "tier": 1
        }),
        "{label}: verification"
    );
    assert_eq!(
        methods[1]["verification"], methods[0]["verification"],
        "{label}: both tarballs verify the same way"
    );
    assert!(
        source["build_steps"]
            .as_array()
            .is_some_and(|s| !s.is_empty()),
        "{name}: no build_steps"
    );
    // The toolchain is build-only; the musl binary needs no libatomic, unlike
    // the glibc 25+ tarballs (measured, see the #483 spike).
    assert_eq!(
        deps(source, &name),
        owned(&[
            ("ca_certificates", "both"),
            ("gxx", "build"),
            ("make", "build"),
            ("linux_headers", "build"),
            ("python3", "build"),
            ("libstdcxx", "runtime"),
            ("libgcc", "runtime"),
        ]),
        "{name} dependencies"
    );
}

#[test]
fn every_cataloged_node_version_has_the_full_matrix() {
    let dir = node_dir().join("versions");
    let mut seen = 0;
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) == Some("json") {
            let doc = read_json(&path);
            let own = doc["version"].as_str().unwrap().to_string();
            assert_node_shape(&doc, &path.display().to_string(), &[&own]);
            seen += 1;
        }
    }
    assert!(seen > 0, "no node version files under {}", dir.display());
}

#[test]
fn a_newly_generated_node_version_keeps_the_full_matrix() {
    // Pick the template exactly as a scan does (`render_files`): the newest
    // cataloged version on the same line — for a new major, newest overall.
    let index = ToolIndex::from_path(&node_dir().join("index.json")).unwrap();
    let template_version = template_for(&index.available_versions(), "99.0.0").unwrap();
    let template = read_json(
        &node_dir()
            .join("versions")
            .join(format!("{template_version}.json")),
    );

    let new = UpstreamVersion {
        version: "99.0.0".to_string(),
        released_at: Utc.with_ymd_and_hms(2099, 1, 1, 0, 0, 0).unwrap(),
        channel: "stable".to_string(),
    };
    let rendered = render_version(&template, &template_version, &new, Utc::now());

    assert_eq!(rendered["version"], "99.0.0");
    // A reason carrying the TEMPLATE's version is exactly what a whole-string
    // rewrite leaves behind, so forbid it alongside the rendered version.
    assert_node_shape(
        &rendered,
        "rendered node 99.0.0",
        &["99.0.0", template_version.as_str()],
    );
}

/// The stamp the hand-written catalog files carry in `metadata`. Rendering
/// with it as the scan clock makes the stamps match too, so the comparison
/// below needs no metadata carve-out.
fn catalog_stamp() -> chrono::DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 10, 25, 0, 0, 0).unwrap()
}

/// Re-render cataloged `version` the way a scan would have produced it:
/// from its template among the other cataloged versions, with its own
/// release date. Returns the template version and the rendered document.
fn rerender(version: &str, available: &[String]) -> (String, Value) {
    let others: Vec<String> = available
        .iter()
        .filter(|v| v.as_str() != version)
        .cloned()
        .collect();
    let from = template_for(&others, version).unwrap();
    let template = read_json(&node_dir().join("versions").join(format!("{from}.json")));
    let committed = read_json(&node_dir().join("versions").join(format!("{version}.json")));
    let released =
        chrono::NaiveDate::parse_from_str(committed["released"].as_str().unwrap(), "%Y-%m-%d")
            .unwrap()
            .and_hms_opt(0, 0, 0)
            .unwrap()
            .and_utc();
    let new = UpstreamVersion {
        version: version.to_string(),
        released_at: released,
        channel: "stable".to_string(),
    };
    let rendered = render_version(&template, &from, &new, catalog_stamp());
    (from, rendered)
}

/// `tested` is the one key a scan does not own: `render_version` writes
/// `tested: []` so a fresh release never borrows its template's evidence,
/// and evidence ingest (containers' `ingest-evidence-batch.sh`) later appends
/// rows to the committed file. Strip it from both sides so the comparison
/// covers only what the scanner produces.
fn without_tested(mut doc: Value) -> Value {
    doc.as_object_mut().unwrap().remove("tested");
    doc
}

/// Issue #484's byte-identical criterion: re-rendering an existing release
/// reproduces the committed file. 22.23.4 is the named example; 26.12.1 is
/// the newest line (libatomic and the alpine 3.24 cells).
///
/// The template is NOT pinned to one file: `template_for` takes the newest
/// file on the same line, so each new patch release (22.23.5, ...) becomes
/// the template for its older siblings. What must hold is that the template
/// comes from the same `major.minor` line and the re-render is byte-identical.
#[test]
fn rescanning_a_cataloged_release_reproduces_its_file() {
    let index = ToolIndex::from_path(&node_dir().join("index.json")).unwrap();
    let available = index.available_versions();
    for (version, line) in [("22.23.4", "22.23."), ("26.12.1", "26.12.")] {
        let (from, rendered) = rerender(version, &available);
        assert!(
            from.starts_with(line) && from != version,
            "{version}: template {from} is not another {line}x release"
        );
        let committed = read_json(&node_dir().join("versions").join(format!("{version}.json")));
        // A re-render must start with no evidence even when both the
        // template and the committed file carry ingested rows.
        assert_eq!(
            rendered.get("tested"),
            Some(&json!([])),
            "{version}: tested"
        );
        assert_eq!(
            without_tested(rendered),
            without_tested(committed),
            "{version}"
        );
    }
}

/// The reason templates are picked per line: node 26's tarballs need
/// libatomic at runtime and 22's does not. A 22.x backport cloned from the
/// newest file (26.x) would claim a dependency it doesn't have.
#[test]
fn a_backport_does_not_inherit_the_newest_lines_dependencies() {
    let index = ToolIndex::from_path(&node_dir().join("index.json")).unwrap();
    let from = template_for(&index.available_versions(), "22.23.5").unwrap();
    assert!(from.starts_with("22."), "template {from}");

    let template = read_json(&node_dir().join("versions").join(format!("{from}.json")));
    let new = UpstreamVersion {
        version: "22.23.5".to_string(),
        released_at: Utc.with_ymd_and_hms(2026, 11, 1, 0, 0, 0).unwrap(),
        channel: "stable".to_string(),
    };
    let rendered = render_version(&template, &from, &new, Utc::now());
    let tools: Vec<String> = rendered["install_methods"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|m| deps(m, "22.23.5").into_iter().map(|(t, _)| t))
        .collect();
    assert!(!tools.iter().any(|t| t == "libatomic"), "{tools:?}");
    assert_node_shape(
        &rendered,
        "rendered node 22.23.5",
        &["22.23.5", from.as_str()],
    );
}

/// The status of one support_matrix cell, panicking if it is absent.
fn cell_status<'a>(doc: &'a Value, os: &str, os_version: &str, arch: &str) -> &'a str {
    doc["support_matrix"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["os"] == os && r["os_version"] == os_version && r["arch"] == arch)
        .and_then(|r| r["status"].as_str())
        .unwrap_or_else(|| panic!("{}: no {os}-{os_version}-{arch} cell", doc["version"]))
}

/// Pins the measured boundaries on both sides, so a boundary that drifts by one
/// release fails here. The generic shape checks above derive their expectation
/// from the same `major >= 25` rule they test, which cannot catch that.
/// Each version must be cataloged: a missing file would make this vacuous.
/// See docs/source-build-musl.md § The compiler floor and containers#1888.
#[test]
fn node_dependency_and_compiler_floor_boundaries_are_pinned() {
    let versions = node_dir().join("versions");
    let load = |v: &str| read_json(&versions.join(format!("{v}.json")));

    // libatomic: the x64 and arm64 tarballs link it from 25.0.0, not before.
    for (version, want) in [("24.22.3", false), ("25.0.0", true)] {
        let doc = load(version);
        for method in &doc["install_methods"].as_array().unwrap()[..2] {
            let has = deps(method, version).iter().any(|(t, _)| t == "libatomic");
            assert_eq!(has, want, "{version} {}: libatomic", method["name"]);
        }
    }

    // GCC 15 (alpine 3.23): 20.19.0 adds <cstdint>, 22.3.0 bumps simdjson to
    // 3.9.3. The release before each fix cannot build; the fix release can.
    for (version, want) in [
        ("20.18.3", "unsupported"),
        ("20.19.0", "supported"),
        ("22.2.0", "unsupported"),
        ("22.3.0", "supported"),
    ] {
        let doc = load(version);
        for arch in ["amd64", "arm64"] {
            assert_eq!(
                cell_status(&doc, "alpine", "3.23", arch),
                want,
                "{version} alpine-3.23-{arch}"
            );
            // GCC 14 builds every one of them: the floor is 3.23's, not 3.22's.
            assert_eq!(
                cell_status(&doc, "alpine", "3.22", arch),
                "supported",
                "{version} alpine-3.22-{arch}"
            );
        }
    }
}

/// The floor rule over every cataloged file, not just the edges pinned above:
/// alpine 3.23 is unsupported for 18, 19 and 21, for 20 below 20.19 and for
/// 22 below 22.3, and supported from 20.19, 22.3 and 23 on. Where 3.22 still
/// builds a release that 3.23 refuses, the refusal is the compiler's, and its
/// reason must say so rather than reuse the python-floor wording.
#[test]
fn every_cataloged_node_version_follows_the_alpine_3_23_floor() {
    let dir = node_dir().join("versions");
    let mut compiler_floor = 0;
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        let doc = read_json(&path);
        let version = doc["version"].as_str().unwrap();
        let mut parts = version.split('.').map(|p| p.parse::<u64>().unwrap());
        let (major, minor) = (parts.next().unwrap(), parts.next().unwrap());
        let refused = match major {
            18 | 19 | 21 => true,
            20 => minor < 19,
            22 => minor < 3,
            _ => false,
        };
        for arch in ["amd64", "arm64"] {
            let want = if refused { "unsupported" } else { "supported" };
            assert_eq!(
                cell_status(&doc, "alpine", "3.23", arch),
                want,
                "{version} alpine-3.23-{arch}"
            );
            if refused && cell_status(&doc, "alpine", "3.22", arch) == "supported" {
                let row = doc["support_matrix"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|r| r["os_version"] == "3.23" && r["arch"] == arch)
                    .unwrap();
                assert!(
                    row["reason"]
                        .as_str()
                        .unwrap_or_default()
                        .contains("GCC 15"),
                    "{version} alpine-3.23-{arch}: compiler-floor reason expected: {row}"
                );
                compiler_floor += 1;
            }
        }
    }
    // 39 releases x 2 arches, less the 4 amd64 cells where alpine 3.22 refuses
    // too (the simdjson 3.6.x floor below). A drop means the scan silently
    // matched nothing.
    assert_eq!(compiler_floor, 74, "compiler-floor cells");
}

/// simdjson 3.6.x (node 21.5.0-21.6.2) fails to compile its amd64 kernels
/// with alpine 3.22's GCC 14: `always_inline ... target specific option
/// mismatch` (containers#1938). 21.4.0 bundles no simdjson and 21.7.0 ships
/// 3.7.0, and both build. arm64 builds every one of them.
#[test]
fn node_21_simdjson_3_6_is_refused_on_alpine_3_22_amd64() {
    let versions = node_dir().join("versions");
    let load = |v: &str| read_json(&versions.join(format!("{v}.json")));
    for (version, want) in [
        ("21.4.0", "supported"),
        ("21.5.0", "unsupported"),
        ("21.6.0", "unsupported"),
        ("21.6.1", "unsupported"),
        ("21.6.2", "unsupported"),
        ("21.7.0", "supported"),
    ] {
        let doc = load(version);
        assert_eq!(
            cell_status(&doc, "alpine", "3.22", "amd64"),
            want,
            "{version} alpine-3.22-amd64"
        );
        assert_eq!(
            cell_status(&doc, "alpine", "3.22", "arm64"),
            "supported",
            "{version} alpine-3.22-arm64"
        );
        if want == "unsupported" {
            let row = doc["support_matrix"]
                .as_array()
                .unwrap()
                .iter()
                .find(|r| r["os_version"] == "3.22" && r["arch"] == "amd64")
                .unwrap();
            assert!(
                row["reason"]
                    .as_str()
                    .unwrap_or_default()
                    .contains("simdjson"),
                "{version} alpine-3.22-amd64: simdjson reason expected: {row}"
            );
        }
    }
}
