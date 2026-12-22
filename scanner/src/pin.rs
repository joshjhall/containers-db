//! Tier 2 checksums: find the artifacts a version file pins, hash them, and
//! collect a vetted sha256 for each before anything is generated.
//!
//! What counts as vetted is the adapter's business ([`Adapter::pin`]); this
//! module owns the parts that don't depend on the upstream: reading the
//! install methods, moving a URL to a new version, and downloading.

use std::collections::BTreeMap;
use std::path::Path;

use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::adapter::{Adapter, ToolIndex, UpstreamVersion};
use crate::adapters::{TlsRoots, download_client, request_error, status_error};
use crate::stage::{self, Kind};

/// Install method name → lowercase hex sha256, for one version.
pub type MethodPins = BTreeMap<String, String>;
/// Version → [`MethodPins`].
pub type Pins = BTreeMap<String, MethodPins>;

/// Largest artifact worth hashing. Far above any baseline tool; it bounds a
/// runaway response, not memory (downloads are streamed).
const MAX_ARTIFACT_BYTES: u64 = 512 * 1024 * 1024;
/// Largest publisher checksum file read into memory.
const MAX_CHECKSUM_FILE_BYTES: usize = 1024 * 1024;
/// Longest rejection report. A staged failure over 8,000 chars is refused at
/// delivery, which would lose the report entirely.
const MAX_REJECTION_CHARS: usize = 7_500;

/// A version that must not be cataloged, as opposed to one that could not be
/// checked right now. Only this error lets a scan continue without the version.
#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct Refused(pub String);

/// One Tier 2 install method, resolved for a specific version.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tier2Method {
    /// Index into the file's `install_methods`.
    pub position: usize,
    pub name: String,
    /// `amd64`, `arm64`, or `amd64+arm64`, for messages.
    pub arch: String,
    /// What the version file should say.
    pub url_template: String,
    /// `url_template` with any `{version}` filled in.
    pub url: String,
}

/// The Tier 2 install methods of `file`, with their URLs moved from
/// `old_version` to `version`. Errors on anything it can't pin faithfully:
/// a non-sha256 algorithm, an unknown arch, or a URL not tied to the version.
pub fn tier2_methods(
    file: &Value,
    old_version: &str,
    version: &str,
) -> anyhow::Result<Vec<Tier2Method>> {
    let methods = file["install_methods"].as_array().map_or(&[][..], |m| m);
    let mut out: Vec<Tier2Method> = Vec::new();
    for (position, method) in methods.iter().enumerate() {
        if method["verification"]["tier"] != 2 {
            continue;
        }
        let name = method["name"].as_str().unwrap_or_default().to_string();
        anyhow::ensure!(
            !name.is_empty() && !out.iter().any(|m| m.name == name),
            "Tier 2 install method {name:?} needs a unique name"
        );
        let algorithm = &method["verification"]["algorithm"];
        anyhow::ensure!(
            algorithm == "sha256",
            "{name}: cannot pin algorithm {algorithm}, only sha256"
        );
        let arch = arch_label(&method["platform"]["arch"]).ok_or_else(|| {
            anyhow::anyhow!("{name}: unknown arch {}", method["platform"]["arch"])
        })?;
        let template = method["source_url_template"].as_str().unwrap_or_default();
        let url_template = if template.contains("{version}") {
            template.to_string()
        } else {
            move_version(template, old_version, version).ok_or_else(|| {
                anyhow::anyhow!("{name}: URL {template:?} does not contain version {old_version}")
            })?
        };
        let url = url_template.replace("{version}", version);
        anyhow::ensure!(
            !url.contains(['{', '}']),
            "{name}: URL {template:?} has a placeholder the scanner cannot fill"
        );
        out.push(Tier2Method {
            position,
            name,
            arch,
            url_template,
            url,
        });
    }
    Ok(out)
}

fn arch_label(arch: &Value) -> Option<String> {
    let arches: Vec<&str> = match arch {
        Value::String(s) => vec![s],
        Value::Array(a) => a.iter().map(Value::as_str).collect::<Option<_>>()?,
        _ => return None,
    };
    let known = arches.iter().all(|a| matches!(*a, "amd64" | "arm64"));
    (known && !arches.is_empty()).then(|| arches.join("+"))
}

