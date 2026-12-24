//! What this process holds on its heap, for the test that memory stays flat.

/// `malloc_statistics_t` of `<malloc/malloc.h>`.
#[repr(C)]
#[derive(Default)]
struct MallocStatistics {
    blocks_in_use: std::ffi::c_uint,
    size_in_use: usize,
    max_size_in_use: usize,
    size_allocated: usize,
}

unsafe extern "C" {
    fn malloc_zone_statistics(zone: *mut std::ffi::c_void, stats: *mut MallocStatistics);
}

/// The live allocations of the process: blocks, and the bytes in them. Unlike its resident
/// size, this does not depend on what macOS compressed or swapped out.
pub fn live_heap() -> (usize, usize) {
    let mut stats = MallocStatistics::default();
    // SAFETY: a null zone asks for the sum over every zone, and `stats` is a live, writable
    // struct with the layout the call fills in.
    unsafe { malloc_zone_statistics(std::ptr::null_mut(), &raw mut stats) };
    let blocks = usize::try_from(stats.blocks_in_use).unwrap_or(usize::MAX);
    (blocks, stats.size_in_use)
}
