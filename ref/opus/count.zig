//! Operation counters for the per-frame budget in specs/opus.md. Diagnostics only: the counted
//! helpers bump a field, the tool reads and clears them.
pub const Counts = struct {
    /// 24 x 24 -> 48 products (a multiply-accumulate counts once).
    mul: u64 = 0,
    /// Constant-table reads.
    lut: u64 = 0,
    /// Divisions, each done as restoring steps (sm1 has no divider), and the steps.
    div: u64 = 0,
    div_steps: u64 = 0,
    /// Range decoder symbols and raw-bit reads.
    sym: u64 = 0,
};

pub var c: Counts = .{};

pub fn reset() void {
    c = .{};
}
