//! Raising a thread that carries the person's keys to user-interactive QoS (TYPING FIX 2, F7), once per thread.
//! The daemon's connection threads (`server/input_qos.rs`) and a terminal's input port writer
//! (`surface::input_port`) both call it, so it lives outside the connection layer (RFD 0174 slice 5 step 4).
//! Off macOS this sets nothing.

use std::cell::Cell;

thread_local! {
    static RAISED: Cell<bool> = const { Cell::new(false) };
}

/// Raises the calling thread to user-interactive QoS, once per thread: a thread that carries the person's keys (the
/// connection threads above, and a terminal's input port writer once it takes a person's key,
/// `surface::input_port`). Off macOS this sets nothing.
pub fn raise_this_thread() {
    if RAISED.with(Cell::get) {
        return;
    }
    RAISED.with(|raised| raised.set(true));
    #[cfg(target_os = "macos")]
    {
        // SAFETY: sets the calling thread's own QoS; no pointer is passed.
        let rc = unsafe {
            libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0)
        };
        if rc != 0 {
            eprintln!("cmux: could not raise the input thread's QoS ({rc})");
        }
    }
}

/// This thread's QoS class (`qos_class_t` as u32); 0 off macOS.
#[cfg(any(test, feature = "test-support"))]
pub fn current_thread_qos() -> u32 {
    #[cfg(target_os = "macos")]
    {
        let mut qos = libc::qos_class_t::QOS_CLASS_UNSPECIFIED;
        let mut relative = 0;
        // SAFETY: valid out pointers for this thread's own QoS.
        unsafe { libc::pthread_get_qos_class_np(libc::pthread_self(), &mut qos, &mut relative) };
        qos as u32
    }
    #[cfg(not(target_os = "macos"))]
    {
        0
    }
}
