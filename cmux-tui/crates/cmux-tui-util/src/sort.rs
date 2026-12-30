//! Type-erased stable slice sorting to eliminate per-closure driftsort monomorphization.
//!
//! Every direct `slice.sort_by(|a, b| ...)` or `slice.sort_by_key(|x| ...)` call
//! monomorphizes `core::slice::sort::stable::{drift::sort, quicksort, stable_partition,
//! create_run}` and `small_sort_general_with_scratch` (~2.5–3.5 KiB of `__text` + unwind
//! tables per `(T, closure)` pair).
//!
//! [`sort_by_erased`] sorts a `Vec<usize>` of indices through a single monomorphic
//! `#[inline(never)]` `core::slice::sort::stable` instantiation, then applies the resulting
//! permutation in place in O(N) swaps. Semantics are identical to `slice::sort_by` (stable,
//! zero `unsafe`, no internal indexing panics, and for large structs often fewer element moves than driftsort; as with `slice::sort_by`, caller comparators or inconsistent orderings may still panic).

use std::cmp::Ordering;

#[inline(never)]
fn sort_indices_stable(len: usize, cmp: &mut dyn FnMut(usize, usize) -> Ordering) -> Vec<usize> {
    let mut indices: Vec<usize> = (0..len).collect();
    indices.sort_by(|&a, &b| cmp(a, b));
    indices
}

/// Applies permutation `perm` in place so that `slice_out[i] == slice_in[perm[i]]`.
fn apply_permutation<T>(slice: &mut [T], perm: &mut [usize]) {
    let len = slice.len().min(perm.len());
    for i in 0..len {
        let mut cur = i;
        let Some(mut src) = perm.get(cur).copied() else {
            break;
        };
        while src != i && src < len {
            slice.swap(cur, src);
            if let Some(slot) = perm.get_mut(cur) {
                *slot = cur;
            }
            cur = src;
            let Some(next) = perm.get(cur).copied() else {
                break;
            };
            src = next;
        }
        if let Some(slot) = perm.get_mut(cur) {
            *slot = cur;
        }
    }
}

/// Stable sort using a single monomorphic index sort instead of per-`(T, F)` driftsort.
pub fn sort_by_erased<T, F>(slice: &mut [T], mut cmp: F)
where
    F: FnMut(&T, &T) -> Ordering,
{
    if slice.len() <= 1 {
        return;
    }
    let mut perm =
        sort_indices_stable(slice.len(), &mut |i, j| match (slice.get(i), slice.get(j)) {
            (Some(a), Some(b)) => cmp(a, b),
            _ => Ordering::Equal,
        });
    apply_permutation(slice, &mut perm);
}

/// Stable key-based sort using [`sort_by_erased`].
pub fn sort_by_key_erased<T, K, F>(slice: &mut [T], mut key: F)
where
    F: FnMut(&T) -> K,
    K: Ord,
{
    sort_by_erased(slice, |a, b| key(a).cmp(&key(b)));
}

/// Extension methods on slices (`[T]` / `Vec<T>`) for type-erased stable sorting.
pub trait SliceSortErased<T> {
    /// Stable sort equivalent to `slice::sort_by` with one shared driftsort instantiation.
    fn sort_by_erased<F>(&mut self, cmp: F)
    where
        F: FnMut(&T, &T) -> Ordering;

    /// Stable key sort equivalent to `slice::sort_by_key` with one shared driftsort instantiation.
    fn sort_by_key_erased<K, F>(&mut self, key: F)
    where
        F: FnMut(&T) -> K,
        K: Ord;
}

impl<T> SliceSortErased<T> for [T] {
    fn sort_by_erased<F>(&mut self, cmp: F)
    where
        F: FnMut(&T, &T) -> Ordering,
    {
        sort_by_erased(self, cmp);
    }

    fn sort_by_key_erased<K, F>(&mut self, key: F)
    where
        F: FnMut(&T) -> K,
        K: Ord,
    {
        sort_by_key_erased(self, key);
    }
}

#[cfg(test)]
#[path = "sort_tests.rs"]
mod tests;
