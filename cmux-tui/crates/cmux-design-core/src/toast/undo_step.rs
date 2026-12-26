//! The undo step a toast's Undo and the window's Edit > Undo share
//! (CmuxNextDesign/Toast/ToastUndoStep.swift): it runs its inverse once, whichever path comes
//! first; a pending step (a change sent, not answered yet) waits on the stack for its inverse;
//! undos asked for before their inverses came run in the order asked.
//!
//! A state machine over every step and the undo stacks they sit on (one [`Stack`] per
//! `UndoManager`, by the app's name for it). The inverses are the app's closures, named by the
//! app's ids; a [`Effect::RunInverse`] asks the app to run one. While it runs, the app passes the
//! effect's `filling` to any `attach` the inverse makes (Swift's `ToastUndoStep.filling`, set only
//! while it runs) and, when the effect names `finishes`, reports [`Event::Finished`] after it
//! (the undo manager's `undo()`/`redo()` returns then).
//!
//! Stays in Swift: the `UndoManager` itself (this models its stacks: one registration is one
//! group, a registration outside an undo or redo clears the redo side), `groupsByEvent` and the
//! explicit grouping `register()` does around it, the `held` set (it only keeps steps alive), the
//! toast handle's closures, and `@objc performUndo`.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// A step's id: its place in [`Undos::steps`], from 1.
pub type StepId = u32;

/// An undo that ran before its inverse came.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Requested {
    /// From the toast.
    Toast,
    /// From the stack, with the step it put on the other side.
    Stack { redo: StepId },
}

/// The step's toast handle.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Toast {
    /// `isDismissed`.
    pub dismissed: bool,
    /// `onAction` still runs this step.
    pub has_action: bool,
}

/// One `ToastUndoStep`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Step {
    pub title: String,
    /// The app's id for the inverse still to run; none: it ran, or has not come.
    pub inverse: Option<String>,
    pub awaits_reply: bool,
    pub abandoned: bool,
    pub requested: Option<Requested>,
    pub toast: Option<Toast>,
    /// The undo manager's name; none: no stack.
    pub manager: Option<String>,
}

impl Step {
    /// `isEmpty`: a step put for an inverse that has not come yet.
    pub fn is_empty(&self) -> bool {
        self.inverse.is_none() && !self.abandoned
    }
}

/// What an undo manager is doing.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Mode {
    #[default]
    Idle,
    Undoing,
    Redoing,
}

/// One registration on a stack.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub step: StepId,
    /// Its action name (`setActionName(title)` at registration).
    pub title: String,
}

/// An `UndoManager`'s two sides, top last.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Stack {
    pub undo: Vec<Entry>,
    pub redo: Vec<Entry>,
    pub mode: Mode,
}

impl Stack {
    /// `undoActionName`: "" with nothing to undo.
    pub fn undo_action_name(&self) -> &str {
        self.undo.last().map_or("", |e| e.title.as_str())
    }
}

/// Every step and stack.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Undos {
    pub steps: Vec<Step>,
    pub stacks: BTreeMap<String, Stack>,
    /// `newest`: the step registered (attached) last.
    pub newest: Option<StepId>,
    /// `queue`: undos asked for before their inverses came, in the order asked.
    pub queue: std::collections::VecDeque<StepId>,
    /// `registered`: steps put on an undo stack so far.
    pub registered: u64,
}

/// What the app reports.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Event {
    /// `attach(title:filling:undoManager:handle:_:)`; `toast`: a handle is given.
    Attach {
        title: String,
        #[serde(default)]
        filling: Option<StepId>,
        #[serde(default)]
        manager: Option<String>,
        #[serde(default)]
        toast: bool,
        inverse: String,
    },
    /// `pending(title:undoManager:handle:)`.
    Pending {
        title: String,
        #[serde(default)]
        manager: Option<String>,
        #[serde(default)]
        toast: bool,
    },
    /// `share(with:)`: the step gets a toast.
    Share { step: StepId },
    /// `fillPending(title:_:)`.
    FillPending { step: StepId, title: String, inverse: String },
    /// `abandon()`.
    Abandon { step: StepId },
    /// The toast's Undo was pressed (its `onAction`).
    ToastAction { step: StepId },
    /// The toast went away by itself (its time ran out, the person closed it).
    ToastDismissed { step: StepId },
    /// `undoManager.undo()`.
    Undo { manager: String },
    /// `undoManager.redo()`.
    Redo { manager: String },
    /// The inverse an undo or redo ran returned: the manager's `undo()`/`redo()` ends.
    Finished { manager: String },
    /// The real `UndoManager` ran this step's `performUndo` while it undoes or redoes (`mode`).
    /// The app's manager also holds other targets' actions, so the app says which step it ran
    /// rather than this model popping its own top ([`Event::Undo`]).
    Performed { step: StepId, mode: Mode },
    /// `isTop(of:)` (the toast's `ownsUndoTop`). `action_name`: the real manager's
    /// `undoActionName` (another target's action may be on top); none reads this model's.
    IsTop {
        step: StepId,
        #[serde(default)]
        manager: Option<String>,
        #[serde(default)]
        action_name: Option<String>,
    },
}

