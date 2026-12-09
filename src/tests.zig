//! Tests that run on any OS: `zig build test`.
//! Importing whp.zig also runs its compile-time layout checks.

test {
    _ = @import("guest.zig");
    _ = @import("boot.zig");
    _ = @import("linux.zig");
    _ = @import("initramfs.zig");
    _ = @import("Uart.zig");
    _ = @import("Pit.zig");
    _ = @import("Rtc.zig");
    _ = @import("Pic.zig");
    _ = @import("Devices.zig");
    _ = @import("Console.zig");
    _ = @import("whp.zig");
}
