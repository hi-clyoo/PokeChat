//! Per-frame registry of pickable components.
//!
//! A native host draws widgets and, for each visible one, registers a
//! [`Target`] with its screen bounds. While feedback mode is on, a click picks
//! the **smallest** target containing the pointer, so a button inside a panel
//! picks the button and not the panel. The host then turns that target into a
//! [`crate::Feedback`].
//!
//! The registry is toolkit-agnostic on purpose: the reference egui host clears
//! it at the start of the frame and re-registers everything it draws.

use crate::model::Feedback;

/// Screen-space rectangle of one component, in pixels.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Bounds {
    /// Left edge.
    pub x0: f32,
    /// Top edge.
    pub y0: f32,
    /// Right edge.
    pub x1: f32,
    /// Bottom edge.
    pub y1: f32,
}

impl Bounds {
    /// Rectangle from two corners, normalised so `x0 <= x1` and `y0 <= y1`.
    #[must_use]
    pub fn new(x0: f32, y0: f32, x1: f32, y1: f32) -> Self {
        Self {
            x0: x0.min(x1),
            y0: y0.min(y1),
            x1: x0.max(x1),
            y1: y0.max(y1),
        }
    }

    /// Whether the point is inside (edges inclusive).
    #[must_use]
    pub fn contains(&self, x: f32, y: f32) -> bool {
        x >= self.x0 && x <= self.x1 && y >= self.y0 && y <= self.y1
    }

    /// Area in square pixels.
    #[must_use]
    pub fn area(&self) -> f32 {
        (self.x1 - self.x0).max(0.0) * (self.y1 - self.y0).max(0.0)
    }

    /// Width and height.
    #[must_use]
    pub fn size(&self) -> (f32, f32) {
        (self.x1 - self.x0, self.y1 - self.y0)
    }
}

/// One pickable component.
#[derive(Debug, Clone, PartialEq)]
pub struct Target {
    /// Stable component id (`tool.rect`, `dock.tab.layers`, ...).
    pub id: String,
    /// Component path copied into [`Feedback::selector`].
    pub path: String,
    /// Label copied into [`Feedback::name`].
    pub label: String,
    /// Screen bounds used for hit-testing.
    pub bounds: Bounds,
}

impl Target {
    /// New target with all four fields.
    #[must_use]
    pub fn new(
        id: impl Into<String>,
        path: impl Into<String>,
        label: impl Into<String>,
        bounds: Bounds,
    ) -> Self {
        Self {
            id: id.into(),
            path: path.into(),
            label: label.into(),
            bounds,
        }
    }

    /// Fill `feedback` with this component's identity.
    #[must_use]
    pub fn describe(&self, feedback: Feedback) -> Feedback {
        let selector = if self.path.is_empty() {
            self.id.clone()
        } else {
            self.path.clone()
        };
        feedback.with_component(selector, self.label.clone())
    }
}

/// Everything the host can pick this frame.
#[derive(Debug, Clone, Default)]
pub struct Registry {
    targets: Vec<Target>,
}

impl Registry {
    /// Empty registry.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Drop everything registered last frame.
    pub fn clear(&mut self) {
        self.targets.clear();
    }

    /// Register one pickable component.
    pub fn register(&mut self, target: Target) {
        self.targets.push(target);
    }

    /// Registered targets in registration order.
    #[must_use]
    pub fn targets(&self) -> &[Target] {
        &self.targets
    }

    /// Look up a target by id.
    #[must_use]
    pub fn get(&self, id: &str) -> Option<&Target> {
        self.targets.iter().find(|target| target.id == id)
    }

    /// Smallest target containing the point.
    ///
    /// Ties keep the earlier registration, which lets a host register parents
    /// before children and still pick the leaf.
    #[must_use]
    pub fn pick(&self, x: f32, y: f32) -> Option<&Target> {
        let mut best: Option<&Target> = None;
        for target in &self.targets {
            if !target.bounds.contains(x, y) {
                continue;
            }
            match best {
                Some(current) if current.bounds.area() <= target.bounds.area() => {}
                _ => best = Some(target),
            }
        }
        best
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target(id: &str, bounds: Bounds) -> Target {
        Target::new(id, format!("path/{id}"), id, bounds)
    }

    #[test]
    fn picks_the_smallest_target_under_the_pointer() {
        let mut registry = Registry::new();
        registry.register(target("panel", Bounds::new(0.0, 0.0, 400.0, 300.0)));
        registry.register(target("row", Bounds::new(10.0, 10.0, 390.0, 40.0)));
        registry.register(target("button", Bounds::new(300.0, 12.0, 380.0, 36.0)));

        assert_eq!(
            registry.pick(320.0, 20.0).map(|t| t.id.as_str()),
            Some("button")
        );
        assert_eq!(
            registry.pick(100.0, 20.0).map(|t| t.id.as_str()),
            Some("row")
        );
        assert_eq!(
            registry.pick(100.0, 200.0).map(|t| t.id.as_str()),
            Some("panel")
        );
        assert_eq!(registry.pick(500.0, 500.0), None);
    }

    #[test]
    fn clear_starts_a_new_frame() {
        let mut registry = Registry::new();
        registry.register(target("a", Bounds::new(0.0, 0.0, 10.0, 10.0)));
        assert_eq!(registry.targets().len(), 1);
        registry.clear();
        assert!(registry.targets().is_empty());
        assert_eq!(registry.get("a"), None);
    }

    #[test]
    fn describe_copies_the_component_into_the_entry() {
        let target = Target::new(
            "tool.rect",
            "左轨 > 矩形",
            "矩形",
            Bounds::new(0.0, 0.0, 30.0, 30.0),
        );
        let feedback = target.describe(Feedback::new("1", "/design").with_note("按钮太窄"));
        assert_eq!(feedback.selector, "左轨 > 矩形");
        assert_eq!(feedback.name, "矩形");
        assert!(feedback.is_actionable());
    }

    #[test]
    fn bounds_normalise_corners() {
        let bounds = Bounds::new(20.0, 30.0, 0.0, 0.0);
        assert_eq!(bounds, Bounds::new(0.0, 0.0, 20.0, 30.0));
        assert_eq!(bounds.size(), (20.0, 30.0));
        assert!(bounds.contains(0.0, 0.0));
        assert!(!bounds.contains(-1.0, 0.0));
    }
}
