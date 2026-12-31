//! The forward scan: fetch one tool's upstream, pick what is new, vet it, and
//! build the [`Plan`] that adds it.

use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;

use chrono::{DateTime, NaiveDate, Utc};
use containers_common::version::{Version, VersionStyle};
use serde_json::Value;

use crate::activity::compute_tier;
use crate::adapter::{Adapter, NewestBy, ToolIndex, UpstreamVersion};
use crate::stage::{self, Activity, Kind, Plan};
use crate::{Mode, Scanned, apply_with_failure_reporting, pin, score_str};

/// Scan one tool and act on the result. Versions refused during vetting are
/// reported as a failure of their own, after the versions that passed have
/// been applied. Returns `true` when everything succeeded.
pub(crate) async fn scan_and_apply(
    repo_root: &Path,
    tool_id: &str,
    adapter: Arc<dyn Adapter>,
    mut mode: Mode<'_>,
    now: DateTime<Utc>,
) -> bool {
    let (scanned, refused) = match scan_one(repo_root, tool_id, adapter, now).await {
        Ok((scanned, refused)) => (Ok(scanned), refused),
        Err(e) => (Err(e), None),
    };
    let applied = apply_with_failure_reporting(repo_root, tool_id, scanned, mode.reborrow(), now);
    let Some(refused) = refused else {
        return applied;
    };
    let refused = Err(anyhow::anyhow!(refused));
    apply_with_failure_reporting(repo_root, tool_id, refused, mode, now) && applied
}

/// Fetch upstream for `tool_id` and build the [`Plan`] that would add its
/// new versions, plus a report of any it refused. Writes nothing: the
/// caller's [`Mode`] decides what happens to the plan.
pub(crate) async fn scan_one(
    repo_root: &Path,
    tool_id: &str,
    adapter: Arc<dyn Adapter>,
    now: DateTime<Utc>,
) -> anyhow::Result<(Scanned, Option<String>)> {
    let index_path = repo_root.join("tools").join(tool_id).join("index.json");
    let index = ToolIndex::from_path(&index_path)?;

    let result = adapter.fetch(&index).await?;
    let (score, cadence_days) = compute_tier(&result.signals, result.source_archived, now);

    let new_versions = match adapter.newest_by() {
        NewestBy::ReleaseDate => {
            let cutoff = newest_release_date(repo_root, &index)?;
            newer_by_date(&index, &result.upstream_versions, cutoff)
        }
        NewestBy::Version => newer_by_version(&index, &result.upstream_versions)?,
    };

    if new_versions.is_empty() {
        println!(
            "scanner: {tool_id}: no new versions (score={}, cadence={cadence_days}d)",
            score_str(score)
        );
        return Ok((Scanned::NoChange, None));
    }

    let kind = Kind::Scan {
        date: now.date_naive(),
    };
    let vetted = pin::vet(repo_root, &index, &kind, adapter.as_ref(), new_versions).await?;
    let refused = (!vetted.rejected.is_empty()).then(|| vetted.rejection_text());
    if vetted.releases.is_empty() {
        return Ok((Scanned::NoChange, refused));
    }
    let (releases, pins) = (vetted.releases, vetted.pins);
    let activity = Activity {
        score,
        cadence_days,
        signals: result.signals,
        default_version: result.default_version,
    };
    let files = stage::render_files(repo_root, tool_id, &kind, &releases, &pins, &activity, now)?;
    let plan = Plan {
        tool_id: tool_id.to_string(),
        kind,
        new_versions: releases.iter().map(|v| v.version.clone()).collect(),
        releases,
        pins,
        now,
        activity,
        files,
    };
    Ok((Scanned::Plan(Box::new(plan)), refused))
}

