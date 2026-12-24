//! Autorelease pools.
//!
//! AppKit, Accessibility and Core Animation hand out autoreleased objects, which live until the
//! innermost autorelease pool of the thread ends. `NSApplication.run` makes a pool for every
//! event, but nomouse turns its own loop, so without a pool of its own everything autoreleased
//! on the main thread stays in memory until the process exits.

use objc2::rc::autoreleasepool;

/// Runs `work` in an autorelease pool of its own: what macOS autoreleased meanwhile is freed
/// when `work` returns. What `work` returns is owned, so it outlives the pool.
///
/// Everything the daemon does again and again on the main thread goes through this. Nesting is
/// fine, and a pool costs nanoseconds.
pub fn pooled<T>(work: impl FnOnce() -> T) -> T {
    autoreleasepool(|_| work())
}
