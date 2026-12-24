//! The daemon's memory stays flat however long it runs.
//!
//! The daemon turns its own event loop instead of `NSApplication.run`, so nothing but nomouse
//! drains the autorelease pool of the main thread: an object autoreleased outside a pool lives
//! until the process ends. This test repeats what the daemon does all day (idling, asking which
//! app is frontmost, changing the menu, drawing labels, reading a window) and fails when the
//! live allocations of the process grow with the repeats.
//!
//! It needs a logged-in session. The labels it draws are fully transparent. The scan needs an
//! Accessibility grant and prints `SKIP:` without one. `NOMOUSE_MEMORY_SCALE=20` repeats
//! everything 20 times as often, for a soak.

use std::io::Write as _;
use std::process::ExitCode;

/// Reports progress on stderr (a harness-less test has no other channel).
fn note(message: &str) {
    // Nothing useful can be done when stderr is closed.
    writeln!(std::io::stderr(), "{message}").ok();
}

#[cfg(not(target_os = "macos"))]
fn main() -> ExitCode {
    note("SKIP: the autorelease pools are macOS only");
    ExitCode::SUCCESS
}

#[cfg(target_os = "macos")]
fn main() -> ExitCode {
    match macos::run() {
        Ok(0) => ExitCode::SUCCESS,
        Ok(failed) => {
            note(&format!("--- {failed} failed"));
            ExitCode::FAILURE
        }
        Err(error) => {
            note(&format!("FAIL: {error}"));
            ExitCode::FAILURE
        }
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use std::time::Duration;

    use nomouse_core::menu::MenuState;
    use nomouse_core::{Config, PlatformError, Scope};
    use nomouse_macos::menubar::MenuBar;
    use nomouse_sys_macos::app::{self, App};
    use nomouse_sys_macos::overlay::Overlay;
    use nomouse_sys_macos::testing::live_heap;
    use nomouse_sys_macos::{Label, LabelStyle, Rgba, ax};

    use super::note;

    /// The windows a stage's repeats are split into. Caches grow in a few of them (a table
    /// doubles, Core Animation frees a little later), a leak grows in every one, so the
    /// smallest growth tells them apart.
    const WINDOWS: usize = 5;

    /// Bytes a repeat of a lookup may add in the best window. A fresh process still fills its
    /// caches with about 10; without a pool each lookup left 400 to 1000.
    const LOOKUP: usize = 64;

    /// Bytes a turn of the loop may add in the best window: less than one pool entry.
    const TURN: usize = 4;

    /// Bytes a repeat that draws or reads windows may add in the best window. Their live
    /// allocations swing by some kilobytes; drawing without a pool added about 20 KB each.
    const WINDOW_WORK: usize = 300;

    /// Repeats of drawing until the caches of Core Animation and Core Text stop growing.
    const DRAWING_WARM_UP: usize = 400;

    /// Repeats work and watches the live allocations.
    struct Meter {
        scale: usize,
        failed: usize,
    }

    impl Meter {
        /// Runs `work` `repeats` times after a warm-up; it fails when every window adds more
        /// than `limit` bytes a repeat.
        fn measure(&mut self, what: &str, repeats: usize, limit: usize, mut work: impl FnMut()) {
            let window = repeats * self.scale / WINDOWS;
            // Fills the caches of AppKit and Core Animation.
            for _ in 0..window * 2 {
                work();
            }
            let (blocks_before, bytes_before) = live_heap();
            let mut previous = bytes_before;
            let mut least = usize::MAX;
            for _ in 0..WINDOWS {
                for _ in 0..window {
                    work();
                }
                let (_, bytes) = live_heap();
                least = least.min(bytes.saturating_sub(previous));
                previous = bytes;
            }
            let (blocks, bytes) = live_heap();
            let flat = least <= window * limit;
            if !flat {
                self.failed += 1;
            }
            note(&format!(
                "{}: {what}: {} repeats, blocks {blocks_before} -> {blocks}, bytes \
                 {bytes_before} -> {bytes}, at least {least} bytes every {window} repeats",
                if flat { "PASS" } else { "FAIL" },
                window * WINDOWS,
            ));
        }
    }

    /// Fully transparent labels on the first screen.
    fn labels(count: u8) -> Vec<Label> {
        (0..count)
            .map(|index| Label {
                screen: 0,
                x: f64::from(index) * 20.0,
                y: 40.0,
                text: "AS".to_owned(),
                typed: 1,
                focused: false,
            })
            .collect()
    }

    pub(super) fn run() -> Result<usize, String> {
        let scale = match std::env::var("NOMOUSE_MEMORY_SCALE") {
            Ok(scale) => scale
                .parse()
                .map_err(|error| format!("NOMOUSE_MEMORY_SCALE: {error}"))?,
            Err(_) => 1,
        };
        let mut meter = Meter { scale, failed: 0 };
        let app = App::new().map_err(|error| error.to_string())?;
        let own_pid = i32::try_from(std::process::id()).map_err(|error| error.to_string())?;

        meter.measure("looking up the frontmost app", 5000, LOOKUP, || {
            app::frontmost_pid();
            app::bundle_id(own_pid);
            app::process_name(own_pid);
        });
        meter.measure("listing the running apps", 200, LOOKUP, || {
            app::running_apps();
        });

        let clear = Rgba {
            red: 0.0,
            green: 0.0,
            blue: 0.0,
            alpha: 0.0,
        };
        let style = LabelStyle {
            font_size: 12.0,
            background: clear,
            foreground: clear,
            typed_foreground: clear,
            border: clear,
        };
        let (few, many) = (labels(10), labels(30));
        let mut overlay = Overlay::new();
        let mut draw = || {
            overlay.show(&app, &few, &[], &style, 0.0);
            overlay.show(&app, &many, &[], &style, 0.0);
            overlay.hide();
            app.pump(0.0);
        };
        for _ in 0..DRAWING_WARM_UP {
            draw();
        }
        meter.measure("drawing labels", 200, WINDOW_WORK, draw);
        drop(overlay);
        // A changed configuration replaces the backend, and with it the overlay's windows.
        meter.measure("replacing the overlay", 100, WINDOW_WORK, || {
            let mut overlay = Overlay::new();
            overlay.show(&app, &few, &[], &style, 0.0);
            drop(overlay);
            app.pump(0.0);
        });

        let mut bar = MenuBar::new(MenuState::default()).map_err(|error| error.to_string())?;
        meter.measure("changing the menu", 200, WINDOW_WORK, || {
            bar.update(|state| state.paused = !state.paused);
            bar.pump(Duration::ZERO);
        });

        // A daemon's idle turn without its backend, with a shorter wait, plus its settings open
        // (the appearance). A turn leaves only a few pool entries, so it takes many to see them
        // grow.
        meter.measure("idling without a backend", 5000, TURN, || {
            bar.pump(Duration::from_millis(1));
            bar.next_command();
            app.prefers_dark();
            bar.refresh();
        });

        if !ax::is_process_trusted(false) {
            note("SKIP: waiting and scanning: no Accessibility grant for this process");
            return Ok(meter.failed);
        }
        let mut platform =
            nomouse_macos::platform(&Config::default()).map_err(|error| error.to_string())?;
        let mut failure = None;
        // What the daemon does all day while nobody touches it.
        meter.measure("idling as the daemon does", 5000, TURN, || {
            if let Err(error) = platform.next_event(Duration::from_millis(1)) {
                failure = Some(error.to_string());
            }
            bar.next_command();
            bar.refresh();
        });
        drop(bar);
        meter.measure("scanning the focused window", 50, WINDOW_WORK, || {
            let scan = platform
                .elements(Scope::FocusedWindow)
                .and_then(|_| platform.focused_app())
                .and_then(|_| platform.next_event(Duration::ZERO));
            match scan {
                Ok(_) | Err(PlatformError::NoFocusedWindow) => {}
                Err(error) => failure = Some(error.to_string()),
            }
        });
        failure.map_or(Ok(meter.failed), Err)
    }
}