/// The last listed version's `released` date: the high-water mark for
/// [`newer_by_date`]. Without it, every release the upstream has ever
/// published that predates the catalog's first backfilled version would be
/// flagged as "new".
fn newest_release_date(repo_root: &Path, index: &ToolIndex) -> anyhow::Result<Option<NaiveDate>> {
    let tool_id = &index.id;
    let newest = index.available_versions().pop().ok_or_else(|| {
        anyhow::anyhow!("tool `{tool_id}` has no existing versions to template from")
    })?;
    let template = stage::read_template(&repo_root.join("tools").join(tool_id), &newest)?;
    Ok(template
        .get("released")
        .and_then(Value::as_str)
        .and_then(|s| NaiveDate::parse_from_str(s, "%Y-%m-%d").ok()))
}

fn newer_by_date(
    index: &ToolIndex,
    upstream: &[UpstreamVersion],
    cutoff: Option<NaiveDate>,
) -> Vec<UpstreamVersion> {
    let existing: HashSet<String> = index.available_versions().into_iter().collect();
    let mut new_ones: Vec<UpstreamVersion> = upstream
        .iter()
        .filter(|v| !existing.contains(&v.version))
        .filter(|v| match cutoff {
            // Strictly newer than the latest cataloged release date.
            // Equal dates are excluded — same-day re-publishes are
            // almost always already-cataloged versions.
            Some(c) => v.released_at.date_naive() > c,
            None => true,
        })
        .cloned()
        .collect();
    new_ones.sort_by_key(|v| v.released_at);
    new_ones
}

