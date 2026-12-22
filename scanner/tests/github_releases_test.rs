//! `GithubReleasesAdapter` against a stubbed GitHub: what counts as a new
//! version, and every way a Tier 2 artifact is accepted or refused.

use chrono::{Duration, SecondsFormat, Utc};
use containers_common::version::{Version, VersionStyle};
use scanner::adapter::{Adapter, NewestBy, ToolIndex};
use scanner::adapters::github_releases::{Evidence, GithubReleasesAdapter, Policy, TOOLS};
use scanner::pin::{Refused, Tier2Method, tier2_methods};
use serde_json::{Value, json};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

/// sha256 of `ARTIFACT`.
const GOOD: &str = "c7c5c1d70c5dec4416ab6158afd0b223ef40c29b1dc1f97ed9428b94d4cadb1c";
const ARTIFACT: &str = "artifact";
const ASSET: &str = "t-1.1.0-x86_64.gz";

fn policy(evidence: Evidence) -> Policy {
    Policy {
        evidence,
        prereleases: false,
    }
}

fn index() -> ToolIndex {
    ToolIndex {
        id: "demo".into(),
        source_repo: Some("https://github.com/o/r".into()),
        raw: json!({ "available": [{ "version": "1.0.0" }], "default_version": "1.0.0" }),
        path: "/tmp/index.json".into(),
    }
}

fn days_ago(n: i64) -> String {
    (Utc::now() - Duration::days(n)).to_rfc3339_opts(SecondsFormat::Secs, true)
}

async fn serve_json(server: &MockServer, at: &str, body: Value) {
    Mock::given(method("GET"))
        .and(path(at))
        .respond_with(ResponseTemplate::new(200).set_body_json(body))
        .mount(server)
        .await;
}

async fn serve_text(server: &MockServer, at: &str, body: &str) {
    Mock::given(method("GET"))
        .and(path(at))
        .respond_with(ResponseTemplate::new(200).set_body_string(body))
        .mount(server)
        .await;
}

async fn upstream(server: &MockServer, archived: bool, releases: Value) {
    let repo = json!({ "archived": archived, "pushed_at": days_ago(1) });
    serve_json(server, "/repos/o/r", repo).await;
    serve_json(server, "/repos/o/r/releases", releases).await;
    let advisories = json!([{ "state": "published" }]);
    serve_json(server, "/repos/o/r/security-advisories", advisories).await;
}

fn releases() -> Value {
    json!([
        { "tag_name": "v1.2.0-rc.1", "published_at": days_ago(1), "prerelease": true },
        { "tag_name": "v1.3.0", "published_at": days_ago(1), "draft": true },
        { "tag_name": "v1.1.0", "published_at": days_ago(2) },
        { "tag_name": "release-demo-cli-9.0.0", "published_at": days_ago(3) },
        { "tag_name": "1.0.0", "published_at": days_ago(200) },
    ])
}

async fn fetched(server: &MockServer, policy: Policy) -> Vec<String> {
    let adapter = GithubReleasesAdapter::with_base(policy, &server.uri()).unwrap();
    let result = adapter.fetch(&index()).await.unwrap();
    assert_eq!(
        result.default_version, None,
        "the scanner never picks a default"
    );
    let versions = result.upstream_versions.into_iter();
    versions.map(|v| v.version).collect()
}

#[tokio::test]
async fn fetch_skips_prereleases_drafts_and_side_tags() {
    let server = MockServer::start().await;
    upstream(&server, false, releases()).await;
    let got = fetched(&server, policy(Evidence::Publisher)).await;
    assert_eq!(got, ["1.1.0", "1.0.0"]);
}

#[tokio::test]
async fn fetch_keeps_prereleases_where_the_policy_allows() {
    let server = MockServer::start().await;
    upstream(&server, false, releases()).await;
    let conform = TOOLS.iter().find(|(id, _)| *id == "conform").unwrap().1;
    assert_eq!(
        fetched(&server, conform).await,
        ["1.2.0-rc.1", "1.1.0", "1.0.0"]
    );
}

