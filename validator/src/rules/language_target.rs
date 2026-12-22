//! Rule 8: a tool's `language_target` resolves to a language, and every
//! version of the tool declares which versions of it are compatible.

use std::path::Path;

use super::{Diagnostic, VersionRequires, relative_path};
use crate::catalog::Catalog;

/// `only` limits the version check to the file being validated, and skips
/// the index checks, which belong to the full walk.
pub(super) fn check(
    repo_root: &Path,
    catalog: &Catalog,
    docs: &[VersionRequires],
    only: Option<&Path>,
    out: &mut Vec<Diagnostic>,
) {
    if only.is_none() {
        for meta in catalog.iter() {
            let Some(target) = &meta.language_target else {
                continue;
            };
            // Version files are matched by directory. Under another id they
            // would find no target, and go unchecked without a word.
            let dir = meta.source.parent().and_then(Path::file_name);
            if dir.is_some_and(|dir| dir != meta.id.as_str()) {
                out.push(Diagnostic {
                    origin: relative_path(repo_root, &meta.source),
                    pointer: "/id".to_string(),
                    message: format!("id `{}` differs from its directory name", meta.id),
                });
            }
            let problem = match catalog.get(target) {
                None => format!("references unknown tool id \"{target}\""),
                Some(t) if t.kind != "language" => {
                    format!("`{target}` is kind `{}`, not `language`", t.kind)
                }
                Some(_) => continue,
            };
            out.push(Diagnostic {
                origin: relative_path(repo_root, &meta.source),
                pointer: "/language_target/tool".to_string(),
                message: problem,
            });
        }
    }

    for doc in docs {
        let Some(target) = catalog
            .get(&doc.tool)
            .and_then(|meta| meta.language_target.as_ref())
        else {
            continue;
        };
        // `platforms` is no exception: the picker knows no host, so it applies
        // a narrowed edge everywhere.
        let constrained = doc.requires.iter().any(|dep| {
            dep.tool == *target
                && dep.required != Some(false)
                && (dep.version.is_some() || dep.version_constraint.is_some())
        });
        if !constrained {
            out.push(Diagnostic {
                origin: doc.origin.clone(),
                pointer: "/requires".to_string(),
                message: format!(
                    "`{}` targets language `{target}`, so this version needs a required `requires[]` edge on it with a `version` or `version_constraint`",
                    doc.tool,
                ),
            });
        }
    }
}
