//! The login item as the menu bar last read it.
//!
//! Every `SMAppService.status` call makes macOS's background task daemon look the item up and
//! log the lookup, so the menu bar reads it only when it may have changed: at launch, when
//! nomouse changes it, and when the user is about to look at or act on it (the settings window,
//! the menu's Start at login item). It never reads it on the daemon's refresh tick, which runs
//! every two seconds and flooded the system log with lookups.

use nomouse_sys_macos::login::LoginItem;

/// The last read login item and how to read it again.
#[derive(Debug)]
pub(super) struct LoginState<R> {
    read: R,
    item: LoginItem,
}

impl<R: FnMut() -> LoginItem> LoginState<R> {
    /// Reads the login item once.
    pub(super) fn new(mut read: R) -> Self {
        let item = read();
        Self { read, item }
    }

    /// The login item as last read; reads nothing.
    pub(super) const fn item(&self) -> &LoginItem {
        &self.item
    }

    /// The menu's start at login state: `None` where nomouse cannot be a login item.
    pub(super) const fn start_at_login(&self) -> Option<bool> {
        match self.item {
            LoginItem::Enabled | LoginItem::NeedsApproval => Some(true),
            LoginItem::Disabled => Some(false),
            LoginItem::Unavailable(_) => None,
        }
    }

    /// Reads the login item again; whether it changed.
    pub(super) fn reread(&mut self) -> bool {
        let item = (self.read)();
        let changed = item != self.item;
        self.item = item;
        changed
    }
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};

    use super::*;

    /// A reader answering `answers` in turn (the last one repeats), counting its reads.
    fn reader<'a>(
        answers: &'a RefCell<Vec<LoginItem>>,
        reads: &'a Cell<usize>,
    ) -> impl FnMut() -> LoginItem + 'a {
        move || {
            reads.set(reads.get() + 1);
            let mut answers = answers.borrow_mut();
            if answers.len() > 1 {
                answers.remove(0)
            } else {
                answers[0].clone()
            }
        }
    }

    #[test]
    fn showing_the_state_never_asks_macos_again() {
        let answers = RefCell::new(vec![LoginItem::Enabled]);
        let reads = Cell::new(0);
        let state = LoginState::new(reader(&answers, &reads));
        for _ in 0..100 {
            assert_eq!(state.item(), &LoginItem::Enabled);
            assert_eq!(state.start_at_login(), Some(true));
        }
        assert_eq!(reads.get(), 1);
    }

    #[test]
    fn rereading_picks_up_a_change_made_in_system_settings() {
        let answers = RefCell::new(vec![LoginItem::Enabled, LoginItem::Disabled]);
        let reads = Cell::new(0);
        let mut state = LoginState::new(reader(&answers, &reads));
        assert!(state.reread());
        assert_eq!(state.start_at_login(), Some(false));
        assert!(!state.reread());
        assert_eq!(reads.get(), 3);
    }

    #[test]
    fn waiting_for_approval_counts_as_on_and_unavailable_as_unknown() {
        let answers = RefCell::new(vec![LoginItem::NeedsApproval, LoginItem::Unavailable("x")]);
        let reads = Cell::new(0);
        let mut state = LoginState::new(reader(&answers, &reads));
        assert_eq!(state.start_at_login(), Some(true));
        state.reread();
        assert_eq!(state.start_at_login(), None);
    }
}
