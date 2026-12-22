//! The build script's tree walk (run over `templates/` and `platform/`), tested
//! on scratch trees. `walk.rs` is the same file `build.rs` compiles, so
//! deleting any refusal assert or `rerun-if-changed` directive there fails a
//! test here.

#[path = "../walk.rs"]
mod walk;

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// A unique directory under `std::env::temp_dir()`, removed on drop. This
/// stands in for `tempfile`, which `repo-baseline` can't depend on: the crate
/// has no dependencies at all. The name is kept short so a socket path inside
/// it stays under the `sun_path` length limit.
struct Scratch(PathBuf);

impl Scratch {
    fn new(tag: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock is after the epoch")
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("rb-walk-{tag}-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("create scratch dir");
        Self(dir)
    }

    fn file(&self, rel: &str) {
        let path = self.0.join(rel);
        std::fs::create_dir_all(path.parent().expect("rel has a parent"))
            .expect("create parent dirs");
        std::fs::write(&path, rel).expect("write scratch file");
    }

    fn collect(&self) -> Vec<String> {
        collect_under(&self.0)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn path_of(s: &Scratch, rel: &str) -> PathBuf {
    s.0.join(rel)
}

fn collect_under(root: &Path) -> Vec<String> {
    let mut out = Vec::new();
    walk::collect_files(root, root, &mut out, &mut std::io::sink());
    out.sort();
    out
}

#[test]
fn clean_tree_is_sorted_and_slash_joined() {
    let s = Scratch::new("clean");
    s.file("b.txt");
    s.file("a/nested/c.txt");
    s.file("a/d.txt");
    s.file("café notes.txt");
    assert_eq!(
        s.collect(),
        ["a/d.txt", "a/nested/c.txt", "b.txt", "café notes.txt"]
    );
}

#[test]
fn empty_directories_contribute_nothing() {
    let s = Scratch::new("empty");
    std::fs::create_dir_all(path_of(&s, "x/y")).unwrap();
    s.file("z.txt");
    assert_eq!(s.collect(), ["z.txt"]);
}

#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing symlink in rb-walk-lnf-")]
fn symlink_to_file_is_refused() {
    let s = Scratch::new("lnf");
    s.file("real.txt");
    std::os::unix::fs::symlink(path_of(&s, "real.txt"), path_of(&s, "link.txt")).unwrap();
    s.collect();
}

/// A link to a directory is refused rather than followed. This entry also sits
/// one level down, so the refusal is exercised inside the recursion.
#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing symlink in rb-walk-lnd-")]
fn nested_symlink_to_dir_is_refused() {
    let s = Scratch::new("lnd");
    s.file("sub/real.txt");
    s.file("other/x.txt");
    std::os::unix::fs::symlink(path_of(&s, "other"), path_of(&s, "sub/dirlink")).unwrap();
    s.collect();
}

/// A socket stands in for any non-regular entry (FIFO, device). std can't make
/// a FIFO without `unsafe` (forbidden), a spawned `mkfifo` (banned by
/// clippy.toml), or a dependency (this crate has none). A socket reaches the
/// same `is_file()` assert: it is neither a symlink nor a directory.
#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing non-regular file in rb-walk-sock-")]
fn socket_is_refused() {
    let s = Scratch::new("sock");
    s.file("ok.txt");
    let _listener = std::os::unix::net::UnixListener::bind(path_of(&s, "s.sock")).unwrap();
    s.collect();
}

#[test]
fn paths_are_relative_to_root_not_dir() {
    let s = Scratch::new("rel");
    s.file("top/inner/f.txt");
    let mut out = Vec::new();
    let root: &Path = &s.0;
    walk::collect_files(root, &root.join("top"), &mut out, &mut std::io::sink());
    assert_eq!(out, ["top/inner/f.txt"]);
}

/// `build.rs` runs the same walk over `platform/`, and a refusal there names
/// that tree: a scratch root named `platform` stands in for it.
#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing symlink in platform: ")]
fn symlink_in_platform_tree_is_refused() {
    let s = Scratch::new("plnk");
    s.file("platform/github.yml");
    let root = path_of(&s, "platform");
    std::os::unix::fs::symlink(root.join("github.yml"), root.join("labels.yml")).unwrap();
    collect_under(&root);
}

#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing non-regular file in platform: ")]
fn socket_in_platform_tree_is_refused() {
    let s = Scratch::new("psck");
    s.file("platform/github.yml");
    let root = path_of(&s, "platform");
    let _listener = std::os::unix::net::UnixListener::bind(root.join("s.sock")).unwrap();
    collect_under(&root);
}

/// The same refusals on a root named `templates`, the other tree `build.rs`
/// walks, so neither name can be hardcoded into the message.
#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing symlink in templates: ")]
fn symlink_in_templates_tree_is_refused() {
    let s = Scratch::new("tlnk");
    s.file("templates/manifest.tsv");
    let root = path_of(&s, "templates");
    std::os::unix::fs::symlink(root.join("manifest.tsv"), root.join("link.tsv")).unwrap();
    collect_under(&root);
}

#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing non-regular file in templates: ")]
fn socket_in_templates_tree_is_refused() {
    let s = Scratch::new("tsck");
    s.file("templates/manifest.tsv");
    let root = path_of(&s, "templates");
    let _listener = std::os::unix::net::UnixListener::bind(root.join("s.sock")).unwrap();
    collect_under(&root);
}

/// The root itself must be a real directory: `read_dir` would follow a
/// symlinked one and embed whatever it points at. The target is a clean tree,
/// so only the root check can refuse it.
#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing symlinked platform root: ")]
fn symlinked_root_is_refused() {
    let s = Scratch::new("root");
    s.file("elsewhere/github.yml");
    let root = path_of(&s, "platform");
    std::os::unix::fs::symlink(path_of(&s, "elsewhere"), &root).unwrap();
    collect_under(&root);
}

#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing control character in rb-walk-nlf-")]
fn newline_in_file_name_is_refused() {
    let s = Scratch::new("nlf");
    s.file("a\nb.txt");
    s.collect();
}

/// The directory is empty, so only its own name can cause the refusal.
#[cfg(unix)]
#[test]
#[should_panic(expected = "refusing control character in rb-walk-nld-")]
fn newline_in_directory_name_is_refused() {
    let s = Scratch::new("nld");
    std::fs::create_dir(path_of(&s, "a\nb")).unwrap();
    s.collect();
}

/// A name that isn't UTF-8 is checked too, not skipped. Linux only: macOS
/// filesystems reject such a name.
#[cfg(target_os = "linux")]
#[test]
#[should_panic(expected = "refusing control character in rb-walk-nlb-")]
fn newline_in_non_utf8_name_is_refused() {
    use std::os::unix::ffi::OsStrExt as _;

    let s = Scratch::new("nlb");
    let name = std::ffi::OsStr::from_bytes(b"a\n\xff");
    std::fs::write(s.0.join(name), "x").unwrap();
    s.collect();
}

/// The refusal comes before anything prints the name raw: no directive is
/// emitted for the entry, and the panic message holds the escaped name. The
/// symlink would also trip the symlink refusal, which prints its path unescaped.
/// The entry in `sub/` exercises the check inside the recursion.
#[cfg(unix)]
#[test]
fn control_character_is_never_printed_raw() {
    type Make = fn(&Path);
    let file: Make = |p| std::fs::write(p, "x").unwrap();
    let dir: Make = |p| std::fs::create_dir(p).unwrap();
    let link: Make = |p| std::os::unix::fs::symlink("nowhere", p).unwrap();
    let newline = ("a\ncargo:rustc-env=X=1", r"a\ncargo:rustc-env=X=1");
    let non_ascii = ("a\u{85}b", r"a\u{85}b");

    for (what, make, parent, (name, escaped)) in [
        ("file", file, "", newline),
        ("directory", dir, "", newline),
        ("symlink", link, "", newline),
        ("file with NEL", file, "", non_ascii),
        ("nested file", file, "sub", newline),
    ] {
        let s = Scratch::new("raw");
        let mut watched = format!("cargo:rerun-if-changed={}\n", s.0.display());
        if !parent.is_empty() {
            let dir = path_of(&s, parent);
            std::fs::create_dir(&dir).unwrap();
            watched += &format!("cargo:rerun-if-changed={}\n", dir.display());
        }
        make(&path_of(&s, parent).join(name));

        let mut directives = Vec::new();
        let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            walk::embed_table(&s.0, &mut directives)
        }))
        .expect_err(what);

        let message = panic.downcast_ref::<String>().expect("formatted message");
        assert!(
            message.starts_with("refusing control character in rb-walk-raw-"),
            "{what}: {message:?}"
        );
        assert!(message.contains(escaped), "{what}: {message:?}");
        assert!(!message.contains(char::is_control), "{what}: {message:?}");
        assert_eq!(
            String::from_utf8(directives).expect("directives are UTF-8"),
            watched,
            "{what}: only the directories above the entry are watched"
        );
    }
}

