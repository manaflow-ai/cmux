//! Inline-1 sorted ticket collections for [`super::Coordinator`].
//!
//! Almost every auth session has at most one active sign-in flow, sign-out capture, or team read
//! at a time; storing the smallest entry inline avoids heap allocations on the common path while
//! keeping canonical sorted equality for multi-ticket concurrency.

use crate::event::SignInFlow;

/// A set of `u64` ticket ids that stores 0 or 1 element inline without heap allocation.
/// Invariant: when non-empty, `inline` holds the smallest element and `overflow` holds all larger
/// elements in strictly ascending order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct SmallU64Set {
    inline: Option<u64>,
    overflow: Vec<u64>,
}

impl SmallU64Set {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn from_single(id: u64) -> Self {
        Self { inline: Some(id), overflow: Vec::new() }
    }

    #[inline]
    pub(crate) fn is_empty(&self) -> bool {
        self.inline.is_none()
    }

    #[inline]
    pub(crate) fn contains(&self, id: &u64) -> bool {
        let Some(first) = self.inline else { return false };
        if *id == first {
            return true;
        }
        if *id < first || self.overflow.is_empty() {
            return false;
        }
        self.overflow.binary_search(id).is_ok()
    }

    pub(crate) fn insert(&mut self, id: u64) -> bool {
        let Some(first) = self.inline else {
            self.inline = Some(id);
            return true;
        };
        if id == first {
            return false;
        }
        if id < first {
            self.inline = Some(id);
            self.overflow.insert(0, first);
            return true;
        }
        match self.overflow.binary_search(&id) {
            Ok(_) => false,
            Err(pos) => {
                self.overflow.insert(pos, id);
                true
            }
        }
    }

    pub(crate) fn remove(&mut self, id: &u64) -> bool {
        let Some(first) = self.inline else { return false };
        if *id == first {
            self.inline =
                if self.overflow.is_empty() { None } else { Some(self.overflow.remove(0)) };
            return true;
        }
        if *id < first || self.overflow.is_empty() {
            return false;
        }
        match self.overflow.binary_search(id) {
            Ok(pos) => {
                self.overflow.remove(pos);
                true
            }
            Err(_) => false,
        }
    }
}

/// A map of `attempt -> SignInFlow` that stores 0 or 1 entry inline without heap allocation.
/// Invariant: when non-empty, `inline` holds the smallest key and `overflow` holds all larger
/// keys in strictly ascending order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct SmallFlowMap {
    inline: Option<(u64, SignInFlow)>,
    overflow: Vec<(u64, SignInFlow)>,
}

impl SmallFlowMap {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn from_single(key: u64, flow: SignInFlow) -> Self {
        Self { inline: Some((key, flow)), overflow: Vec::new() }
    }

    #[inline]
    pub(crate) fn get(&self, key: &u64) -> Option<&SignInFlow> {
        let (first_k, first_v) = self.inline.as_ref()?;
        if key == first_k {
            return Some(first_v);
        }
        if key < first_k || self.overflow.is_empty() {
            return None;
        }
        let pos = self.overflow.binary_search_by_key(key, |(k, _)| *k).ok()?;
        self.overflow.get(pos).map(|(_, v)| v)
    }

    pub(crate) fn insert(&mut self, key: u64, value: SignInFlow) {
        let Some((first_k, first_v)) = self.inline else {
            self.inline = Some((key, value));
            return;
        };
        if key == first_k {
            self.inline = Some((key, value));
            return;
        }
        if key < first_k {
            self.inline = Some((key, value));
            self.overflow.insert(0, (first_k, first_v));
            return;
        }
        match self.overflow.binary_search_by_key(&key, |(k, _)| *k) {
            Ok(pos) => {
                if let Some(slot) = self.overflow.get_mut(pos) {
                    slot.1 = value;
                }
            }
            Err(pos) => self.overflow.insert(pos, (key, value)),
        }
    }

    pub(crate) fn remove(&mut self, key: &u64) -> Option<SignInFlow> {
        let (first_k, first_v) = self.inline?;
        if *key == first_k {
            self.inline =
                if self.overflow.is_empty() { None } else { Some(self.overflow.remove(0)) };
            return Some(first_v);
        }
        if *key < first_k || self.overflow.is_empty() {
            return None;
        }
        let pos = self.overflow.binary_search_by_key(key, |(k, _)| *k).ok()?;
        Some(self.overflow.remove(pos).1)
    }

