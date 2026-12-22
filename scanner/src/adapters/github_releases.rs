//! Generic GitHub-releases adapter, driven by a tool's `source_repo` and a
//! per-tool [`Policy`]. Also vets the tool's Tier 2 checksums.
//!
//! **Scan.** The same three calls as the rust adapter (repo, releases,
//! advisories). Tags must be `X.Y.Z` or `vX.Y.Z`, with a pre-release suffix
//! only where the policy allows it, so side tags such as taplo's
//! `release-taplo-cli-0.9.0` are skipped. It never chooses a
//! `default_version`: moving a default is a separate, reviewed step.
//!
//! **Vetting.** Each artifact is downloaded and hashed, and every statement
//! about it must agree with that hash: the publisher's checksum files and the
//! digest GitHub computed at upload. [`Evidence`] says which statement a tool
//! must have; a version without it is refused rather than trusted on first
//! use. Artifacts are only hashed, never stored or run.

use async_trait::async_trait;
use chrono::{Duration, Utc};
use containers_common::version::{Version, VersionStyle};
use serde::Deserialize;

use crate::activity::ActivitySignals;
use crate::adapter::{Adapter, AdapterResult, NewestBy, ToolIndex, UpstreamVersion};
use crate::adapters::rust::{
    GhAdvisory, GhRelease, GhRepo, is_strict_semver, parse_github_url, strip_v,
};
use crate::adapters::{DEFAULT_REQUEST_TIMEOUT, StatusError, TlsRoots, github_get, http_client};
use crate::pin::{Downloader, MethodPins, Refused, Tier2Method, is_sha256};

const DEFAULT_API_BASE: &str = "https://api.github.com";
const GITHUB: &str = "https://github.com";

/// The statement about an artifact's hash a tool must have. Any other
/// statement that happens to exist is checked too.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Evidence {
    /// The publisher ships a checksum file. One going missing is suspicious,
    /// so it refuses the version.
    Publisher,
    /// The publisher ships none, so GitHub's asset digest is required.
    GithubDigest,
    /// Neither exists (GitHub's generated source archives). The pin is only
    /// the hash of what was downloaded, and the scan PR says so.
    HashOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Policy {
    pub evidence: Evidence,
    /// Whether pre-releases are cataloged.
    pub prereleases: bool,
}

impl Policy {
    /// Whether `version` has a form this policy catalogs: `X.Y.Z`, or with a
    /// pre-release suffix where those are allowed.
    pub fn catalogs(&self, version: &str) -> bool {
        // The scan orders versions as semver and errors on one it can't
        // read, so a single odd one would block the whole tool.
        if Version::parse(version, VersionStyle::Semver).is_err() {
            return false;
        }
        let plain = |c: char| c.is_ascii_alphanumeric() || c == '.' || c == '-';
        is_strict_semver(version)
            || (self.prereleases
                && version.split_once('-').is_some_and(|(core, suffix)| {
                    is_strict_semver(core) && suffix.chars().all(plain)
                }))
    }
}

const fn stable(evidence: Evidence) -> Policy {
    Policy {
        evidence,
        prereleases: false,
    }
}

/// The tools this adapter serves.
pub const TOOLS: &[(&str, Policy)] = &[
    ("actionlint", stable(Evidence::Publisher)),
    ("bats", stable(Evidence::HashOnly)),
    (
        "conform",
        // Every conform release is an alpha.
        Policy {
            evidence: Evidence::Publisher,
            prereleases: true,
        },
    ),
    ("dprint", stable(Evidence::Publisher)),
    ("gitleaks", stable(Evidence::Publisher)),
    ("just", stable(Evidence::Publisher)),
    ("lefthook", stable(Evidence::Publisher)),
    ("rumdl", stable(Evidence::Publisher)),
    ("shellcheck", stable(Evidence::GithubDigest)),
    ("shfmt", stable(Evidence::GithubDigest)),
    ("taplo", stable(Evidence::GithubDigest)),
    ("typos", stable(Evidence::GithubDigest)),
    ("uv", stable(Evidence::Publisher)),
];

/// `tool_id`'s policy, if [`GithubReleasesAdapter`] scans it.
pub fn policy_for(tool_id: &str) -> Option<Policy> {
    let entry = TOOLS.iter().find(|(id, _)| *id == tool_id);
    entry.map(|(_, policy)| *policy)
}

