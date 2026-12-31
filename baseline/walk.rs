//! The tree walk and table generation behind the embedded tables (`templates/`
//! and `platform/`). It lives outside `src/` so it stays out of the library API.
//! `build.rs` and `tests/walk.rs` both pull it in with `#[path]`, so the test
//! checks the refusals and the cargo directives the build actually runs.
//! (`tests/embed.rs` keeps its own separate walk on purpose.)

use std::fmt::Write as _;
use std::io;
use std::path::Path;

/// The `&[(path, bytes)]` literal for every file under `root`.
///
/// The `cargo:rerun-if-changed` directives go to `directives`: stdout in the
/// build script, a buffer in the tests. `root` and every directory under it are
/// watched so an added file reruns the build script. Without that, an
/// incremental build would keep a table that lacks the new file.
pub fn embed_table(root: &Path, directives: &mut impl io::Write) -> String {
    watch(root, directives);

    let mut files = Vec::new();
    collect_files(root, root, &mut files, directives);
    files.sort();

    let mut table = String::from("&[\n");
    for rel in &files {
        let abs = root.join(rel);
        watch(&abs, directives);
        let _ = writeln!(
            table,
            "    ({rel:?}, include_bytes!({:?}) as &[u8]),",
            abs.to_string_lossy()
        );
    }
    table.push(']');
    table
}

/// Tell cargo to rerun the build script when `path` changes.
fn watch(path: &Path, directives: &mut impl io::Write) {
    writeln!(directives, "cargo:rerun-if-changed={}", path.display())
        .unwrap_or_else(|e| panic!("failed to emit directive for {}: {e}", path.display()));
}

/// Recursively collect files under `dir`, as `/`-separated paths relative to
/// `root`. Each directory below `dir` gets a watch directive on `directives`, so
/// an added or removed file reruns the build script. A symlink is refused: the
/// table must hold the committed bytes, not whatever a link happens to point at
/// on the build host. Any other non-regular entry (FIFO, socket, device) is
/// refused for the same reason.
/// So is a `root` that is itself a symlink, which `read_dir` would follow.
/// A name with a control character is refused before anything prints it: a
/// newline in one would end its `rerun-if-changed` line early and let the rest
/// of the name reach cargo as a directive of its own.
/// Each refusal names the tree (the last component of `root`, e.g. `platform`).
pub fn collect_files(
    root: &Path,
    dir: &Path,
    out: &mut Vec<String>,
    directives: &mut impl io::Write,
) {
    let tree = root.file_name().map_or_else(
        || root.display().to_string(),
        |n| n.to_string_lossy().into_owned(),
    );
    if dir == root {
        let meta = std::fs::symlink_metadata(root)
            .unwrap_or_else(|e| panic!("failed to read {}: {e}", root.display()));
        assert!(
            !meta.is_symlink(),
            "refusing symlinked {tree} root: {}",
            root.display()
        );
    }
    let entries =
        std::fs::read_dir(dir).unwrap_or_else(|e| panic!("failed to read {}: {e}", dir.display()));
    for entry in entries {
        let entry = entry.expect("failed to read directory entry");
        let path = entry.path();
        // First, and with `{:?}`: every later message and directive prints the
        // path unescaped.
        assert!(
            !entry
                .file_name()
                .to_string_lossy()
                .contains(char::is_control),
            "refusing control character in {tree}: {path:?}"
        );
        let kind = entry.file_type().expect("failed to stat directory entry");
        assert!(
            !kind.is_symlink(),
            "refusing symlink in {tree}: {}",
            path.display()
        );
        if kind.is_dir() {
            watch(&path, directives);
            collect_files(root, &path, out, directives);
        } else {
            assert!(
                kind.is_file(),
                "refusing non-regular file in {tree}: {}",
                path.display()
            );
            let rel = path.strip_prefix(root).expect("entry is under root");
            let parts: Vec<String> = rel
                .components()
                .map(|c| c.as_os_str().to_string_lossy().into_owned())
                .collect();
            out.push(parts.join("/"));
        }
    }
}
