//! Each embedded table is exactly its tree on disk (`templates/` and
//! `platform/`), and the templates table holds every file `manifest.tsv`
//! renders from.

use std::path::Path;

/// Every regular file under `dir`, `/`-separated and relative to `root`. An
/// independent walk (no shared code with `build.rs`), so a build-script bug
/// that drops or invents an entry shows up as a mismatch. A symlink fails the
/// test here too, so a committed link is caught by `cargo test`, not only by
/// the build script's refusal.
fn walk(root: &Path, dir: &Path, out: &mut Vec<String>) {
    for entry in std::fs::read_dir(dir).unwrap() {
        let entry = entry.unwrap();
        let path = entry.path();
        let kind = entry.file_type().unwrap();
        assert!(
            !kind.is_symlink(),
            "symlink in embedded tree: {}",
            path.display()
        );
        if kind.is_dir() {
            walk(root, &path, out);
        } else {
            let rel = path.strip_prefix(root).unwrap().to_string_lossy();
            out.push(rel.replace('\\', "/"));
        }
    }
}

type Table = &'static [(&'static str, &'static [u8])];

/// Each embedded table with the directory it was built from.
const TABLES: &[(&str, Table, &str)] = &[
    (
        "templates",
        repo_baseline::FILES,
        repo_baseline::TEMPLATES_DIR,
    ),
    (
        "platform",
        repo_baseline::platform::FILES,
        repo_baseline::platform::DIR,
    ),
];

fn paths(table: Table) -> Vec<&'static str> {
    table.iter().map(|(p, _)| *p).collect()
}

/// Every file in the tree is embedded, and nothing outside it is.
#[test]
fn files_match_the_tree_on_disk() {
    for (name, table, dir) in TABLES {
        let root = Path::new(dir);
        let mut disk = Vec::new();
        walk(root, root, &mut disk);
        disk.sort();
        assert!(!disk.is_empty(), "{name}/ is empty on disk");
        assert_eq!(
            paths(table),
            disk,
            "embedded set differs from {name}/ on disk"
        );
    }
}

#[test]
fn bytes_match_disk() {
    for (name, table, dir) in TABLES {
        let root = Path::new(dir);
        for (path, bytes) in *table {
            let disk =
                std::fs::read(root.join(path)).unwrap_or_else(|e| panic!("{name}/{path}: {e}"));
            assert_eq!(*bytes, disk.as_slice(), "{name}/{path} differs from disk");
        }
    }
}

#[test]
fn table_is_strictly_sorted() {
    for (name, table, _) in TABLES {
        let paths = paths(table);
        assert!(
            paths.windows(2).all(|w| w[0] < w[1]),
            "{name} table not strictly sorted: {paths:?}"
        );
    }
}

/// The two tables are built from sibling trees, so neither may hold the
/// other's files: a platform lookup never returns a template and vice versa.
/// `README.md` is the one path both trees have, so it must resolve to each
/// tree's own file; the paths unique to one tree must miss in the other.
#[test]
fn tables_do_not_overlap() {
    let readme_on_disk = |dir: &str| {
        std::fs::read(Path::new(dir).join("README.md"))
            .unwrap_or_else(|e| panic!("{dir}/README.md: {e}"))
    };
    let template = repo_baseline::get("README.md").expect("templates/README.md embedded");
    let platform = repo_baseline::platform::get("README.md").expect("platform/README.md embedded");
    // Compared as bools so a failure doesn't dump both files as byte lists.
    assert!(template != platform, "both lookups returned one README.md");
    assert!(
        template == readme_on_disk(repo_baseline::TEMPLATES_DIR),
        "get(\"README.md\") is not templates/README.md"
    );
    assert!(
        platform == readme_on_disk(repo_baseline::platform::DIR),
        "platform::get(\"README.md\") is not platform/README.md"
    );
    assert_eq!(repo_baseline::get("github.yml"), None);
    assert_eq!(repo_baseline::get("labels.yml"), None);
    assert_eq!(repo_baseline::platform::get("manifest.tsv"), None);
    assert_eq!(repo_baseline::platform::get("render.sh"), None);
}