/// Replace every whole occurrence of version `from` in `url`. One that is part
/// of a longer number is not a match (`1.2.3` in `11.2.3`, `1.2.30` or
/// `1.2.3.4`). `None` when nothing matched, since such a URL would download
/// the old release under the new version's name.
fn move_version(url: &str, from: &str, to: &str) -> Option<String> {
    if from.is_empty() {
        return None;
    }
    let mut out = String::with_capacity(url.len());
    let mut rest = url;
    let mut moved = false;
    while let Some(at) = rest.find(from) {
        let (before, after) = (&rest[..at], &rest[at + from.len()..]);
        out.push_str(before);
        let starts = !out.ends_with(|c: char| c.is_ascii_digit() || c == '.');
        let mut next = after.chars();
        let ends = match next.next() {
            Some('.') => !next.next().is_some_and(|c| c.is_ascii_digit()),
            Some(c) => !c.is_ascii_digit(),
            None => true,
        };
        if starts && ends {
            out.push_str(to);
            moved = true;
        } else {
            out.push_str(from);
        }
        rest = after;
    }
    out.push_str(rest);
    moved.then_some(out)
}

/// 64 lowercase hex digits.
pub fn is_sha256(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// The releases that survived vetting, their pins, and why the rest didn't.
#[derive(Debug)]
pub(crate) struct Vetted {
    pub releases: Vec<UpstreamVersion>,
    pub pins: Pins,
    pub rejected: Vec<String>,
}

impl Vetted {
    /// The rejections as one error message, capped so delivery accepts it.
    pub(crate) fn rejection_text(&self) -> String {
        let text = format!(
            "refused {} version(s):\n{}",
            self.rejected.len(),
            self.rejected.join("\n")
        );
        match text.char_indices().nth(MAX_REJECTION_CHARS) {
            Some((cut, _)) => format!("{}…(truncated)", &text[..cut]),
            None => text,
        }
    }
}

/// Vet the Tier 2 artifacts of every release in `releases`. Tools without
/// Tier 2 methods pass straight through. A [`Refused`] version is dropped and
/// reported; any other error fails the tool.
pub(crate) async fn vet(
    repo_root: &Path,
    index: &ToolIndex,
    kind: &Kind,
    adapter: &dyn Adapter,
    releases: Vec<UpstreamVersion>,
) -> anyhow::Result<Vetted> {
    let tool_dir = repo_root.join("tools").join(&index.id);
    let available = index.available_versions();
    let mut out = Vetted {
        releases: Vec::new(),
        pins: Pins::new(),
        rejected: Vec::new(),
    };
    for release in releases {
        let version = &release.version;
        let from = stage::template_version(&available, kind, version).ok_or_else(|| {
            anyhow::anyhow!(
                "tool `{}` has no existing versions to template from",
                index.id
            )
        })?;
        let template = stage::read_template(&tool_dir, &from)?;
        let methods = match tier2_methods(&template, &from, version) {
            Ok(methods) => methods,
            Err(e) => {
                out.rejected.push(format!("{} {version}: {e:#}", index.id));
                continue;
            }
        };
        if !methods.is_empty() {
            match adapter.pin(index, version, &methods).await {
                Ok(pins) => {
                    out.pins.insert(version.clone(), pins);
                }
                Err(e) if e.is::<Refused>() => {
                    out.rejected.push(format!("{e:#}"));
                    continue;
                }
                Err(e) => return Err(e),
            }
        }
        out.releases.push(release);
    }
    Ok(out)
}

/// Fetches artifacts and checksum files. Never sends a token. A file over its
/// size limit is a [`Refused`], since it is just as big on every retry.
#[derive(Debug, Clone)]
pub struct Downloader {
    client: reqwest::Client,
    /// [`MAX_ARTIFACT_BYTES`], except in the test of that limit.
    max_artifact_bytes: u64,
}

impl Downloader {
    pub(crate) fn new(roots: TlsRoots) -> anyhow::Result<Self> {
        Ok(Self {
            client: download_client(roots)?,
            max_artifact_bytes: MAX_ARTIFACT_BYTES,
        })
    }

    async fn open(&self, url: &str) -> anyhow::Result<reqwest::Response> {
        let response = self
            .client
            .get(url)
            .send()
            .await
            .map_err(|e| request_error(url, "failed", e))?;
        if !response.status().is_success() {
            return Err(status_error(url, response).await);
        }
        Ok(response)
    }

    /// The sha256 of what `url` serves, streamed.
    pub(crate) async fn sha256(&self, url: &str) -> anyhow::Result<String> {
        let mut response = self.open(url).await?;
        let mut hasher = Sha256::new();
        let mut total: u64 = 0;
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| request_error(url, "body read failed", e))?
        {
            total += chunk.len() as u64;
            if total > self.max_artifact_bytes {
                let max = self.max_artifact_bytes;
                return Err(Refused(format!("{url} is an artifact over {max} bytes")).into());
            }
            hasher.update(&chunk);
        }
        anyhow::ensure!(total > 0, "GET {url}: empty artifact");
        Ok(hasher
            .finalize()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect())
    }

    /// A small text file, such as a checksum manifest.
    pub(crate) async fn text(&self, url: &str) -> anyhow::Result<String> {
        let mut response = self.open(url).await?;
        let mut body = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| request_error(url, "body read failed", e))?
        {
            body.extend_from_slice(&chunk);
            if body.len() > MAX_CHECKSUM_FILE_BYTES {
                let max = MAX_CHECKSUM_FILE_BYTES;
                return Err(Refused(format!("{url} is a checksum file over {max} bytes")).into());
            }
        }
        Ok(String::from_utf8_lossy(&body).into_owned())
    }
}