    #[inline]
    pub(crate) fn any_value(&self, mut pred: impl FnMut(&SignInFlow) -> bool) -> bool {
        let Some((_, first_v)) = self.inline.as_ref() else { return false };
        pred(first_v) || self.overflow.iter().any(|(_, v)| pred(v))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn small_u64_set_transitions_order_and_equality() {
        let mut a = SmallU64Set::new();
        assert!(a.is_empty());
        assert!(!a.contains(&1));
        assert!(!a.remove(&1));

        // 0 -> 1 -> 2 -> 3 with out-of-order inserts and duplicates
        assert!(a.insert(10));
        assert!(!a.insert(10));
        assert!(a.contains(&10));
        assert!(!a.contains(&5));
        assert!(!a.contains(&15));

        assert!(a.insert(5));
        assert!(a.insert(20));
        assert!(!a.insert(5));
        assert!(!a.insert(10));
        assert!(!a.insert(20));
        assert!(a.insert(15));

        // Build identical set in reverse order and assert canonical PartialEq
        let mut b = SmallU64Set::new();
        for id in [20, 15, 10, 5] {
            assert!(b.insert(id));
        }
        assert_eq!(a, b);

        // Remove missing, middle, smallest (promotes overflow[0]), largest, last
        assert!(!a.remove(&1));
        assert!(!a.remove(&12));
        assert!(!a.remove(&99));
        assert!(a.remove(&15));
        assert!(!a.contains(&15));
        assert!(a.remove(&5));
        assert!(!a.contains(&5));
        assert!(a.contains(&10));
        assert!(a.contains(&20));
        assert!(a.remove(&20));
        assert_eq!(a, SmallU64Set::from_single(10));
        assert!(a.remove(&10));
        assert!(a.is_empty());
        assert_eq!(a, SmallU64Set::new());
    }

    #[test]
    fn small_flow_map_transitions_overwrite_and_equality() {
        use crate::event::SignInKind;

        let mut a = SmallFlowMap::new();
        assert_eq!(a.get(&1), None);
        assert_eq!(a.remove(&1), None);
        assert!(!a.any_value(|_| true));

        let f_code = SignInFlow {
            generation: 1,
            attempt: 10,
            sign_out_epoch: 0,
            kind: SignInKind::VerifyCode,
            sets_loading: false,
        };
        let f_oauth = SignInFlow {
            generation: 1,
            attempt: 10,
            sign_out_epoch: 0,
            kind: SignInKind::Oauth,
            sets_loading: true,
        };
        let f_pw = SignInFlow {
            generation: 2,
            attempt: 5,
            sign_out_epoch: 0,
            kind: SignInKind::Password,
            sets_loading: false,
        };

        a.insert(10, f_code);
        assert_eq!(a.get(&10), Some(&f_code));
        a.insert(10, f_oauth);
        assert_eq!(a.get(&10), Some(&f_oauth));

        // Insert smaller key -> shifts existing inline to overflow[0]
        a.insert(5, f_pw);
        a.insert(20, f_code);
        // Overwrite overflow key
        a.insert(20, f_pw);
        assert_eq!(a.get(&5), Some(&f_pw));
        assert_eq!(a.get(&10), Some(&f_oauth));
        assert_eq!(a.get(&20), Some(&f_pw));
        assert_eq!(a.get(&1), None);
        assert_eq!(a.get(&12), None);
        assert!(a.any_value(|f| f.sets_loading));

        // Order-independent equality
        let mut b = SmallFlowMap::new();
        b.insert(20, f_pw);
        b.insert(5, f_pw);
        b.insert(10, f_oauth);
        assert_eq!(a, b);

        // Remove inline (5) promotes 10, remove overflow (20), remove last (10)
        assert_eq!(a.remove(&99), None);
        assert_eq!(a.remove(&5), Some(f_pw));
        assert_eq!(a.remove(&20), Some(f_pw));
        assert_eq!(a, SmallFlowMap::from_single(10, f_oauth));
        assert_eq!(a.remove(&10), Some(f_oauth));
        assert_eq!(a, SmallFlowMap::new());
        assert!(!a.any_value(|_| true));
    }
}