/// The three spec files `stibbons setup platform` reads are embedded through
/// the platform API, byte-identical to `baseline/platform/`, and each carries
/// the `version:` key a consumer gates on.
#[test]
fn platform_spec_files_are_embedded() {
    let root = Path::new(repo_baseline::platform::DIR);
    for name in ["github.yml", "gitlab.yml", "labels.yml"] {
        let bytes = repo_baseline::platform::get(name)
            .unwrap_or_else(|| panic!("platform/{name} not embedded"));
        let disk = std::fs::read(root.join(name)).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(bytes, disk.as_slice(), "platform/{name} differs from disk");
        let text = std::str::from_utf8(bytes).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert!(
            text.lines().any(|l| l.starts_with("version:")),
            "platform/{name} has no top-level version key"
        );
    }
    assert_eq!(repo_baseline::platform::get("no/such.yml"), None);
    assert_eq!(repo_baseline::platform::get(""), None);
}

/// Every non-`link` manifest row's `source` is embedded, so a consumer that
/// renders from [`repo_baseline::FILES`] never misses a template.
#[test]
fn every_manifest_source_is_embedded() {
    let manifest =
        std::str::from_utf8(repo_baseline::get("manifest.tsv").expect("manifest.tsv embedded"))
            .expect("manifest.tsv is UTF-8");
    let mut rows = 0;
    for line in manifest
        .lines()
        .filter(|l| !l.trim().is_empty() && !l.starts_with('#'))
    {
        let cols: Vec<&str> = line.split('\t').collect();
        assert!(cols.len() >= 4, "malformed manifest row: {line:?}");
        if cols.get(4) == Some(&"link") {
            continue;
        }
        rows += 1;
        assert!(
            repo_baseline::get(cols[3]).is_some(),
            "manifest source not embedded: {}",
            cols[3]
        );
    }
    assert!(rows > 0, "manifest.tsv has no template rows");
}

/// `TEMPLATES_DIR` is a tree `render.sh` can run from: the script is there and
/// executable, next to the manifest it reads.
#[cfg(unix)]
#[test]
fn templates_dir_holds_a_runnable_render_sh() {
    use std::os::unix::fs::PermissionsExt as _;
    let root = Path::new(repo_baseline::TEMPLATES_DIR);
    assert!(root.join("manifest.tsv").is_file(), "manifest.tsv missing");
    let mode = std::fs::metadata(root.join("render.sh"))
        .expect("render.sh present in TEMPLATES_DIR")
        .permissions()
        .mode();
    assert_eq!(mode & 0o111, 0o111, "render.sh not executable: {mode:o}");
}

/// The crate stays dependency-free (issue #631): consumers pin it by git rev
/// and must not inherit a dependency tree with it.
#[test]
fn crate_has_no_dependencies() {
    let manifest = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml"))
        .expect("read baseline/Cargo.toml");
    for line in manifest.lines().map(str::trim) {
        assert!(
            !(line.starts_with('[') && line.contains("dependencies")),
            "repo-baseline must have no dependencies, found {line}"
        );
    }
}

#[test]
fn get_finds_entries_and_rejects_unknown() {
    let manifest = repo_baseline::get("manifest.tsv").expect("manifest.tsv embedded");
    assert!(manifest.starts_with(b"# repo-baseline scaffold manifest"));
    assert!(repo_baseline::get("render.sh").is_some());
    assert!(repo_baseline::get("core/scripts/run-head.sh.tmpl").is_some());
    assert_eq!(repo_baseline::get("no/such/file"), None);
    assert_eq!(repo_baseline::get(""), None);
    assert_eq!(
        repo_baseline::get("core"),
        None,
        "a directory is not an entry"
    );
}
