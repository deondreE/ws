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

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
