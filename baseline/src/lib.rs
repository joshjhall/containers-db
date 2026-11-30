//! The repo-baseline templates (`baseline/templates/`) and host platform
//! settings spec (`baseline/platform/`), embedded at build time.
//!
//! Consumers such as joshjhall/containers' `stibbons setup standards` depend on
//! this crate by `git = …, rev = <full commit sha>`: the rev is the snapshot pin,
//! and both trees compile into the consumer's binary, so it renders offline
//! with no containers-db checkout. Pinning both through one rev keeps the
//! platform spec (e.g. GitHub's required `merge-gate` check) in step with the
//! CI template that defines it.
//!
//! The templates are the crate-root [`FILES`] / [`get`] / [`TEMPLATES_DIR`];
//! the platform spec is the separate [`platform`] module, so the two path
//! spaces never mix.

/// Every file under `templates/`, as `(templates-relative path, bytes)`.
///
/// Paths use `/` separators and the table is sorted by path. The set is exactly
/// the committed tree: `manifest.tsv`, `render.sh`, `README.md`, and the
/// per-slice template files.
pub static FILES: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/templates.rs"));

/// Absolute path of the `templates/` directory this crate was built from.
///
/// For tests in a consumer that need the files on disk, e.g. to run the
/// reference `render.sh` against the same snapshot that [`FILES`] embeds. It is
/// a build-host path: do not read it from a shipped binary.
pub const TEMPLATES_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/templates");

/// The bytes of `path` (templates-relative, `/`-separated), if embedded.
#[must_use]
pub fn get(path: &str) -> Option<&'static [u8]> {
    lookup(FILES, path)
}

/// The host platform settings spec (`baseline/platform/`): API-only settings no
/// repo file can carry — `github.yml` (merge settings and the default-branch
/// ruleset), `gitlab.yml` (project merge settings, protected branch, approval
/// rule) and `labels.yml` (the label vocabulary). `stibbons setup platform`
/// reads it from here.
pub mod platform {
    /// Every file under `platform/`, as `(platform-relative path, bytes)`.
    ///
    /// Paths use `/` separators and the table is sorted by path. The set is
    /// exactly the committed tree, `README.md` included.
    pub static FILES: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/platform.rs"));

    /// Absolute path of the `platform/` directory this crate was built from.
    ///
    /// For tests that need the files on disk. It is a build-host path: do not
    /// read it from a shipped binary.
    pub const DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/platform");

    /// The bytes of `path` (platform-relative, `/`-separated, e.g.
    /// `github.yml`), if embedded.
    #[must_use]
    pub fn get(path: &str) -> Option<&'static [u8]> {
        super::lookup(FILES, path)
    }
}

/// Binary search a sorted `(path, bytes)` table.
fn lookup(table: &'static [(&'static str, &'static [u8])], path: &str) -> Option<&'static [u8]> {
    table
        .binary_search_by(|(p, _)| (*p).cmp(path))
        .ok()
        .map(|i| table[i].1)
}
