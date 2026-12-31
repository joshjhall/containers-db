//! Rule 6: the catalog's `requires[]` edges are satisfiable together.

use std::collections::{BTreeMap, BTreeSet};

use containers_common::version::{Constraint, Version, VersionError, VersionStyle};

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

    if !satisfiable(&choices) {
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

type Parse = fn(&str, VersionStyle) -> Result<Constraint, VersionError>;

/// The constraint a pin amounts to. Goes through `Version::parse`, as rule 4
/// does: an opaque literal such as `3.1~rc1` is no valid expression.
fn exact(pin: &str, style: VersionStyle) -> Result<Constraint, VersionError> {
    match Version::parse(pin, style)? {
        Version::Semver(v) => Constraint::parse(&format!("={v}"), style),
        Version::Calver(parts) => Ok(Constraint::CalverExact(parts)),
        Version::Opaque(text) => Ok(Constraint::OpaqueExact(text)),
    }
}

/// Intersects every pin and range `doc` places on `target`, whatever their
/// `platforms`. `Ok(None)` when it places none.
fn demand(
    doc: &VersionRequires,
    target: &str,
    style: VersionStyle,
) -> Result<Option<Demand>, Conflict> {
    let edges: Vec<(usize, &str, Parse)> = doc
        .requires
        .iter()
        .enumerate()
        .filter(|(_, dep)| dep.tool == target)
        .flat_map(|(idx, dep)| {
            let pin = dep.version.as_deref().map(|v| (idx, v, exact as Parse));
            let range = dep.version_constraint.as_deref();
            pin.into_iter()
                .chain(range.map(|c| (idx, c, Constraint::parse as Parse)))
        })
        .collect();
    if edges.is_empty() {
        return Ok(None);
    }
    let summary = edges
        .iter()
        .map(|(idx, c, _)| format!("{}:/requires/{idx} ({c})", doc.origin))
        .collect::<Vec<_>>()
        .join("; ");

    let mut constraint = Constraint::Any;
    for (_, text, parse) in edges {
        let parsed = parse(text, style).map_err(|_| Conflict::Unparseable)?;
        constraint = match constraint.intersect(&parsed) {
            Ok(next) => next,
            Err(_) => return Err(Conflict::Disjoint(summary)),
        };
    }
    // `Any` hands back a lone range unchecked, even one like `>=3.0, <1.0`.
    // Intersecting it with itself is what tests it for emptiness.
    if constraint.intersect(&constraint).is_err() {
        return Err(Conflict::Disjoint(summary));
    }
    Ok(Some(Demand {
        constraint,
        summary,
    }))
}

/// Whether one demand can be picked from every entry of `choices` such that
/// all of them intersect.
///
/// A constraint is an interval of versions, and intervals that overlap
/// pairwise all overlap at once. What a set of picks still allows is therefore
/// the demands that overlap each pick, and sets that allow the same demands
/// are interchangeable. Keeping one of each bounds the search by the number of
/// distinct intersections, at most quadratic in the number of demands.
///
/// Semver lets a range match a pre-release only if one of its bounds names a
/// pre-release of the same version, and intersecting pools those bounds. That
/// can only add matches, so two demands that conflict here share no version
/// that each accepts alone, and a third demand cannot reconcile them.
fn satisfiable(choices: &[Vec<Demand>]) -> bool {
    let demands: Vec<&Constraint> = choices.iter().flatten().map(|d| &d.constraint).collect();
    let overlaps: Vec<Vec<bool>> = demands
        .iter()
        .map(|a| demands.iter().map(|b| a.intersect(b).is_ok()).collect())
        .collect();

    let mut reachable = BTreeSet::from([vec![true; demands.len()]]);
    let mut start = 0;
    for choice in choices {
        let picks = start..start + choice.len();
        start = picks.end;
        reachable = reachable
            .iter()
            .flat_map(|allowed| {
                picks.clone().filter(|&pick| allowed[pick]).map(|pick| {
                    let row = &overlaps[pick];
                    allowed.iter().zip(row).map(|(a, b)| *a && *b).collect()
                })
            })
            .collect();
    }
    !reachable.is_empty()
}
