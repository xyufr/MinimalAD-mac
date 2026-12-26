/// Applied items with undo and redo. Adding an item discards the redo branch.
#[derive(Clone, Debug)]
pub struct UndoHistory<T> {
    applied: Vec<T>,
    undone: Vec<T>,
}

impl<T> Default for UndoHistory<T> {
    fn default() -> Self {
        Self { applied: Vec::new(), undone: Vec::new() }
    }
}

impl<T> UndoHistory<T> {
    pub fn items(&self) -> &[T] {
        &self.applied
    }

    pub fn can_undo(&self) -> bool {
        !self.applied.is_empty()
    }

    pub fn can_redo(&self) -> bool {
        !self.undone.is_empty()
    }

    pub fn add(&mut self, item: T) {
        self.applied.push(item);
        self.undone.clear();
    }

    pub fn undo(&mut self) -> bool {
        let item = self.applied.pop();
        let done = item.is_some();
        self.undone.extend(item);
        done
    }

    pub fn redo(&mut self) -> bool {
        let item = self.undone.pop();
        let done = item.is_some();
        self.applied.extend(item);
        done
    }

    pub fn clear(&mut self) {
        self.applied.clear();
        self.undone.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn undo_redo_and_branch_discard() {
        let mut h = UndoHistory::default();
        assert!(!h.undo() && !h.redo());
        h.add("a");
        h.add("b");
        assert!(h.undo());
        assert_eq!(h.items(), ["a"]);
        assert!(h.redo());
        assert_eq!(h.items(), ["a", "b"]);
        h.undo();
        h.add("c");
        assert!(!h.can_redo());
        assert_eq!(h.items(), ["a", "c"]);
    }
}