/// [`Downloader::sha256`] for synchronous delivery code. The client is built
/// on first use, so delivering plans without Tier 2 pins needs none.
pub(crate) fn blocking_hasher(roots: TlsRoots) -> impl FnMut(&str) -> anyhow::Result<String> {
    let mut downloader = None;
    move |url| {
        if downloader.is_none() {
            downloader = Some(Downloader::new(roots)?);
        }
        let downloader = downloader.as_ref().expect("set above");
        crate::github::block(downloader.sha256(url))?
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn file(arch: Value, algorithm: &str, url: &str) -> Value {
        json!({ "install_methods": [
            { "name": "script", "verification": { "tier": 3 } },
            { "name": "m", "platform": { "arch": arch }, "source_url_template": url,
              "verification": { "tier": 2, "algorithm": algorithm, "pinned_checksum": "00" } },
        ]})
    }

    #[test]
    fn move_version_replaces_whole_versions_only() {
        let moved = |url| move_version(url, "1.2.3", "1.10.0");
        assert_eq!(
            moved("/v1.2.3/t-1.2.3.tar.gz").as_deref(),
            Some("/v1.10.0/t-1.10.0.tar.gz")
        );
        assert_eq!(moved("/t_1.2.3").as_deref(), Some("/t_1.10.0"));
        assert_eq!(
            moved("/1.2.3/11.2.3/1.2.30/1.2.3.4/0.1.2.3").as_deref(),
            Some("/1.10.0/11.2.3/1.2.30/1.2.3.4/0.1.2.3")
        );
        assert_eq!(moved("/latest/11.2.3"), None);
        assert_eq!(move_version("/x", "", "1"), None);
    }

    #[test]
    fn tier2_methods_skips_other_tiers_and_keeps_the_position() {
        let f = file(json!(["amd64", "arm64"]), "sha256", "https://x/v1.0.0.gz");
        let methods = tier2_methods(&f, "1.0.0", "1.1.0").unwrap();
        assert_eq!(methods.len(), 1);
        assert_eq!(methods[0].position, 1);
        assert_eq!(methods[0].arch, "amd64+arm64");
        assert_eq!(methods[0].url, "https://x/v1.1.0.gz");
    }

    #[test]
    fn tier2_methods_fills_a_version_placeholder_only_in_the_download_url() {
        let f = file(json!("amd64"), "sha256", "https://x/{version}.gz");
        let m = &tier2_methods(&f, "1.0.0", "1.1.0").unwrap()[0];
        assert_eq!(m.url_template, "https://x/{version}.gz");
        assert_eq!(m.url, "https://x/1.1.0.gz");
    }

    #[test]
    fn tier2_methods_refuses_what_it_cannot_pin() {
        let url = "https://x/1.0.0";
        for (f, want) in [
            (file(json!(["riscv64"]), "sha256", url), "unknown arch"),
            (file(json!([]), "sha256", url), "unknown arch"),
            (
                file(json!(["amd64"]), "sha512", url),
                "cannot pin algorithm",
            ),
            (
                file(json!(["amd64"]), "sha256", "https://x/latest"),
                "does not contain version",
            ),
            (
                file(json!(["amd64"]), "sha256", "https://x/1.0.0/{arch}"),
                "placeholder",
            ),
        ] {
            let err = tier2_methods(&f, "1.0.0", "1.1.0").unwrap_err().to_string();
            assert!(err.contains(want), "want {want:?}, got {err}");
        }
    }

    /// Pins are keyed by name, so two methods sharing one would share a hash.
    #[test]
    fn tier2_methods_refuses_an_empty_or_repeated_name() {
        let one = file(json!(["amd64"]), "sha256", "https://x/1.0.0");
        let method = one["install_methods"][1].clone();
        let name = method["name"].clone();
        let mut unnamed = one.clone();
        unnamed["install_methods"][1]["name"] = json!("");
        let twice = json!({ "install_methods": [method, method] });
        for (f, name) in [(twice, name), (unnamed, json!(""))] {
            assert_eq!(
                tier2_methods(&f, "1.0.0", "1.1.0").unwrap_err().to_string(),
                format!("Tier 2 install method {name} needs a unique name")
            );
        }
    }

    #[test]
    fn rejection_text_stays_within_what_delivery_accepts() {
        let vetted = Vetted {
            releases: vec![],
            pins: Pins::new(),
            rejected: vec!["é".repeat(5_000); 3],
        };
        let text = vetted.rejection_text();
        assert!(text.chars().count() <= 8_000);
        assert!(text.ends_with("…(truncated)"));
    }

    use wiremock::matchers::any;
    use wiremock::{Mock, MockServer, ResponseTemplate};

    async fn serve(response: ResponseTemplate) -> MockServer {
        let server = MockServer::start().await;
        Mock::given(any())
            .respond_with(response)
            .mount(&server)
            .await;
        server
    }

    fn sha256_of(bytes: &[u8]) -> String {
        Sha256::digest(bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }

    /// Delivery's real hasher, on the runtime flavor `main` uses.
    #[tokio::test(flavor = "multi_thread")]
    async fn blocking_hasher_hashes_and_can_be_reused() {
        let server = serve(ResponseTemplate::new(200).set_body_string("artifact")).await;
        let mut hash_of = blocking_hasher(TlsRoots::None);
        for _ in 0..2 {
            assert_eq!(hash_of(&server.uri()).unwrap(), sha256_of(b"artifact"));
        }
    }

    /// Otherwise bats, whose hash nothing checks, could be pinned to nothing.
    #[tokio::test]
    async fn an_empty_artifact_is_an_error_but_not_a_refusal() {
        let server = serve(ResponseTemplate::new(200)).await;
        let downloader = Downloader::new(TlsRoots::None).unwrap();
        let err = downloader.sha256(&server.uri()).await.unwrap_err();
        assert!(err.to_string().ends_with("empty artifact"), "{err}");
        assert!(!err.is::<Refused>());
    }

    #[tokio::test]
    async fn oversized_downloads_are_cut_off_and_refused() {
        let body = vec![b'a'; MAX_CHECKSUM_FILE_BYTES + 1];
        let server = serve(ResponseTemplate::new(200).set_body_bytes(body)).await;
        let mut downloader = Downloader::new(TlsRoots::None).unwrap();
        let err = downloader.text(&server.uri()).await.unwrap_err();
        assert!(err.is::<Refused>());
        assert_eq!(
            err.to_string(),
            format!("{} is a checksum file over 1048576 bytes", server.uri())
        );
        downloader.max_artifact_bytes = 10;
        let err = downloader.sha256(&server.uri()).await.unwrap_err();
        assert!(err.is::<Refused>());
        assert_eq!(
            err.to_string(),
            format!("{} is an artifact over 10 bytes", server.uri())
        );
    }

    /// The pin must be of the bytes served. The body isn't valid gzip, so
    /// decoding it would fail rather than hash.
    #[tokio::test]
    async fn a_gzip_encoded_response_is_hashed_as_served() {
        let response = ResponseTemplate::new(200)
            .insert_header("content-encoding", "gzip")
            .set_body_bytes(b"raw bytes".as_slice());
        let server = serve(response).await;
        let downloader = Downloader::new(TlsRoots::None).unwrap();
        let got = downloader.sha256(&server.uri()).await.unwrap();
        assert_eq!(got, sha256_of(b"raw bytes"));
    }
}