#[test]
fn platform_tree_paths_are_relative_to_platform() {
    let s = Scratch::new("prel");
    s.file("platform/github.yml");
    s.file("platform/labels.yml");
    s.file("templates/manifest.tsv");
    assert_eq!(
        collect_under(&path_of(&s, "platform")),
        ["github.yml", "labels.yml"]
    );
}

/// Every directory and file in a tree gets its own `rerun-if-changed`, the root
/// included. A missing directory directive would leave a stale table after a file
/// is added there in an incremental build.
#[test]
fn every_directory_and_file_is_watched() {
    for tree in ["templates", "platform"] {
        let s = Scratch::new("watch");
        s.file(&format!("{tree}/top.txt"));
        s.file(&format!("{tree}/sub/deep/f.txt"));
        let root = path_of(&s, tree);

        let mut directives = Vec::new();
        let table = walk::embed_table(&root, &mut directives);

        let directives = String::from_utf8(directives).expect("directives are UTF-8");
        let mut watched: Vec<&str> = directives.lines().collect();
        watched.sort_unstable();
        let expected = ["", "/sub", "/sub/deep", "/sub/deep/f.txt", "/top.txt"]
            .map(|rel| format!("cargo:rerun-if-changed={}{rel}", root.display()));
        assert_eq!(watched, expected, "wrong watch set for {tree}/");

        let entry = |rel: &str| {
            let abs = root.join(rel);
            format!("    ({rel:?}, include_bytes!({abs:?}) as &[u8]),\n")
        };
        assert_eq!(
            table,
            format!("&[\n{}{}]", entry("sub/deep/f.txt"), entry("top.txt"))
        );
    }
}
