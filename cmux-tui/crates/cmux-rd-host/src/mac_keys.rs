//! A Mac viewer's keyboard on a Linux or Windows host: Command does what Control does there,
//! so Cmd+C, V, X, A, Z, T, W, L and F copy, paste, select all, undo, open and close tabs,
//! focus the address bar and find, as on the Mac (Leo, 2026-11-29: "the hetzner thing was
//! quite uncomfy"). Control stays Control, so a terminal's Ctrl+C still interrupts.
//!
//! The real Super (Windows) key stays one key away: Command pressed and released with no
//! other key between sends a Super tap, which opens the launcher or the Start menu.
//! A macOS host takes the keys as they are; only the Linux and Windows injectors use this.
//!
//! Keys travel as USB HID usages (`page << 16 | id`, cmux-rd-proto `InputEvent::Key`).

/// HID keyboard page usages of the modifiers.
const LEFT_CONTROL: u32 = 0x0007_00e0;
const LEFT_GUI: u32 = 0x0007_00e3;
const RIGHT_CONTROL: u32 = 0x0007_00e4;
const RIGHT_GUI: u32 = 0x0007_00e7;

/// Turns a Mac viewer's keys into what a PC host expects; holds which Command keys are down.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct MacKeys {
    /// The Command key down with nothing pressed since (its release taps Super).
    lone: Option<u32>,
}

impl MacKeys {
    /// The keys to inject for one viewer key, in order (`usage`, `down`).
    pub fn map(&mut self, usage: u32, down: bool) -> Vec<(u32, bool)> {
        match (usage, down) {
            (LEFT_GUI | RIGHT_GUI, true) => {
                self.lone = Some(usage);
                vec![(control_of(usage), true)]
            }
            (LEFT_GUI | RIGHT_GUI, false) => {
                let tap = self.lone.take() == Some(usage);
                let mut out = vec![(control_of(usage), false)];
                if tap {
                    out.extend([(usage, true), (usage, false)]);
                }
                out
            }
            _ => {
                if down {
                    self.lone = None;
                }
                vec![(usage, down)]
            }
        }
    }
}

/// The Control key on the same side as a Command key.
fn control_of(gui: u32) -> u32 {
    if gui == RIGHT_GUI {
        RIGHT_CONTROL
    } else {
        LEFT_CONTROL
    }
}

#[cfg(test)]
#[path = "mac_keys_tests.rs"]
mod tests;