#[tokio::test]
async fn fetch_reports_signals_and_an_archived_upstream() {
    let server = MockServer::start().await;
    upstream(&server, true, releases()).await;
    let adapter =
        GithubReleasesAdapter::with_base(policy(Evidence::Publisher), &server.uri()).unwrap();
    let result = adapter.fetch(&index()).await.unwrap();
    assert!(result.source_archived);
    assert_eq!(result.signals.releases_last_90d, Some(1));
    assert_eq!(result.signals.open_advisories, Some(1));
    assert!(result.signals.last_commit_at.is_some());
    assert_eq!(adapter.newest_by(), NewestBy::Version);
}

#[tokio::test]
async fn fetch_surfaces_an_upstream_error() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(502).set_body_string("bad gateway"))
        .mount(&server)
        .await;
    let adapter =
        GithubReleasesAdapter::with_base(policy(Evidence::Publisher), &server.uri()).unwrap();
    let err = adapter.fetch(&index()).await.unwrap_err().to_string();
    assert!(err.contains("502") && err.contains("bad gateway"), "{err}");
}

#[tokio::test]
async fn a_source_repo_that_is_missing_or_not_on_github_is_an_error() {
    let server = MockServer::start().await;
    let adapter =
        GithubReleasesAdapter::with_base(policy(Evidence::Publisher), &server.uri()).unwrap();
    for (source_repo, want) in [
        (None, "tool `demo` has no source_repo"),
        (
            Some("https://gitlab.com/o/r"),
            "tool `demo` source_repo `https://gitlab.com/o/r` is not a GitHub URL",
        ),
    ] {
        let index = ToolIndex {
            source_repo: source_repo.map(String::from),
            ..index()
        };
        let err = adapter.fetch(&index).await.unwrap_err();
        assert_eq!(err.to_string(), want);
        let err = adapter.pin(&index, "1.1.0", &[]).await.unwrap_err();
        assert_eq!(err.to_string(), want);
    }
}

/// The 1.1.0 release: its asset list, its files, and the artifact itself.
async fn release(server: &MockServer, assets: Value, files: &[(&str, &str)]) {
    let body = json!({ "tag_name": "v1.1.0", "assets": assets });
    serve_json(server, "/repos/o/r/releases/tags/v1.1.0", body).await;
    for (name, text) in files {
        serve_text(
            server,
            &format!("/o/r/releases/download/v1.1.0/{name}"),
            text,
        )
        .await;
    }
    let artifact = format!("/o/r/releases/download/v1.1.0/{ASSET}");
    serve_text(server, &artifact, ARTIFACT).await;
}

fn method_at(url: &str) -> Tier2Method {
    Tier2Method {
        position: 0,
        name: "demo-amd64".into(),
        arch: "amd64".into(),
        url_template: url.into(),
        url: url.into(),
    }
}

async fn pin_url(server: &MockServer, evidence: Evidence, url: &str) -> anyhow::Result<String> {
    let adapter = GithubReleasesAdapter::with_base(policy(evidence), &server.uri()).unwrap();
    let pins = adapter.pin(&index(), "1.1.0", &[method_at(url)]).await?;
    Ok(pins["demo-amd64"].clone())
}

async fn pin(server: &MockServer, evidence: Evidence) -> anyhow::Result<String> {
    let url = format!("https://github.com/o/r/releases/download/v1.1.0/{ASSET}");
    pin_url(server, evidence, &url).await
}

/// The message of a refusal. Any other error would fail the whole tool
/// instead of the version, so the type matters.
fn refusal(result: anyhow::Result<String>) -> String {
    let err = result.unwrap_err();
    assert!(err.is::<Refused>(), "not a refusal: {err:#}");
    err.to_string()
}

fn digest(hash: &str) -> Value {
    json!({ "name": ASSET, "digest": format!("sha256:{hash}") })
}

