//! Rule 6: the catalog's `requires[]` edges are satisfiable together.

use std::collections::BTreeMap;

use containers_common::version::{Constraint, VersionStyle};

use super::{Diagnostic, VersionRequires};
use crate::catalog::Catalog;

/// What one version file asks of a target: its own edges, intersected.
struct Demand {
    constraint: Constraint,
    summary: String,
}

pub(super) fn check(catalog: &Catalog, docs: &[VersionRequires], out: &mut Vec<Diagnostic>) {
    let targets: BTreeMap<&str, VersionStyle> = docs
        .iter()
        .flat_map(|doc| &doc.requires)
        // Rule 1 already reported an unknown target.
        .filter_map(|dep| Some((dep.tool.as_str(), catalog.get(&dep.tool)?.version_style)))
        .collect();
    for (target, style) in targets {
        check_target(target, style, docs, out);
    }
}

fn check_target(
    target: &str,
    style: VersionStyle,
    docs: &[VersionRequires],
    out: &mut Vec<Diagnostic>,
) {
    // Consuming tool -> the demand of each of its versions. `None` is a
    // version that accepts anything, which satisfies the tool outright.
    let mut consumers: BTreeMap<&str, Vec<Option<Demand>>> = BTreeMap::new();
    let mut unsatisfiable = |edges: &str| {
        out.push(Diagnostic {
            origin: "[catalog-wide]".to_string(),
            pointer: String::new(),
            message: format!("requires[] intersection on `{target}` is unsatisfiable — {edges}"),
        });
    };

    for doc in docs {
        match demand(doc, target, style) {
            Ok(demand) => consumers.entry(&doc.tool).or_default().push(demand),
            Err(Conflict::Disjoint(edges)) => return unsatisfiable(&edges),
            // Rule 4 already reported it; skip to avoid duplicate noise.
            Err(Conflict::Unparseable) => return,
        }
    }

    let choices: Vec<Vec<Demand>> = consumers
        .into_values()
        .filter_map(|demands| demands.into_iter().collect::<Option<Vec<_>>>())
        .map(|mut demands| {
            // Releases mostly repeat their neighbours' range. Dropping the
            // repeats keeps the search small.
            let mut seen = Vec::new();
            demands.retain(|d| {
                let text = d.constraint.to_string();
                let new = !seen.contains(&text);
                seen.push(text);
                new
            });
            demands
        })
        .collect();

    if !satisfiable(&Constraint::Any, &choices) {
        let edges: Vec<&str> = choices
            .iter()
            .flatten()
            .map(|d| d.summary.as_str())
            .collect();
        unsatisfiable(&edges.join("; "));
    }
}

enum Conflict {
    Disjoint(String),
    Unparseable,
}

/// Intersects every pin and range `doc` places on `target`. `Ok(None)` when
/// it places none.
fn demand(
    doc: &VersionRequires,
    target: &str,
    style: VersionStyle,
) -> Result<Option<Demand>, Conflict> {
    let edges: Vec<(usize, &str)> = doc
        .requires
        .iter()
        .enumerate()
        .filter(|(_, dep)| dep.tool == target)
        // A pin is a bare literal, which parses as an exact match.
        .flat_map(|(idx, dep)| {
            [&dep.version, &dep.version_constraint]
                .into_iter()
                .flatten()
                .map(move |text| (idx, text.as_str()))
        })
        .collect();
    if edges.is_empty() {
        return Ok(None);
    }
    let summary = edges
        .iter()
        .map(|(idx, c)| format!("{}:/requires/{idx} ({c})", doc.origin))
        .collect::<Vec<_>>()
        .join("; ");

    let mut constraint = Constraint::Any;
    for (_, text) in edges {
        let parsed = Constraint::parse(text, style).map_err(|_| Conflict::Unparseable)?;
        constraint = match constraint.intersect(&parsed) {
            Ok(next) => next,
            Err(_) => return Err(Conflict::Disjoint(summary)),
        };
    }
    Ok(Some(Demand {
        constraint,
        summary,
    }))
}

/// Whether one demand can be picked from every entry of `choices` such that
/// all of them, and `so_far`, still intersect.
fn satisfiable(so_far: &Constraint, choices: &[Vec<Demand>]) -> bool {
    let Some((first, rest)) = choices.split_first() else {
        return true;
    };
    first.iter().any(|demand| {
        so_far
            .intersect(&demand.constraint)
            .is_ok_and(|next| satisfiable(&next, rest))
    })
}