/// Which side a registration went on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Side {
    Undo,
    Redo,
}

/// What the app does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Effect {
    /// `attach` or `pending` answered this step.
    Attached { step: StepId },
    /// The step went on its manager's stack (`registerUndo`, `setActionName`).
    Registered { step: StepId, manager: String, side: Side },
    /// `removeAllActions(withTarget:)`.
    RemoveActions { step: StepId, manager: String },
    /// Run this inverse now. `filling`: the step an `attach` inside it fills; `finishes`: report
    /// `finished` for this manager after it.
    RunInverse { step: StepId, inverse: String, filling: Option<StepId>, finishes: Option<String> },
    /// `handle.dismiss()` (its `onAction` cleared first).
    DismissToast { step: StepId },
    /// `isTop(of:)`'s answer.
    Top { step: StepId, is_top: bool },
}

impl Undos {
    fn step(&self, id: StepId) -> Option<&Step> {
        self.steps.get(usize::try_from(id).ok()?.checked_sub(1)?)
    }

    fn step_mut(&mut self, id: StepId) -> Option<&mut Step> {
        self.steps.get_mut(usize::try_from(id).ok()?.checked_sub(1)?)
    }

    fn new_step(&mut self, step: Step) -> StepId {
        self.steps.push(step);
        StepId::try_from(self.steps.len()).unwrap_or(StepId::MAX)
    }

    fn mode(&self, manager: Option<&str>) -> Mode {
        manager.and_then(|m| self.stacks.get(m)).map_or(Mode::Idle, |s| s.mode)
    }

    /// Applies one event.
    pub fn apply(&mut self, event: Event, effects: &mut Vec<Effect>) {
        match event {
            Event::Attach { title, filling, manager, toast, inverse } => {
                let target = filling.filter(|&t| {
                    self.step(t).is_some_and(|s| s.is_empty() && s.manager == manager)
                });
                let id = if let Some(target) = target {
                    if let Some(step) = self.step_mut(target) {
                        step.title = title;
                        step.inverse = Some(inverse);
                    }
                    target
                } else {
                    let id = self.new_step(Step {
                        title,
                        inverse: Some(inverse),
                        manager,
                        ..Step::default()
                    });
                    self.register(id, effects);
                    id
                };
                if let Some(step) = self.step_mut(id) {
                    step.toast = toast.then_some(Toast { dismissed: false, has_action: true });
                }
                self.newest = Some(id);
                effects.push(Effect::Attached { step: id });
            }
            Event::Pending { title, manager, toast } => {
                let id =
                    self.new_step(Step { title, awaits_reply: true, manager, ..Step::default() });
                self.register(id, effects);
                if let Some(step) = self.step_mut(id) {
                    step.toast = toast.then_some(Toast { dismissed: false, has_action: true });
                }
                self.newest = Some(id);
                effects.push(Effect::Attached { step: id });
            }
            Event::Share { step } => {
                if let Some(step) = self.step_mut(step) {
                    step.toast = Some(Toast { dismissed: false, has_action: true });
                }
            }
            Event::FillPending { step, title, inverse } => {
                let Some(s) = self.step_mut(step) else { return };
                if !s.is_empty() {
                    return;
                }
                s.title = title;
                s.inverse = Some(inverse);
                self.drain(effects);
            }
            Event::Abandon { step } => self.abandon(step, effects),
            Event::ToastAction { step } => {
                if self.step(step).and_then(|s| s.toast).is_some_and(|t| t.has_action) {
                    self.run(step, true, effects);
                }
            }
            Event::ToastDismissed { step } => {
                if let Some(toast) = self.step_mut(step).and_then(|s| s.toast.as_mut()) {
                    toast.dismissed = true;
                }
            }
            Event::Undo { manager } => self.perform(&manager, Mode::Undoing, effects),
            Event::Redo { manager } => self.perform(&manager, Mode::Redoing, effects),
            Event::Finished { manager } => {
                if let Some(stack) = self.stacks.get_mut(&manager) {
                    stack.mode = Mode::Idle;
                }
            }
            Event::Performed { step, mode } => self.performed(step, mode, effects),
            Event::IsTop { step, manager, action_name } => {
                let is_top = match action_name {
                    Some(name) => self.is_top_named(step, manager.as_deref(), &name),
                    None => self.is_top(step, manager.as_deref()),
                };
                effects.push(Effect::Top { step, is_top });
            }
        }
    }