#[tokio::test]
async fn pins_an_artifact_every_statement_agrees_on() {
    let server = MockServer::start().await;
    let assets = json!([digest(GOOD), { "name": "SHA256SUMS" }]);
    let manifest = format!("{}  other.gz\n{GOOD}  {ASSET}\n", "0".repeat(64));
    release(&server, assets, &[("SHA256SUMS", &manifest)]).await;
    assert_eq!(pin(&server, Evidence::Publisher).await.unwrap(), GOOD);
}

/// A sidecar's name already says what it covers, so it may hold only a hash.
#[tokio::test]
async fn pins_an_artifact_from_a_bare_hash_sidecar() {
    let server = MockServer::start().await;
    let sidecar = format!("{ASSET}.sha256");
    let assets = json!([{ "name": ASSET }, { "name": sidecar }]);
    release(&server, assets, &[(&sidecar, GOOD)]).await;
    assert_eq!(pin(&server, Evidence::Publisher).await.unwrap(), GOOD);
}

#[tokio::test]
async fn refuses_a_publisher_checksum_that_disagrees_naming_everything() {
    let bad = "a".repeat(64);
    let sidecar = format!("{ASSET}.sha256");
    for name in ["SHA256SUMS", sidecar.as_str()] {
        let server = MockServer::start().await;
        let assets = json!([digest(GOOD), { "name": name }]);
        release(&server, assets, &[(name, &format!("{bad}  {ASSET}"))]).await;
        let err = refusal(pin(&server, Evidence::Publisher).await);
        for part in ["demo", "1.1.0", "amd64", name, bad.as_str(), GOOD] {
            assert!(err.contains(part), "{part} missing from: {err}");
        }
    }
}

#[tokio::test]
async fn refuses_a_github_digest_that_disagrees() {
    let server = MockServer::start().await;
    let bad = "b".repeat(64);
    release(&server, json!([digest(&bad)]), &[]).await;
    let err = refusal(pin(&server, Evidence::GithubDigest).await);
    assert!(err.contains("GitHub's asset digest says"), "{err}");
    assert!(err.contains(&bad) && err.contains(GOOD), "{err}");
}

#[tokio::test]
async fn a_digest_only_tool_is_pinned_on_a_matching_digest() {
    let server = MockServer::start().await;
    release(&server, json!([digest(GOOD)]), &[]).await;
    assert_eq!(pin(&server, Evidence::GithubDigest).await.unwrap(), GOOD);
}

/// typos, shellcheck, shfmt and taplo publish no checksum, so without the
/// digest nothing vouches for the artifact.
#[tokio::test]
async fn refuses_a_missing_github_digest_for_each_tool_that_requires_it() {
    for id in ["typos", "shellcheck", "shfmt", "taplo"] {
        let evidence = TOOLS.iter().find(|(t, _)| *t == id).unwrap().1.evidence;
        for asset in [
            json!({ "name": ASSET }),
            json!({ "name": ASSET, "digest": null }),
            json!({ "name": ASSET, "digest": "sha512:00" }),
        ] {
            let server = MockServer::start().await;
            release(&server, json!([asset]), &[]).await;
            let err = refusal(pin(&server, evidence).await);
            assert!(
                err.contains("GitHub reports no sha256 digest"),
                "{id}: {err}"
            );
        }
    }
}

#[tokio::test]
async fn refuses_a_missing_publisher_checksum_even_with_a_digest() {
    let server = MockServer::start().await;
    let assets = json!([digest(GOOD), { "name": "sha512sum.txt" }]);
    release(&server, assets, &[]).await;
    let err = refusal(pin(&server, Evidence::Publisher).await);
    assert!(err.contains("no checksum file covering"), "{err}");
}

