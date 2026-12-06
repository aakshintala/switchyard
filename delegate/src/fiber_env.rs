use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::PathBuf;

const EXPORTS: &[&str] = &[
    "TMPDIR",
    "NEXTEST_TEST_THREADS",
    "CARGO_BUILD_JOBS",
    "GH_CI_REPO",
];

#[derive(Debug, Serialize, Deserialize)]
pub struct Snapshot(BTreeMap<String, String>);

fn snapshot_path(id: &str) -> Option<PathBuf> {
    if id.is_empty()
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
    {
        return None;
    }
    Some(crate::status_record::jobs_dir().join(format!("fiber-env-{id}.json")))
}

pub fn save(id: &str) -> io::Result<()> {
    let path = snapshot_path(id)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid Fiber session id"))?;
    let values = [
        "DELEGATE_NO_CLAUDE",
        "DELEGATE_NO_FIBER",
        "TMPDIR",
        "NEXTEST_TEST_THREADS",
        "CARGO_BUILD_JOBS",
        "GH_CI_REPO",
    ]
    .into_iter()
    .filter_map(|key| {
        std::env::var(key)
            .ok()
            .map(|value| (key.to_string(), value))
    })
    .collect();
    let parent = path.parent().expect("snapshot has a parent");
    fs::create_dir_all(parent)?;
    let tmp = parent.join(format!(
        ".fiber-env-{id}-{}-{}.tmp",
        std::process::id(),
        crate::util::random_uuid()
    ));
    let bytes = serde_json::to_vec(&Snapshot(values)).map_err(io::Error::other)?;
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    use std::io::Write;
    file.write_all(&bytes)?;
    file.sync_all()?;
    fs::rename(&tmp, &path)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

fn load(id: &str) -> Option<Snapshot> {
    let bytes = fs::read(snapshot_path(id)?).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// Restore caller switches only when the hub-launched tool did not set its own value.
pub fn restore_for_current_session() {
    let Some(id) = std::env::var("FIBER_SESSION_ID").ok() else {
        return;
    };
    let Some(snapshot) = load(&id) else { return };
    for key in ["DELEGATE_NO_CLAUDE", "DELEGATE_NO_FIBER"] {
        if std::env::var_os(key).is_none()
            && let Some(value) = snapshot.0.get(key)
        {
            // Startup restoration precedes concurrent work in this process.
            unsafe { std::env::set_var(key, value) };
        }
    }
}

pub fn export_for_current_session() -> Result<String, String> {
    let Some(id) = std::env::var("FIBER_SESSION_ID").ok() else {
        return Ok(String::new());
    };
    let Some(snapshot) = load(&id) else {
        return Ok(String::new());
    };
    Ok(EXPORTS
        .iter()
        .filter_map(|key| {
            snapshot
                .0
                .get(*key)
                .map(|value| format!("export {key}='{}'", value.replace('\'', "'\\''")))
        })
        .collect::<Vec<_>>()
        .join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn session_id_is_confined_to_filename() {
        assert!(snapshot_path("sid_123-abc").is_some());
        assert!(snapshot_path("../outside").is_none());
    }
}