/// Whether `tool_id`'s pins have nothing to be checked against.
pub fn is_hash_only(tool_id: &str) -> bool {
    policy_for(tool_id).is_some_and(|p| p.evidence == Evidence::HashOnly)
}

pub struct GithubReleasesAdapter {
    client: reqwest::Client,
    downloader: Downloader,
    policy: Policy,
    api_base: String,
    /// Where `https://github.com` downloads go; only tests change it.
    download_base: String,
}

impl GithubReleasesAdapter {
    pub fn new(policy: Policy) -> anyhow::Result<Self> {
        Self::build(policy, DEFAULT_API_BASE, GITHUB, TlsRoots::System)
    }

    /// An adapter whose API calls and downloads both go to `base`, for
    /// `wiremock` tests. Trusts no TLS roots (see `RustAdapter`).
    pub fn with_base(policy: Policy, base: &str) -> anyhow::Result<Self> {
        Self::build(policy, base, base, TlsRoots::None)
    }

    fn build(policy: Policy, api: &str, download: &str, roots: TlsRoots) -> anyhow::Result<Self> {
        Ok(Self {
            client: http_client(DEFAULT_REQUEST_TIMEOUT, roots)?,
            downloader: Downloader::new(roots)?,
            policy,
            api_base: api.to_string(),
            download_base: download.to_string(),
        })
    }

    async fn api<T: serde::de::DeserializeOwned>(&self, path: &str) -> anyhow::Result<T> {
        let token = std::env::var("GITHUB_TOKEN").ok();
        let url = format!("{}{path}", self.api_base);
        github_get(&self.client, &url, token.as_deref()).await
    }

    /// The version `tag` names, if the policy catalogs it.
    fn version_of<'a>(&self, tag: &'a str, flagged_prerelease: bool) -> Option<&'a str> {
        let version = strip_v(tag);
        let wanted = self.policy.prereleases || !flagged_prerelease;
        (wanted && self.policy.catalogs(version)).then_some(version)
    }

    /// Everything upstream states about `asset`'s sha256, as (source, hash).
    async fn statements(
        &self,
        release: &Release,
        asset: &str,
        release_url: &str,
    ) -> anyhow::Result<Vec<(String, String)>> {
        let mut out = Vec::new();
        let digest = release
            .assets
            .iter()
            .find(|a| a.name == asset)
            .ok_or_else(|| Refused(format!("release has no asset {asset}")))?
            .digest
            .as_deref()
            .and_then(|d| d.strip_prefix("sha256:"));
        match digest {
            Some(hash) => out.push(("GitHub's asset digest".to_string(), hash.to_lowercase())),
            None if self.policy.evidence == Evidence::GithubDigest => {
                return Err(Refused(format!(
                    "GitHub reports no sha256 digest for {asset}, which this tool requires"
                ))
                .into());
            }
            None => {}
        }
        let sidecar = format!("{asset}.sha256");
        let mut published = false;
        for file in &release.assets {
            let is_sidecar = file.name == sidecar;
            if !is_sidecar && !is_manifest(&file.name) {
                continue;
            }
            let url = format!("{release_url}/{}", file.name);
            let text = self.downloader.text(&url).await?;
            let hashes = hashes_for(&text, asset, is_sidecar);
            if hashes.is_empty() {
                return Err(Refused(format!("{} has no sha256 for {asset}", file.name)).into());
            }
            published = true;
            out.extend(hashes.into_iter().map(|h| (file.name.clone(), h)));
        }
        if !published && self.policy.evidence == Evidence::Publisher {
            return Err(Refused(format!(
                "release has no checksum file covering {asset}, which this tool requires"
            ))
            .into());
        }
        Ok(out)
    }

    /// The vetted sha256 of one install method's artifact.
    async fn vet(&self, owner: &str, repo: &str, method: &Tier2Method) -> anyhow::Result<String> {
        let path = method
            .url
            .strip_prefix(&format!("{GITHUB}/{owner}/{repo}/"))
            .ok_or_else(|| Refused(format!("{} is not in the tool's source_repo", method.url)))?;
        let url = format!("{}/{owner}/{repo}/{path}", self.download_base);
        let asset = path
            .strip_prefix("releases/download/")
            .and_then(|p| p.split_once('/'))
            .filter(|(_, asset)| !asset.is_empty() && !asset.contains('/'));
        let (label, statements) = match asset {
            Some((tag, asset)) => {
                let release: Release = self
                    .api(&format!("/repos/{owner}/{repo}/releases/tags/{tag}"))
                    .await
                    .map_err(|e| {
                        refuse_missing(e, || format!("GitHub has no release tagged {tag}"))
                    })?;
                let release_url = format!(
                    "{}/{owner}/{repo}/releases/download/{tag}",
                    self.download_base
                );
                let found = self.statements(&release, asset, &release_url).await?;
                (asset, found)
            }
            // Not a release asset, so nothing upstream vouches for it.
            None if self.policy.evidence == Evidence::HashOnly => (path, Vec::new()),
            None => {
                return Err(Refused(format!("{} is not a release asset", method.url)).into());
            }
        };
        let actual = match self.downloader.sha256(&url).await {
            // A listed asset that 404s is an outage; a source archive that
            // does has no such tag.
            Err(e) if asset.is_none() => {
                return Err(refuse_missing(e, || format!("GitHub has no {path}")));
            }
            other => other?,
        };
        for (source, stated) in statements {
            if stated != actual {
                return Err(Refused(format!(
                    "{source} says sha256 {stated} but {label} hashes to {actual}"
                ))
                .into());
            }
        }
        Ok(actual)
    }
}