/// Upstream releases above every cataloged version, ascending. Semver order,
/// so `0.1.0-alpha.33` is above `0.1.0-alpha.9` and below `0.1.0`.
fn newer_by_version(
    index: &ToolIndex,
    upstream: &[UpstreamVersion],
) -> anyhow::Result<Vec<UpstreamVersion>> {
    let parse = |v: &str| {
        Version::parse(v, VersionStyle::Semver)
            .map_err(|e| anyhow::anyhow!("tool `{}`: version {v:?}: {e}", index.id))
    };
    let newest = index
        .available_versions()
        .iter()
        .map(|v| parse(v))
        .collect::<anyhow::Result<Vec<_>>>()?
        .into_iter()
        .max()
        .ok_or_else(|| {
            anyhow::anyhow!(
                "tool `{}` has no existing versions to template from",
                index.id
            )
        })?;
    let mut new_ones = Vec::new();
    for release in upstream {
        let version = parse(&release.version)?;
        if version > newest {
            new_ones.push((version, release.clone()));
        }
    }
    new_ones.sort_by(|a, b| a.0.cmp(&b.0));
    new_ones.dedup_by(|a, b| a.0 == b.0);
    Ok(new_ones.into_iter().map(|(_, r)| r).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    use chrono::TimeZone;
    use serde_json::json;

    fn at(year: i32, month: u32, day: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(year, month, day, 0, 0, 0).unwrap()
    }

    fn make_index() -> ToolIndex {
        ToolIndex {
            id: "rust".to_string(),
            source_repo: None,
            raw: json!({
                "available": [
                    { "version": "1.93.0" },
                    { "version": "1.94.0" },
                    { "version": "1.95.0" }
                ]
            }),
            path: PathBuf::from("/tmp/index.json"),
        }
    }

    #[test]
    fn newer_by_date_skips_existing_and_sorts_by_release_date() {
        let upstream = vec![
            UpstreamVersion {
                version: "1.95.0".to_string(),
                released_at: at(2026, 4, 16),
                channel: "stable".to_string(),
            },
            UpstreamVersion {
                version: "1.96.0".to_string(),
                released_at: at(2026, 5, 28),
                channel: "stable".to_string(),
            },
            UpstreamVersion {
                version: "1.95.1".to_string(),
                released_at: at(2026, 4, 30),
                channel: "stable".to_string(),
            },
        ];
        let new = newer_by_date(&make_index(), &upstream, None);
        let ids: Vec<&str> = new.iter().map(|v| v.version.as_str()).collect();
        assert_eq!(ids, vec!["1.95.1", "1.96.0"]);
    }

    #[test]
    fn newer_by_date_applies_release_date_cutoff() {
        // Regression test for the live dry-run finding: upstream lists
        // every version it ever shipped, and without a cutoff the
        // scanner would treat every pre-Jan-2026 release as "new".
        // Cutoff = latest cataloged release date; entries on or before
        // the cutoff are filtered out.
        let cutoff = NaiveDate::from_ymd_opt(2026, 4, 16).unwrap();
        let upstream = vec![
            UpstreamVersion {
                version: "1.30.0".to_string(),
                released_at: at(2018, 10, 25),
                channel: "stable".to_string(),
            },
            UpstreamVersion {
                version: "1.94.5".to_string(),
                released_at: at(2026, 4, 17),
                channel: "stable".to_string(),
            },
            UpstreamVersion {
                version: "1.96.0".to_string(),
                released_at: at(2026, 5, 28),
                channel: "stable".to_string(),
            },
        ];
        let new = newer_by_date(&make_index(), &upstream, Some(cutoff));
        let ids: Vec<&str> = new.iter().map(|v| v.version.as_str()).collect();
        assert_eq!(ids, vec!["1.94.5", "1.96.0"]);
    }

    fn versions(index: &[&str], upstream: &[&str]) -> Vec<String> {
        let available: Vec<Value> = index.iter().map(|v| json!({ "version": v })).collect();
        let index = ToolIndex {
            raw: json!({ "available": available }),
            ..make_index()
        };
        // All on one day: order must come from the version alone.
        let upstream: Vec<UpstreamVersion> = upstream
            .iter()
            .map(|v| UpstreamVersion {
                version: v.to_string(),
                released_at: at(2026, 1, 1),
                channel: "stable".into(),
            })
            .collect();
        newer_by_version(&index, &upstream)
            .unwrap()
            .into_iter()
            .map(|v| v.version)
            .collect()
    }

    #[test]
    fn newer_by_version_ignores_dates_and_sorts_numerically() {
        assert_eq!(
            versions(
                &["1.9.0", "1.8.0"],
                &["1.10.0", "1.9.1", "1.9.0", "1.8.5", "1.10.0"]
            ),
            ["1.9.1", "1.10.0"]
        );
    }

    #[test]
    fn newer_by_version_orders_prereleases_below_their_release() {
        assert_eq!(
            versions(
                &["0.1.0-alpha.9"],
                &["0.1.0", "0.1.0-alpha.33", "0.1.0-alpha.8"]
            ),
            ["0.1.0-alpha.33", "0.1.0"]
        );
        assert!(versions(&["0.1.0"], &["0.1.0-alpha.33"]).is_empty());
    }

    use crate::adapter::AdapterResult;
    use crate::pin::{MethodPins, Refused, Tier2Method};
    use crate::stage::Manifest;

    /// Offers `releases`, refuses to pin the versions in `refuse`, and fails
    /// outright on `broken`.
    struct Stub {
        releases: Vec<&'static str>,
        refuse: Vec<&'static str>,
        broken: Option<&'static str>,
    }

    #[async_trait::async_trait]
    impl Adapter for Stub {
        async fn fetch(&self, _: &ToolIndex) -> anyhow::Result<AdapterResult> {
            let release = |v: &&str| UpstreamVersion {
                version: v.to_string(),
                released_at: at(2026, 5, 1),
                channel: "stable".into(),
            };
            Ok(AdapterResult {
                upstream_versions: self.releases.iter().map(release).collect(),
                signals: Default::default(),
                source_archived: false,
                default_version: None,
            })
        }
        fn newest_by(&self) -> NewestBy {
            NewestBy::Version
        }
        async fn pin(
            &self,
            _: &ToolIndex,
            version: &str,
            methods: &[Tier2Method],
        ) -> anyhow::Result<MethodPins> {
            if self.refuse.contains(&version) {
                return Err(Refused(format!("just {version} amd64: hash mismatch")).into());
            }
            anyhow::ensure!(self.broken != Some(version), "timed out");
            let pin = |m: &Tier2Method| (m.name.clone(), "a".repeat(64));
            Ok(methods.iter().map(pin).collect())
        }
    }

    fn tier2_catalog() -> tempfile::TempDir {
        tier2_catalog_with("sha256")
    }

    fn tier2_catalog_with(algorithm: &str) -> tempfile::TempDir {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("tools/just");
        std::fs::create_dir_all(dir.join("versions")).unwrap();
        let index = json!({
            "id": "just", "default_version": "1.0.0", "available": [{ "version": "1.0.0" }],
        });
        // No `released`, like the baseline tools' entries.
        let version = json!({
            "version": "1.0.0",
            "install_methods": [{
                "name": "x", "platform": { "arch": ["amd64"] },
                "source_url_template": "https://x/1.0.0",
                "verification": { "tier": 2, "algorithm": algorithm, "pinned_checksum": "00" },
            }],
        });
        std::fs::write(dir.join("index.json"), index.to_string()).unwrap();
        std::fs::write(dir.join("versions/1.0.0.json"), version.to_string()).unwrap();
        tmp
    }

    async fn scan(stub: Stub) -> anyhow::Result<(Scanned, Option<String>)> {
        let tmp = tier2_catalog();
        scan_one(tmp.path(), "just", Arc::new(stub), at(2026, 6, 1)).await
    }

    #[tokio::test]
    async fn a_refused_version_is_reported_and_the_others_still_ship() {
        let (scanned, refused) = scan(Stub {
            releases: vec!["0.9.0", "1.0.0", "1.1.0", "1.2.0", "1.3.0"],
            refuse: vec!["1.2.0"],
            broken: None,
        })
        .await
        .unwrap();
        let Scanned::Plan(plan) = scanned else {
            panic!("expected a plan");
        };
        plan.check().unwrap();
        assert_eq!(plan.new_versions, ["1.1.0", "1.3.0"]);
        let index = plan.files.last().unwrap();
        let index: Value = serde_json::from_str(&index.contents).unwrap();
        assert_eq!(index["default_version"], "1.0.0", "never moved by a scan");
        assert_eq!(
            refused.as_deref(),
            Some("refused 1 version(s):\njust 1.2.0 amd64: hash mismatch")
        );
    }

    #[tokio::test]
    async fn an_unavailable_artifact_fails_the_tool_instead_of_skipping_a_version() {
        // Skipping it would lose it: once 1.2.0 is cataloged, 1.1.0 is old.
        let err = scan(Stub {
            releases: vec!["1.1.0", "1.2.0"],
            refuse: vec![],
            broken: Some("1.1.0"),
        })
        .await
        .unwrap_err();
        assert_eq!(err.to_string(), "timed out");
    }

    #[tokio::test]
    async fn refusals_are_staged_as_a_failure() {
        let tmp = tier2_catalog();
        let stub = Stub {
            releases: vec!["1.1.0"],
            refuse: vec!["1.1.0"],
            broken: None,
        };
        let mut manifest = Manifest::new("abc".into());
        let mode = Mode::Stage(&mut manifest);
        let ok = scan_and_apply(tmp.path(), "just", Arc::new(stub), mode, at(2026, 6, 1)).await;
        assert!(!ok, "a refusal must turn the run red");
        assert!(manifest.plans.is_empty());
        assert_eq!(manifest.failures.len(), 1);
        assert!(manifest.failures[0].error.contains("hash mismatch"));
    }

    /// Both halves reach the manifest. The template depends on a tool that
    /// doesn't exist, so the plan fails its rule check. That failure naming
    /// 1.2.0 shows the plan was applied, without needing git or ajv.
    #[tokio::test]
    async fn a_refusal_does_not_stop_the_other_versions_being_applied() {
        let tmp = tier2_catalog();
        let template = tmp.path().join("tools/just/versions/1.0.0.json");
        let mut broken: Value = serde_json::from_slice(&std::fs::read(&template).unwrap()).unwrap();
        broken["install_methods"][0]["dependencies"] = json!([{ "tool": "ghost" }]);
        std::fs::write(&template, broken.to_string()).unwrap();
        let stub = Stub {
            releases: vec!["1.1.0", "1.2.0"],
            refuse: vec!["1.1.0"],
            broken: None,
        };
        let mut manifest = Manifest::new("abc".into());
        let mode = Mode::Stage(&mut manifest);
        let ok = scan_and_apply(tmp.path(), "just", Arc::new(stub), mode, at(2026, 6, 1)).await;
        assert!(!ok);
        let [applied, refused] = manifest.failures.as_slice() else {
            panic!("expected two failures, got {:?}", manifest.failures);
        };
        assert!(
            applied.error.contains("ghost") && applied.error.contains("1.2.0"),
            "{}",
            applied.error
        );
        assert_eq!(
            refused.error,
            "refused 1 version(s):\njust 1.1.0 amd64: hash mismatch"
        );
    }

    #[test]
    fn newer_by_version_names_a_version_it_cannot_order() {
        let index = ToolIndex {
            raw: json!({ "available": [{ "version": "nightly" }] }),
            ..make_index()
        };
        let err = newer_by_version(&index, &[]).unwrap_err().to_string();
        let expected = format!("tool `{}`: version \"nightly\": ", index.id);
        assert!(err.starts_with(&expected), "{err}");
    }

    #[tokio::test]
    async fn an_unpinnable_template_is_reported_as_a_refusal() {
        let tmp = tier2_catalog_with("sha512");
        let stub = Stub {
            releases: vec!["1.1.0"],
            refuse: vec![],
            broken: None,
        };
        let (scanned, refused) = scan_one(tmp.path(), "just", Arc::new(stub), at(2026, 6, 1))
            .await
            .unwrap();
        assert!(matches!(scanned, Scanned::NoChange));
        assert_eq!(
            refused.as_deref(),
            Some(
                "refused 1 version(s):\njust 1.1.0: x: cannot pin algorithm \"sha512\", only sha256"
            )
        );
    }

    /// [`Stub`] with the default ordering, as go, node and rust have.
    struct ByDate(Vec<UpstreamVersion>);

    #[async_trait::async_trait]
    impl Adapter for ByDate {
        async fn fetch(&self, _: &ToolIndex) -> anyhow::Result<AdapterResult> {
            Ok(AdapterResult {
                upstream_versions: self.0.clone(),
                signals: Default::default(),
                source_archived: false,
                default_version: None,
            })
        }
    }

    #[tokio::test]
    async fn a_scan_by_date_starts_from_the_last_cataloged_release() {
        let tmp = tier2_catalog();
        let file = json!({ "version": "1.0.0", "released": "2026-03-01" });
        let path = tmp.path().join("tools/just/versions/1.0.0.json");
        std::fs::write(path, file.to_string()).unwrap();
        let release = |version: &str, month, day| UpstreamVersion {
            version: version.into(),
            released_at: at(2026, month, day),
            channel: "stable".into(),
        };
        // 0.9.1 is a later patch to an older line; 1.0.1 came the same day.
        let adapter = ByDate(vec![
            release("0.8.0", 1, 1),
            release("1.0.1", 3, 1),
            release("1.1.0", 5, 1),
            release("0.9.1", 4, 1),
        ]);
        let (scanned, refused) = scan_one(tmp.path(), "just", Arc::new(adapter), at(2026, 6, 1))
            .await
            .unwrap();
        let Scanned::Plan(plan) = scanned else {
            panic!("expected a plan");
        };
        assert_eq!(plan.new_versions, ["0.9.1", "1.1.0"]);
        assert_eq!(refused, None);
    }
}