    /// `register()`: onto the redo side while the stack undoes, else the undo side (a
    /// registration outside an undo or redo clears the redo side).
    fn register(&mut self, id: StepId, effects: &mut Vec<Effect>) {
        let Some(step) = self.step(id) else { return };
        let Some(manager) = step.manager.clone() else { return };
        let entry = Entry { step: id, title: step.title.clone() };
        self.registered = self.registered.wrapping_add(1);
        let stack = self.stacks.entry(manager.clone()).or_default();
        let side = match stack.mode {
            Mode::Undoing => {
                stack.redo.push(entry);
                Side::Redo
            }
            Mode::Redoing => {
                stack.undo.push(entry);
                Side::Undo
            }
            Mode::Idle => {
                stack.redo.clear();
                stack.undo.push(entry);
                Side::Undo
            }
        };
        effects.push(Effect::Registered { step: id, manager, side });
    }

    fn remove_actions(&mut self, id: StepId, effects: &mut Vec<Effect>) {
        let Some(manager) = self.step(id).and_then(|s| s.manager.clone()) else { return };
        if let Some(stack) = self.stacks.get_mut(&manager) {
            stack.undo.retain(|e| e.step != id);
            stack.redo.retain(|e| e.step != id);
        }
        effects.push(Effect::RemoveActions { step: id, manager });
    }

    fn dismiss_toast(&mut self, id: StepId, effects: &mut Vec<Effect>) {
        let Some(toast) = self.step_mut(id).and_then(|s| s.toast.as_mut()) else { return };
        if toast.dismissed {
            return;
        }
        toast.has_action = false;
        toast.dismissed = true;
        effects.push(Effect::DismissToast { step: id });
    }

    /// `undo()`/`redo()`: the top entry of that side runs from the stack.
    fn perform(&mut self, manager: &str, mode: Mode, effects: &mut Vec<Effect>) {
        let Some(stack) = self.stacks.get_mut(manager) else { return };
        if stack.mode != Mode::Idle {
            return;
        }
        let entry = match mode {
            Mode::Redoing => stack.redo.pop(),
            _ => stack.undo.pop(),
        };
        let Some(entry) = entry else { return };
        stack.mode = mode;
        self.run_from_stack(manager, entry.step, effects);
    }

    /// The real manager ran `id` while undoing or redoing: its entry leaves the side it ran from.
    fn performed(&mut self, id: StepId, mode: Mode, effects: &mut Vec<Effect>) {
        if mode == Mode::Idle {
            // Not inside an undo or redo: the inverse runs as is (ToastUndoStep.swift:205).
            return self.run(id, false, effects);
        }
        let Some(manager) = self.step(id).and_then(|s| s.manager.clone()) else {
            return self.run(id, false, effects);
        };
        let stack = self.stacks.entry(manager.clone()).or_default();
        let side = if mode == Mode::Redoing { &mut stack.redo } else { &mut stack.undo };
        if let Some(at) = side.iter().rposition(|e| e.step == id) {
            side.remove(at);
        }
        stack.mode = mode;
        self.run_from_stack(&manager, id, effects);
    }

    /// Runs a step from `manager`'s stack; the manager stays undoing or redoing until the app
    /// reports [`Event::Finished`] when an effect asks it to.
    fn run_from_stack(&mut self, manager: &str, id: StepId, effects: &mut Vec<Effect>) {
        let before = effects.len();
        self.run(id, false, effects);
        let finishes = effects
            .get(before..)
            .unwrap_or_default()
            .iter()
            .any(|e| matches!(e, Effect::RunInverse { finishes: Some(_), .. }));
        if !finishes && let Some(stack) = self.stacks.get_mut(manager) {
            stack.mode = Mode::Idle;
        }
    }

