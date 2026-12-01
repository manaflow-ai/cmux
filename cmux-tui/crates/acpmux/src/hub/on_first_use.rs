//! A value made at its first use (`Session`'s turn-only state).

/// A chat's state that only a running turn writes, made at its first use. A chat that is only
/// loaded from the store and listed holds one pointer for it instead of the whole value: at
/// 1,000 idle chats the `Session` inline size is most of `make_session`'s heap
/// (goals/infinite-items-flat). Reads and writes go through `Deref`, so call sites are unchanged.
pub struct OnFirstUse<T>(std::sync::OnceLock<Box<T>>);

impl<T> Default for OnFirstUse<T> {
    fn default() -> Self {
        Self(std::sync::OnceLock::new())
    }
}

impl<T: Default> std::ops::Deref for OnFirstUse<T> {
    type Target = T;
    fn deref(&self) -> &T {
        self.0.get_or_init(|| Box::new(T::default()))
    }
}
