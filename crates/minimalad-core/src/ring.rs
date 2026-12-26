/// Fixed-capacity buffer that overwrites its oldest item. Allocates once, in `new`.
#[derive(Clone, Debug)]
pub struct RingBuffer<T> {
    items: Vec<T>,
    head: usize,
    capacity: usize,
}

impl<T: Copy> RingBuffer<T> {
    pub fn new(capacity: usize) -> Self {
        let capacity = capacity.max(1);
        Self { items: Vec::with_capacity(capacity), head: 0, capacity }
    }

    pub fn push(&mut self, item: T) {
        if self.items.len() < self.capacity {
            self.items.push(item);
        } else {
            self.items[self.head] = item;
            self.head = (self.head + 1) % self.capacity;
        }
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn clear(&mut self) {
        self.items.clear();
        self.head = 0;
    }

    pub fn last(&self) -> Option<T> {
        self.recent(1).next()
    }

    /// The newest `count` items, oldest first, without copying.
    pub fn recent(&self, count: usize) -> impl Iterator<Item = T> + Clone + '_ {
        let (newer, older) = self.items.split_at(self.head);
        let skip = self.items.len().saturating_sub(count);
        older.iter().chain(newer).skip(skip).copied()
    }

    pub fn iter(&self) -> impl Iterator<Item = T> + Clone + '_ {
        self.recent(self.capacity)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overwrites_oldest_in_order() {
        let mut rb = RingBuffer::new(4);
        (1..=6).for_each(|i| rb.push(i));
        assert_eq!(rb.len(), 4);
        assert_eq!(rb.iter().collect::<Vec<_>>(), [3, 4, 5, 6]);
        assert_eq!(rb.recent(2).collect::<Vec<_>>(), [5, 6]);
        assert_eq!(rb.last(), Some(6));
    }
}
