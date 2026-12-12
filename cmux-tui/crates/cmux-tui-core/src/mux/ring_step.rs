//! Stepping through a ring of items (workspaces, screens, tabs) by a client's delta.

/// The index `delta` steps from `active` in a ring of `len` items (`len > 0`,
/// `active < len`). `delta` comes from a client and can be any `isize`: it is
/// reduced into the ring first, so the sum is below `2 * len` and never overflows.
pub(crate) fn ring_step(active: usize, delta: isize, len: usize) -> usize {
    let len_signed = isize::try_from(len).unwrap_or(isize::MAX);
    let step = usize::try_from(delta.rem_euclid(len_signed)).unwrap_or(0);
    active.saturating_add(step) % len
}