#[tokio::test]
async fn refuses_a_manifest_that_omits_the_artifact() {
    let server = MockServer::start().await;
    let assets = json!([digest(GOOD), { "name": "SHA256SUMS" }]);
    release(
        &server,
        assets,
        &[("SHA256SUMS", &format!("{GOOD}  other.gz"))],
    )
    .await;
    let err = refusal(pin(&server, Evidence::Publisher).await);
    assert!(err.contains("SHA256SUMS has no sha256 for"), "{err}");
}

#[tokio::test]
async fn refuses_a_release_without_the_asset() {
    let server = MockServer::start().await;
    release(&server, json!([{ "name": "t-1.1.0-aarch64.gz" }]), &[]).await;
    let err = refusal(pin(&server, Evidence::GithubDigest).await);
    assert!(
        err.contains(&format!("release has no asset {ASSET}")),
        "{err}"
    );
}

#[tokio::test]
async fn a_failed_download_is_not_a_refusal() {
    let server = MockServer::start().await;
    let body = json!({ "assets": [digest(GOOD)] });
    serve_json(&server, "/repos/o/r/releases/tags/v1.1.0", body).await;
    // The artifact itself is unmounted, so it answers 404.
    let err = pin(&server, Evidence::GithubDigest).await.unwrap_err();
    assert!(!err.is::<Refused>(), "{err:#}");
    // The context names what failed, for the tracking issue.
    let err = format!("{err:#}");
    assert!(err.starts_with("demo 1.1.0 amd64: GET "), "{err}");
    assert!(err.contains("404"), "{err}");
}

/// Permanent, unlike an outage, so it must not block the other versions.
#[tokio::test]
async fn refuses_a_release_missing_under_the_expected_tag() {
    let server = MockServer::start().await;
    let err = refusal(pin(&server, Evidence::GithubDigest).await);
    assert_eq!(err, "demo 1.1.0 amd64: GitHub has no release tagged v1.1.0");
}

/// A source archive has no release lookup, so its own 404 says the same.
#[tokio::test]
async fn refuses_a_source_archive_missing_under_the_expected_tag() {
    let url = "https://github.com/o/r/archive/refs/tags/v1.1.0.tar.gz";
    let server = MockServer::start().await;
    assert_eq!(
        refusal(pin_url(&server, Evidence::HashOnly, url).await),
        "demo 1.1.0 amd64: GitHub has no archive/refs/tags/v1.1.0.tar.gz"
    );
    let down = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(503))
        .mount(&down)
        .await;
    let err = pin_url(&down, Evidence::HashOnly, url).await.unwrap_err();
    assert!(!err.is::<Refused>(), "{err:#}");
    assert!(format!("{err:#}").contains("503"), "{err:#}");
}

/// Skipping the check instead would pin without the publisher's word.
#[tokio::test]
async fn a_failed_checksum_download_is_not_a_refusal() {
    let server = MockServer::start().await;
    let assets = json!([{ "name": ASSET }, { "name": "SHA256SUMS" }]);
    release(&server, assets, &[]).await;
    let err = pin(&server, Evidence::Publisher).await.unwrap_err();
    assert!(!err.is::<Refused>(), "{err:#}");
    let err = format!("{err:#}");
    assert!(err.contains("/SHA256SUMS returned 404"), "{err}");
}

#[tokio::test]
async fn an_api_outage_while_vetting_is_not_a_refusal() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(503))
        .mount(&server)
        .await;
    let err = pin(&server, Evidence::GithubDigest).await.unwrap_err();
    assert!(!err.is::<Refused>(), "{err:#}");
    assert!(format!("{err:#}").contains("503"), "{err:#}");
}

#[tokio::test]
async fn a_source_archive_is_hashed_only_for_a_hash_only_tool() {
    let server = MockServer::start().await;
    serve_text(&server, "/o/r/archive/refs/tags/v1.1.0.tar.gz", ARTIFACT).await;
    let url = "https://github.com/o/r/archive/refs/tags/v1.1.0.tar.gz";
    let pinned = pin_url(&server, Evidence::HashOnly, url).await.unwrap();
    assert_eq!(pinned, GOOD);
    for evidence in [Evidence::Publisher, Evidence::GithubDigest] {
        let err = refusal(pin_url(&server, evidence, url).await);
        assert!(err.contains("is not a release asset"), "{err}");
    }
}