    /// `run(fromToast:)`.
    fn run(&mut self, id: StepId, from_toast: bool, effects: &mut Vec<Effect>) {
        let Some(step) = self.step(id) else { return };
        let Some(inverse) = step.inverse.clone() else {
            return self.run_before_reply(id, from_toast, effects);
        };
        if !self.queue.is_empty() {
            return self.run_before_reply(id, from_toast, effects);
        }
        let manager = step.manager.clone();
        if let Some(step) = self.step_mut(id) {
            step.inverse = None;
        }
        if from_toast {
            self.remove_actions(id, effects);
            effects.push(Effect::RunInverse { step: id, inverse, filling: None, finishes: None });
            return;
        }
        self.dismiss_toast(id, effects);
        if self.mode(manager.as_deref()) != Mode::Idle {
            let title = self.step(id).map(|s| s.title.clone()).unwrap_or_default();
            let next = self.new_step(Step { title, manager: manager.clone(), ..Step::default() });
            self.register(next, effects);
            effects.push(Effect::RunInverse {
                step: id,
                inverse,
                filling: Some(next),
                finishes: manager,
            });
            return;
        }
        effects.push(Effect::RunInverse { step: id, inverse, filling: None, finishes: None });
    }

    /// `runBeforeReply(fromToast:)`.
    fn run_before_reply(&mut self, id: StepId, from_toast: bool, effects: &mut Vec<Effect>) {
        let Some(step) = self.step(id) else { return };
        if step.requested.is_some()
            || !(step.inverse.is_some() || (step.awaits_reply && !step.abandoned))
        {
            return;
        }
        let manager = step.manager.clone();
        self.dismiss_toast(id, effects);
        if from_toast {
            self.remove_actions(id, effects);
            if let Some(step) = self.step_mut(id) {
                step.requested = Some(Requested::Toast);
            }
            self.queue.push_back(id);
            return;
        }
        if self.mode(manager.as_deref()) == Mode::Idle {
            return;
        }
        let title = self.step(id).map(|s| s.title.clone()).unwrap_or_default();
        let next = self.new_step(Step { title, manager, ..Step::default() });
        self.register(next, effects);
        if let Some(step) = self.step_mut(id) {
            step.requested = Some(Requested::Stack { redo: next });
        }
        self.queue.push_back(id);
    }

    /// `drain()`: runs the asked-for undos at the head of the queue whose inverses are there.
    fn drain(&mut self, effects: &mut Vec<Effect>) {
        while let Some(&first) = self.queue.front() {
            if self.step(first).is_none_or(|s| s.inverse.is_none()) {
                break;
            }
            self.queue.pop_front();
            self.run_requested(first, effects);
        }
    }

    /// `runRequested()`.
    fn run_requested(&mut self, id: StepId, effects: &mut Vec<Effect>) {
        let Some(step) = self.step_mut(id) else { return };
        let (Some(inverse), Some(asked)) = (step.inverse.clone(), step.requested) else { return };
        step.requested = None;
        step.inverse = None;
        step.awaits_reply = false;
        let filling = match asked {
            Requested::Toast => None,
            Requested::Stack { redo } => Some(redo),
        };
        effects.push(Effect::RunInverse { step: id, inverse, filling, finishes: None });
    }

    /// `abandon()`.
    fn abandon(&mut self, id: StepId, effects: &mut Vec<Effect>) {
        let Some(step) = self.step_mut(id) else { return };
        if !step.is_empty() {
            return;
        }
        step.abandoned = true;
        let requested = step.requested.take();
        let awaits_reply = step.awaits_reply;
        self.remove_actions(id, effects);
        if let Some(Requested::Stack { redo }) = requested {
            self.abandon(redo, effects);
        }
        if let Some(index) = self.queue.iter().position(|&q| q == id) {
            self.queue.remove(index);
            self.drain(effects);
        }
        if awaits_reply {
            self.dismiss_toast(id, effects);
        }
    }

    /// `isTop(of:)`: still to run, registered last, and the top of `manager` by its action name.
    pub fn is_top(&self, id: StepId, manager: Option<&str>) -> bool {
        let name = manager.and_then(|m| self.stacks.get(m)).map_or("", Stack::undo_action_name);
        self.is_top_named(id, manager, name)
    }

    /// `isTop(of:)` with the manager's `undoActionName` as the app read it.
    pub fn is_top_named(&self, id: StepId, manager: Option<&str>, action_name: &str) -> bool {
        let (Some(step), Some(manager)) = (self.step(id), manager) else { return false };
        let still = step.inverse.is_some()
            || (step.awaits_reply && step.is_empty() && step.requested.is_none());
        if !still || self.newest != Some(id) || step.manager.as_deref() != Some(manager) {
            return false;
        }
        action_name == step.title
    }
}