/// Turn a 404 into a refusal; leave any other error alone. The version was
/// listed, so a 404 means it isn't under the tag this tool's URLs use, say for
/// want of a `v`. Retrying can't help, so it must not block other versions.
fn refuse_missing(e: anyhow::Error, reason: impl FnOnce() -> String) -> anyhow::Error {
    match e.downcast_ref::<StatusError>() {
        Some(s) if s.status == reqwest::StatusCode::NOT_FOUND => Refused(reason()).into(),
        _ => e,
    }
}

#[derive(Debug, Deserialize)]
struct Release {
    #[serde(default)]
    assets: Vec<Asset>,
}

#[derive(Debug, Deserialize)]
struct Asset {
    name: String,
    /// `sha256:<hex>`, computed by GitHub at upload. Absent on assets
    /// uploaded before mid-2025.
    #[serde(default)]
    digest: Option<String>,
}

/// A checksum file covering several artifacts, by the names the baseline
/// tools' publishers use. sha512 manifests are deliberately not matched.
fn is_manifest(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    matches!(
        name.as_str(),
        "sha256sums" | "sha256sums.txt" | "sha256sum.txt" | "sha256.sum" | "shasums256.txt"
    ) || name == "checksums.txt"
        || name.ends_with("_checksums.txt")
}

/// Every sha256 `text` states for `asset`, lowercased. Reads `sha256sum`
/// output (`<hash>  <name>`, `<hash> *<name>`); a sidecar may also be a bare
/// hash, since its file name already says what it covers.
fn hashes_for(text: &str, asset: &str, sidecar: bool) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for line in text.lines() {
        let mut words = line.split_whitespace();
        let Some(hash) = words.next().map(str::to_lowercase) else {
            continue;
        };
        let covers = match words.next() {
            Some(name) => name.trim_start_matches('*').trim_start_matches("./") == asset,
            None => sidecar,
        };
        if covers && is_sha256(&hash) && !out.contains(&hash) {
            out.push(hash);
        }
    }
    out
}

fn github_repo(index: &ToolIndex) -> anyhow::Result<(&str, &str)> {
    let source = index
        .source_repo
        .as_deref()
        .ok_or_else(|| anyhow::anyhow!("tool `{}` has no source_repo", index.id))?;
    parse_github_url(source).ok_or_else(|| {
        anyhow::anyhow!(
            "tool `{}` source_repo `{source}` is not a GitHub URL",
            index.id
        )
    })
}

