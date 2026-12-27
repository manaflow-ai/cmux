//! What the fake desktop records: each call as one [`Event`], and the single events of typing
//! and dragging, sent through the same [`crate::gesture`] as on a real desktop.

use super::*;

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    Click {
        window: String,
        point: Option<Point>,
        element: Option<String>,
        count: u8,
    },
    Type {
        window: String,
        element: Option<String>,
        text: String,
    },
    Keys {
        window: String,
        combo: KeyCombo,
    },
    Scroll {
        window: String,
        dx: f64,
        dy: f64,
    },
    Drag {
        window: String,
        from: Point,
        to: Point,
    },
    /// A pointer move with no press (a hover).
    Move {
        window: String,
        point: Option<Point>,
        element: Option<String>,
        delivery: Delivery,
    },
    SetValue {
        window: String,
        element: String,
        value: String,
    },
    Action {
        window: String,
        element: String,
        action: String,
    },
    Launch(String),
    /// A system alert's button pressed ([`Desktop::press_alert_button`]).
    AlertPress {
        alert: String,
        button: String,
    },
}

/// See [`FakeDesktop::on_single`].
pub type SingleObserver = Box<dyn FnMut(usize) + Send>;

/// One event of a call that sends a row of them ([`crate::gesture`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Single {
    Key,
    Drag(crate::gesture::Drag),
}

impl FakeDesktop {
    fn single_event(&self, event: Single) {
        let count = {
            let mut singles = lock(&self.singles);
            singles.push(event);
            singles.len()
        };
        if let Some(told) = lock(&self.on_single).as_mut() {
            told(count);
        }
    }

    pub(super) fn type_keys(
        &self,
        window_id: &str,
        element: Option<&str>,
        text: &str,
    ) -> DResult<ActionOutcome> {
        let mut typed = String::new();
        let done = crate::gesture::type_text(text, |c| {
            typed.push(c);
            self.single_event(Single::Key);
            Ok(())
        });
        if done.is_ok() || !typed.is_empty() {
            self.push(Event::Type {
                window: window_id.into(),
                element: element.map(str::to_string),
                text: typed,
            });
        }
        done.map(|()| self.delivered())
    }

    pub(super) fn drag_steps(
        &self,
        window_id: &str,
        from: Point,
        to: Point,
    ) -> DResult<ActionOutcome> {
        let step = |n: f64| Point {
            x: from.x + (to.x - from.x) * n / 10.0,
            y: from.y + (to.y - from.y) * n / 10.0,
        };
        let path: Vec<Point> = (1..=10).map(|n| step(f64::from(n))).collect();
        let mut end = from;
        let done = crate::gesture::drag(from, &path, to, |event, at| {
            end = at;
            self.single_event(Single::Drag(event));
            Ok(())
        });
        // Where the button came up, when it ever went down.
        if done.is_ok() || end != from {
            self.push(Event::Drag { window: window_id.into(), from, to: end });
        }
        done.map(|()| self.delivered())
    }
}
