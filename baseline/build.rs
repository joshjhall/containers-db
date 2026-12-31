//! Generate `$OUT_DIR/templates.rs` and `$OUT_DIR/platform.rs`: one
//! `(relative path, bytes)` table per tree (`templates/`, `platform/`), so a
//! consumer that pins this crate by git rev carries both inside its own binary
//! and needs no checkout at run time. Paths use `/` separators and are sorted,
//! so each table is identical across platforms and builds. The trees get
//! separate tables so a template path and a platform path can never collide.

use std::path::Path;

#[path = "walk.rs"]
mod walk;

/// The embedded trees, as `(directory under the crate, generated file)`.
const TREES: &[(&str, &str)] = &[("templates", "templates.rs"), ("platform", "platform.rs")];

fn main() {
    let manifest_dir =
        std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR is always set by cargo");
    let out_dir = std::env::var("OUT_DIR").expect("OUT_DIR is always set by cargo");
    for (dir, out_file) in TREES {
        let root = Path::new(&manifest_dir).join(dir);
        let table = walk::embed_table(&root, &mut std::io::stdout());
        std::fs::write(Path::new(&out_dir).join(out_file), table)
            .unwrap_or_else(|e| panic!("failed to write {out_file}: {e}"));
    }
}