#[async_trait]
impl Adapter for GithubReleasesAdapter {
    async fn fetch(&self, index: &ToolIndex) -> anyhow::Result<AdapterResult> {
        let (owner, repo) = github_repo(index)?;
        let base = format!("/repos/{owner}/{repo}");
        let meta: GhRepo = self.api(&base).await?;
        let releases: Vec<GhRelease> = self.api(&format!("{base}/releases?per_page=100")).await?;
        let advisories: Vec<GhAdvisory> = self
            .api(&format!(
                "{base}/security-advisories?state=published&per_page=100"
            ))
            .await?;

        let upstream_versions: Vec<UpstreamVersion> = releases
            .iter()
            .filter(|r| !r.draft)
            .filter_map(|r| {
                Some(UpstreamVersion {
                    version: self.version_of(&r.tag_name, r.prerelease)?.to_string(),
                    released_at: r.published_at?,
                    // The catalog files conform's alphas under its one
                    // channel, `stable`; the version file's own `channel`
                    // comes from the template either way.
                    channel: "stable".to_string(),
                })
            })
            .collect();
        let since = Utc::now() - Duration::days(90);
        let recent = upstream_versions.iter().filter(|v| v.released_at >= since);
        let open = advisories.iter().filter(|a| a.state == "published");
        Ok(AdapterResult {
            signals: ActivitySignals {
                releases_last_90d: Some(u32::try_from(recent.count()).unwrap_or(u32::MAX)),
                last_release_at: upstream_versions.iter().map(|v| v.released_at).max(),
                last_commit_at: meta.pushed_at,
                open_advisories: Some(u32::try_from(open.count()).unwrap_or(u32::MAX)),
                ..ActivitySignals::default()
            },
            upstream_versions,
            source_archived: meta.archived || meta.disabled,
            default_version: None,
        })
    }

    fn newest_by(&self) -> NewestBy {
        NewestBy::Version
    }

