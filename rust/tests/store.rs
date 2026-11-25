//! End-to-end checks against the shared `data/` protocol.

use std::fs;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use pokechat::{Feedback, Status, Store};

fn temp_inbox(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|delta| delta.as_nanos())
        .unwrap_or(0);
    let root = std::env::temp_dir().join(format!("pokechat-rs-{name}-{nanos}"));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(&root).expect("temp inbox");
    root
}

#[test]
fn pending_processing_done_flow() {
    let root = temp_inbox("flow");
    let store = Store::new(&root);

    let entry = Feedback::new("20261125-190000", "/design")
        .with_component("左轨 > 矩形", "矩形")
        .with_text("矩形")
        .with_note("按钮太窄了");
    let file = store.save_pending(&entry).expect("save");
    assert_eq!(
        file.file_name().and_then(|n| n.to_str()),
        Some("20261125-190000.json")
    );

    let pending = store.pending_files().expect("list");
    assert_eq!(pending, vec![file.clone()]);

    let processing = store.move_to(&file, Status::Processing).expect("move");
    assert!(processing.ends_with("processing/20261125-190000.json"));
    assert!(!file.exists());
    assert!(store.pending_files().expect("list").is_empty());

    let done = store.complete(&processing, "已加宽").expect("complete");
    assert!(done.ends_with("done/20261125-190000.json"));
    let stored = store.load(&done).expect("load");
    assert_eq!(stored.conclusion.as_deref(), Some("已加宽"));
    assert_eq!(stored.note, "按钮太窄了");
}

#[test]
fn same_second_entries_do_not_overwrite() {
    let root = temp_inbox("collision");
    let store = Store::new(&root);
    let first = store
        .save_pending(&Feedback::new("20261125-190000", "/").with_note("一"))
        .expect("first");
    let second = store
        .save_pending(&Feedback::new("20261125-190000", "/").with_note("二"))
        .expect("second");
    assert_ne!(first, second);
    assert!(second.ends_with("20261125-190000-2.json"));
    assert_eq!(store.pending_files().expect("list").len(), 2);
}

#[test]
fn skips_the_web_clients_own_files() {
    let root = temp_inbox("skip");
    fs::write(root.join("queue.json"), "{}").expect("queue");
    fs::write(root.join(".hidden.json"), "{}").expect("hidden");
    fs::write(root.join("notes.txt"), "x").expect("text");
    fs::write(
        root.join("20261125-190000.json"),
        r#"{"ts":"20261125-190000","path":"/"}"#,
    )
    .expect("entry");
    fs::create_dir_all(root.join("processing")).expect("dir");

    let store = Store::new(&root);
    let files = store.pending_files().expect("list");
    assert_eq!(files.len(), 1, "{files:?}");
    assert!(files[0].ends_with("20261125-190000.json"));
}

#[test]
fn reads_the_sample_written_by_the_web_client() {
    // The repository's real inbox is git-ignored, so only assert on it when the
    // checkout has one; the shape itself is covered by model.rs.
    let sample =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../data/done/20261118-214208.json");
    if !sample.exists() {
        return;
    }
    let store = Store::new(env!("CARGO_MANIFEST_DIR"));
    let entry = store.load(&sample).expect("load sample");
    assert_eq!(entry.ts, "20261118-214208");
    assert!(!entry.note.is_empty());
    assert!(entry.conclusion.is_some());
}
