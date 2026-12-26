use minimalad_monitor::diagnostics::CountingAllocator;

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

fn main() {
    minimalad_app::shell::run();
}