    async fn pin(
        &self,
        index: &ToolIndex,
        version: &str,
        methods: &[Tier2Method],
    ) -> anyhow::Result<MethodPins> {
        let (owner, repo) = github_repo(index)?;
        let mut pins = MethodPins::new();
        for method in methods {
            let sha256 = self.vet(owner, repo, method).await.map_err(|e| {
                let what = format!("{} {version} {}", index.id, method.arch);
                match e.downcast::<Refused>() {
                    Ok(Refused(why)) => Refused(format!("{what}: {why}")).into(),
                    Err(e) => e.context(what),
                }
            })?;
            pins.insert(method.name.clone(), sha256);
        }
        Ok(pins)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const H: &str = "e9f7ad767336661a22b4977e929bdb8fef3d3d1ddb630e0cace651058e762681";

    fn adapter(prereleases: bool) -> GithubReleasesAdapter {
        let policy = Policy {
            evidence: Evidence::Publisher,
            prereleases,
        };
        GithubReleasesAdapter::with_base(policy, "http://x").unwrap()
    }

    #[test]
    fn version_of_applies_the_prerelease_policy() {
        let (stable, pre) = (adapter(false), adapter(true));
        assert_eq!(stable.version_of("v1.2.3", false), Some("1.2.3"));
        assert_eq!(stable.version_of("1.2.3", false), Some("1.2.3"));
        // Either sign of a pre-release is enough to skip it.
        assert_eq!(stable.version_of("v1.2.3", true), None);
        assert_eq!(stable.version_of("v1.11.0-RC2", false), None);
        assert_eq!(
            pre.version_of("v0.1.0-alpha.33", true),
            Some("0.1.0-alpha.33")
        );
        assert_eq!(pre.version_of("v0.1.0", false), Some("0.1.0"));
        for tag in [
            "release-taplo-cli-0.9.0",
            "nightly",
            "v1.2",
            "v1.2.3-a/b",
            "v1.2.3-",
            "v1.2.99999999999999999999",
        ] {
            assert_eq!(pre.version_of(tag, false), None, "{tag}");
        }
    }

    #[test]
    fn hashes_for_reads_every_published_format() {
        let upper = H.to_uppercase();
        for line in [
            format!("{H}  a.gz"),
            format!("{H} *a.gz"),
            format!("{H} a.gz"),
            format!("{upper}  ./a.gz"),
        ] {
            assert_eq!(hashes_for(&line, "a.gz", false), [H], "{line}");
        }
        assert_eq!(hashes_for(&upper, "a.gz", true), [H]);
        // A bare hash in a manifest covers nothing in particular.
        assert!(hashes_for(H, "a.gz", false).is_empty());
        assert!(hashes_for(&format!("{H}  a.gz.sig"), "a.gz", true).is_empty());
        assert!(hashes_for("abc123  a.gz", "a.gz", true).is_empty());
        // Conflicting entries are both returned, so one of them must fail.
        let other = "0".repeat(64);
        let text = format!("{H}  a.gz\n{other}  a.gz\n");
        assert_eq!(hashes_for(&text, "a.gz", false), [H.to_string(), other]);
    }

    #[test]
    fn is_manifest_matches_sha256_manifests_only() {
        for name in [
            "SHA256SUMS",
            "sha256sums.txt",
            "checksums.txt",
            "SHASUMS256.txt",
            "sha256sum.txt",
            "sha256.sum",
            "lefthook_checksums.txt",
        ] {
            assert!(is_manifest(name), "{name}");
        }
        for name in ["sha512sum.txt", "a.tar.gz.sha256", "checksums.txt.sig"] {
            assert!(!is_manifest(name), "{name}");
        }
    }

    /// The required evidence per tool, as approved on #646.
    #[test]
    fn evidence_policy_is_as_approved() {
        let with = |e: Evidence| -> Vec<&str> {
            let tools = TOOLS.iter().filter(|(_, p)| p.evidence == e);
            tools.map(|(id, _)| *id).collect()
        };
        assert_eq!(
            with(Evidence::GithubDigest),
            ["shellcheck", "shfmt", "taplo", "typos"]
        );
        assert_eq!(with(Evidence::HashOnly), ["bats"]);
        assert_eq!(TOOLS.len(), 13);
        let pre: Vec<&str> = TOOLS
            .iter()
            .filter(|(_, p)| p.prereleases)
            .map(|(id, _)| *id)
            .collect();
        assert_eq!(pre, ["conform"]);
    }

    /// Runs in a child so that `GITHUB_TOKEN` can be set.
    #[test]
    fn downloads_never_carry_the_token() {
        crate::tests::run_with_env(
            "adapters::github_releases::tests::downloads_never_carry_the_token_child",
            tempfile::tempdir().unwrap().path(),
            &[("GITHUB_TOKEN", std::path::Path::new("not-a-real-token"))],
        );
    }

    #[tokio::test]
    #[ignore = "run by downloads_never_carry_the_token"]
    async fn downloads_never_carry_the_token_child() {
        use wiremock::matchers::path;
        use wiremock::{Mock, MockServer, ResponseTemplate};
        assert!(crate::tests::in_child());
        let server = MockServer::start().await;
        let release = serde_json::json!({ "assets": [{ "name": "a" }, { "name": "SHA256SUMS" }] });
        // sha256 of `artifact`.
        let hash = "c7c5c1d70c5dec4416ab6158afd0b223ef40c29b1dc1f97ed9428b94d4cadb1c";
        for (at, response) in [
            (
                "/repos/o/r/releases/tags/v1",
                ResponseTemplate::new(200).set_body_json(release),
            ),
            (
                "/o/r/releases/download/v1/SHA256SUMS",
                ResponseTemplate::new(200).set_body_string(format!("{hash}  a")),
            ),
            (
                "/o/r/releases/download/v1/a",
                ResponseTemplate::new(200).set_body_string("artifact"),
            ),
        ] {
            Mock::given(path(at))
                .respond_with(response)
                .mount(&server)
                .await;
        }
        let policy = Policy {
            evidence: Evidence::Publisher,
            prereleases: false,
        };
        let url = "https://github.com/o/r/releases/download/v1/a".to_string();
        let method = Tier2Method {
            position: 0,
            name: "x".into(),
            arch: "amd64".into(),
            url_template: url.clone(),
            url,
        };
        let adapter = GithubReleasesAdapter::with_base(policy, &server.uri()).unwrap();
        assert_eq!(adapter.vet("o", "r", &method).await.unwrap(), hash);
        let sent: Vec<(String, bool)> = server
            .received_requests()
            .await
            .unwrap()
            .iter()
            .map(|r| (r.url.path().into(), r.headers.contains_key("authorization")))
            .collect();
        assert_eq!(
            sent,
            [
                ("/repos/o/r/releases/tags/v1".into(), true),
                ("/o/r/releases/download/v1/SHA256SUMS".into(), false),
                ("/o/r/releases/download/v1/a".into(), false),
            ]
        );
    }
}