#[tokio::test]
async fn refuses_a_url_outside_the_source_repo() {
    let server = MockServer::start().await;
    for url in [
        "https://github.com/evil/r/releases/download/v1.1.0/x",
        "https://example.test/o/r/releases/download/v1.1.0/x",
    ] {
        let err = refusal(pin_url(&server, Evidence::HashOnly, url).await);
        assert!(err.contains("not in the tool's source_repo"), "{err}");
    }
}

/// Each arch gets its own artifact's hash, and one bad arch refuses the
/// version, naming that arch.
#[tokio::test]
async fn pins_every_method_and_refuses_the_version_if_one_is_bad() {
    const ARM: &str = "t-1.1.0-aarch64.gz";
    // sha256 of `arm artifact`.
    const ARM_HASH: &str = "4c3eb99d758cad876945e05ddfbaba09f309c037d6cdbee354cde02729475829";
    for (stated, ok) in [(ARM_HASH, true), (GOOD, false)] {
        let server = MockServer::start().await;
        let arm = json!({ "name": ARM, "digest": format!("sha256:{stated}") });
        release(
            &server,
            json!([digest(GOOD), arm]),
            &[(ARM, "arm artifact")],
        )
        .await;
        let base = "https://github.com/o/r/releases/download/v1.1.0";
        let methods = [
            method_at(&format!("{base}/{ASSET}")),
            Tier2Method {
                position: 1,
                name: "demo-arm64".into(),
                arch: "arm64".into(),
                ..method_at(&format!("{base}/{ARM}"))
            },
        ];
        let adapter =
            GithubReleasesAdapter::with_base(policy(Evidence::GithubDigest), &server.uri())
                .unwrap();
        let result = adapter.pin(&index(), "1.1.0", &methods).await;
        if ok {
            let pins = result.unwrap();
            assert_eq!(pins.len(), 2);
            assert_eq!(pins["demo-amd64"], GOOD);
            assert_eq!(pins["demo-arm64"], ARM_HASH);
        } else {
            let err = refusal(result.map(|_| String::new()));
            assert!(err.starts_with("demo 1.1.0 arm64: "), "{err}");
            assert!(err.contains(GOOD) && err.contains(ARM_HASH), "{err}");
        }
    }
}

/// Every registered tool's real catalog entry can be moved to a new version:
/// its URLs carry the version, sit in `source_repo`, and are the shape its
/// evidence policy needs.
#[test]
fn every_registered_tool_has_pinnable_catalog_methods() {
    let tools = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools");
    for (id, policy) in TOOLS {
        let dir = std::path::Path::new(tools).join(id);
        let index = ToolIndex::from_path(&dir.join("index.json")).unwrap();
        let repo = index.source_repo.clone().unwrap();
        for old in index.available_versions() {
            // The scan compares them as semver and errors on anything else.
            assert!(
                Version::parse(&old, VersionStyle::Semver).is_ok(),
                "{id} {old}"
            );
            let bytes = std::fs::read(dir.join(format!("versions/{old}.json"))).unwrap();
            let file: Value = serde_json::from_slice(&bytes).unwrap();
            let methods = tier2_methods(&file, &old, "98.7.6").unwrap();
            assert!(!methods.is_empty(), "{id} {old}");
            for m in methods {
                assert!(m.url.starts_with(&format!("{repo}/")), "{id}: {}", m.url);
                assert!(m.url.contains("98.7.6"), "{id}: {}", m.url);
                assert!(!m.url.contains(&old), "{id}: {}", m.url);
                let is_asset = m.url.contains("/releases/download/");
                assert_eq!(is_asset, policy.evidence != Evidence::HashOnly, "{id}");
            }
        }
    }
}
