//! The file queue shared with the web client and `scripts/watch.py`.
//!
//! Protocol (unchanged from the Python side):
//!
//! ```text
//! data/<ts>.json        pending: the agent has not seen it yet
//! data/processing/      the agent is working on it
//! data/done/<ts>.json   finished, JSON carries `conclusion`
//! ```
//!
//! `queue.json` in the inbox is the web client's own storage and is never a
//! feedback entry, and hidden files are skipped the same way `watch.py` does.

use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::model::Feedback;

/// Queue lifecycle status, which is also the directory an entry lives in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    /// In the inbox root, waiting for the agent.
    Pending,
    /// In `processing/`.
    Processing,
    /// In `done/`, with a conclusion.
    Done,
}

impl Status {
    /// Directory name relative to the inbox (`""` for pending).
    #[must_use]
    pub fn dir_name(self) -> &'static str {
        match self {
            Self::Pending => "",
            Self::Processing => "processing",
            Self::Done => "done",
        }
    }
}

/// File names the web client writes that are not feedback entries.
const NOT_FEEDBACK: &[&str] = &["queue.json"];

/// The inbox of one project.
#[derive(Debug, Clone)]
pub struct Store {
    root: PathBuf,
}

impl Store {
    /// Use `root` as the inbox (the repository's `data/` directory).
    #[must_use]
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// Inbox root.
    #[must_use]
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Directory for `status`.
    #[must_use]
    pub fn dir(&self, status: Status) -> PathBuf {
        match status {
            Status::Pending => self.root.clone(),
            other => self.root.join(other.dir_name()),
        }
    }

    /// Pending entry files, oldest name first.
    ///
    /// Subdirectories, `queue.json`, hidden files and non-JSON files are
    /// skipped, matching [`scripts/watch.py`](../../scripts/watch.py).
    pub fn pending_files(&self) -> io::Result<Vec<PathBuf>> {
        let mut files = Vec::new();
        let entries = match fs::read_dir(&self.root) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(files),
            Err(error) => return Err(error),
        };
        for entry in entries {
            let entry = entry?;
            let file_type = entry.file_type()?;
            if !file_type.is_file() {
                continue;
            }
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            if name.starts_with('.') || NOT_FEEDBACK.contains(&name) {
                continue;
            }
            if !name.ends_with(".json") {
                continue;
            }
            files.push(entry.path());
        }
        files.sort();
        Ok(files)
    }

    /// Load one entry.
    pub fn load(&self, file: impl AsRef<Path>) -> Result<Feedback, Error> {
        let text = fs::read_to_string(file.as_ref()).map_err(Error::Io)?;
        serde_json::from_str(&text).map_err(Error::Json)
    }

    /// Write a pending entry, returning the file it wrote.
    ///
    /// `feedback.ts` is used verbatim; when that name is taken the file gets a
    /// `-2`, `-3`, ... suffix so two feedbacks in the same second never
    /// overwrite each other.
    pub fn save_pending(&self, feedback: &Feedback) -> Result<PathBuf, Error> {
        fs::create_dir_all(&self.root).map_err(Error::Io)?;
        let file = self.unique_path(&feedback.ts);
        let mut stored = feedback.clone();
        if let Some(name) = file.file_stem().and_then(|stem| stem.to_str()) {
            stored.ts = name.to_owned();
        }
        let json = serde_json::to_string(&stored).map_err(Error::Json)?;
        fs::write(&file, json).map_err(Error::Io)?;
        Ok(file)
    }

    /// Move a pending entry to `processing/` or `done/`.
    pub fn move_to(&self, file: impl AsRef<Path>, status: Status) -> Result<PathBuf, Error> {
        let file = file.as_ref();
        let target_dir = self.dir(status);
        fs::create_dir_all(&target_dir).map_err(Error::Io)?;
        let name = file
            .file_name()
            .ok_or_else(|| Error::Io(io::Error::new(io::ErrorKind::InvalidInput, "not a file")))?;
        let target = target_dir.join(name);
        fs::rename(file, &target).map_err(Error::Io)?;
        Ok(target)
    }

    /// Load a pending entry, store the conclusion and move it to `done/`.
    pub fn complete(
        &self,
        file: impl AsRef<Path>,
        conclusion: impl Into<String>,
    ) -> Result<PathBuf, Error> {
        let file = file.as_ref();
        let mut feedback = self.load(file)?;
        feedback.conclusion = Some(conclusion.into());
        let json = serde_json::to_string(&feedback).map_err(Error::Json)?;
        fs::write(file, json).map_err(Error::Io)?;
        self.move_to(file, Status::Done)
    }

    fn unique_path(&self, ts: &str) -> PathBuf {
        let base = if ts.is_empty() { "00000000-000000" } else { ts };
        let mut candidate = self.root.join(format!("{base}.json"));
        let mut suffix = 2;
        while candidate.exists() {
            candidate = self.root.join(format!("{base}-{suffix}.json"));
            suffix += 1;
        }
        candidate
    }
}

/// Errors from the file queue.
#[derive(Debug)]
pub enum Error {
    /// Filesystem failure.
    Io(io::Error),
    /// Malformed feedback JSON.
    Json(serde_json::Error),
}

impl fmt::Display for Error {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => write!(formatter, "queue io error: {error}"),
            Self::Json(error) => write!(formatter, "queue json error: {error}"),
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            Self::Json(error) => Some(error),
        }
    }
}

impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

impl From<serde_json::Error> for Error {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

/// Format `now` as the queue id `YYYYMMDD-HHMMSS` (UTC).
///
/// The web client uses local time; the format is what matters for ordering and
/// file names, and the inbox never interprets the timestamp as an instant.
#[must_use]
pub fn timestamp_utc(now: SystemTime) -> String {
    let seconds = now
        .duration_since(UNIX_EPOCH)
        .map(|delta| delta.as_secs())
        .unwrap_or(0);
    let days = (seconds / 86_400) as i64;
    let rest = seconds % 86_400;
    let (hour, minute, second) = (rest / 3_600, (rest % 3_600) / 60, rest % 60);
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}{month:02}{day:02}-{hour:02}{minute:02}{second:02}")
}

/// Days since the Unix epoch to a civil date (Howard Hinnant's algorithm).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if month <= 2 { year + 1 } else { year }, month, day)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn formats_known_instants() {
        assert_eq!(timestamp_utc(UNIX_EPOCH), "19700101-000000");
        assert_eq!(
            timestamp_utc(UNIX_EPOCH + Duration::from_secs(1_700_000_000)),
            "20231114-221320"
        );
        assert_eq!(
            timestamp_utc(UNIX_EPOCH + Duration::from_secs(1_766_000_000)),
            "20251217-193320"
        );
    }

    #[test]
    fn status_directories_match_the_python_side() {
        assert_eq!(Status::Pending.dir_name(), "");
        assert_eq!(Status::Processing.dir_name(), "processing");
        assert_eq!(Status::Done.dir_name(), "done");
    }
}
