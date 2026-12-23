//! The pinned, openly licensed fonts the showcase embeds: listed in ATTRIBUTION.toml as
//! `[[fetched]]` entries, downloaded once into `target/demo-fonts` and checked by SHA-256.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use sha2::{Digest, Sha256};

#[derive(Deserialize, Default)]
pub struct Manifest {
    #[serde(default)]
    pub fetched: Vec<Fetched>,
}

#[derive(Deserialize)]
pub struct Fetched {
    pub file: String,
    pub url: String,
    pub licence_url: String,
    pub licence_sha256: String,
    pub kind: String,
    pub sha256: String,
}

pub fn load(root: &Path) -> Result<Manifest> {
    let path = root.join("ATTRIBUTION.toml");
    let text = std::fs::read_to_string(&path).with_context(|| format!("reading {}", path.display()))?;
    toml::from_str(&text).with_context(|| format!("parsing {}", path.display()))
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().fold(String::with_capacity(64), |mut s, b| {
        let _ = write!(s, "{b:02x}");
        s
    })
}

pub fn fetch_all(m: &Manifest, dir: &Path, kind: &str) -> Result<Vec<PathBuf>> {
    std::fs::create_dir_all(dir)?;
    let mut out = Vec::new();
    for f in m.fetched.iter().filter(|f| f.kind == kind) {
        let path = dir.join(&f.file);
        fetch_verified(&f.url, &path, &f.sha256)?;
        let licence = dir.join(format!("{}.LICENCE.txt", f.file));
        fetch_verified(&f.licence_url, &licence, &f.licence_sha256)?;
        out.push(path);
    }
    Ok(out)
}

fn fetch_verified(url: &str, path: &Path, sha256: &str) -> Result<()> {
    if std::fs::read(path).is_ok_and(|b| sha256_hex(&b) == sha256) {
        return Ok(());
    }
    println!("showcase-pdf: fetching {url}");
    let tmp = path.with_extension("part");
    let status = Command::new("curl").args(["-sSfL", "--retry", "3", "-o"]).arg(&tmp).arg(url).status().context("running curl")?;
    if !status.success() {
        bail!("download failed: {url}");
    }
    let bytes = std::fs::read(&tmp)?;
    if sha256_hex(&bytes) != sha256 {
        let _ = std::fs::remove_file(&tmp);
        bail!("{url}: SHA-256 mismatch (expected {sha256}); refusing to use it");
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}
