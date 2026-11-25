//! One component-feedback entry.
//!
//! The JSON is exactly what the web client posts and what `server.py` writes to
//! `data/<ts>.json`:
//!
//! ```json
//! {"ts": "20261118-214208", "path": "/finance/reports", "selector": "span.total",
//!  "name": "报表表格", "text": "已选 5 行", "note": "这一行显示到工具栏右侧吧",
//!  "conclusion": "已移到工具栏右侧"}
//! ```
//!
//! `conclusion` is only present once the agent finished the entry in `done/`.

use serde::{Deserialize, Serialize};

/// One component-feedback entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Feedback {
    /// Queue-unique id, `YYYYMMDD-HHMMSS` (the web client uses local time).
    pub ts: String,
    /// Page or route the component lives on.
    #[serde(default)]
    pub path: String,
    /// CSS selector on the web; a component path such as `右栏 > 图层 > 添加`
    /// on a native host.
    #[serde(default)]
    pub selector: String,
    /// Human-readable component name.
    #[serde(default)]
    pub name: String,
    /// Visible text or value snapshot.
    #[serde(default)]
    pub text: String,
    /// What the user wants changed.
    #[serde(default)]
    pub note: String,
    /// What the agent did; written when the entry moves to `done/`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conclusion: Option<String>,
}

impl Feedback {
    /// An empty entry for `ts` on `path`.
    #[must_use]
    pub fn new(ts: impl Into<String>, path: impl Into<String>) -> Self {
        Self {
            ts: ts.into(),
            path: path.into(),
            selector: String::new(),
            name: String::new(),
            text: String::new(),
            note: String::new(),
            conclusion: None,
        }
    }

    /// Set the component identity (`selector` + `name`).
    #[must_use]
    pub fn with_component(mut self, selector: impl Into<String>, name: impl Into<String>) -> Self {
        self.selector = selector.into();
        self.name = name.into();
        self
    }

    /// Set the visible text snapshot.
    #[must_use]
    pub fn with_text(mut self, text: impl Into<String>) -> Self {
        self.text = text.into();
        self
    }

    /// Set the user's note.
    #[must_use]
    pub fn with_note(mut self, note: impl Into<String>) -> Self {
        self.note = note.into();
        self
    }

    /// Whether the agent already wrote a conclusion.
    #[must_use]
    pub fn is_complete(&self) -> bool {
        self.conclusion.is_some()
    }

    /// True when the entry has enough information to act on.
    #[must_use]
    pub fn is_actionable(&self) -> bool {
        !self.note.trim().is_empty() && (!self.selector.is_empty() || !self.name.is_empty())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_the_web_client_json() {
        let json = r#"{"ts":"20261118-214208","path":"/finance/reports","selector":"span.total","name":"报表表格","text":"已选 5 行","note":"这一行显示到工具栏右侧吧","conclusion":"已移到工具栏右侧"}"#;
        let feedback: Feedback = serde_json::from_str(json).expect("parse");
        assert_eq!(feedback.ts, "20261118-214208");
        assert_eq!(feedback.path, "/finance/reports");
        assert_eq!(feedback.selector, "span.total");
        assert_eq!(feedback.name, "报表表格");
        assert_eq!(feedback.note, "这一行显示到工具栏右侧吧");
        assert_eq!(feedback.conclusion.as_deref(), Some("已移到工具栏右侧"));
        assert!(feedback.is_complete());
        assert!(feedback.is_actionable());
    }

    #[test]
    fn omits_an_absent_conclusion() {
        let feedback = Feedback::new("20261118-214208", "/").with_note("按钮没反应");
        let json = serde_json::to_string(&feedback).expect("serialize");
        assert!(!json.contains("conclusion"), "{json}");
        let back: Feedback = serde_json::from_str(&json).expect("parse");
        assert_eq!(back, feedback);
    }

    #[test]
    fn actionable_needs_a_note_and_a_component() {
        assert!(!Feedback::new("1", "/").is_actionable());
        assert!(!Feedback::new("1", "/").with_note("x").is_actionable());
        assert!(Feedback::new("1", "/")
            .with_note("x")
            .with_component("span", "名称")
            .is_actionable());
    }
}
