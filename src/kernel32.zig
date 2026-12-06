pub const BOOL = c_int;
pub const HANDLE = *anyopaque;

pub const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x0000_0800;

/// Loading DLLS---------------------
pub extern "kernel32" fn LoadLibraryExW(
    name: [*:0]const u16,
    reserved: ?*anyopaque,
    flags: u32,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn GetProcAddress(
    module: *anyopaque,
    name: [*:0]const u8,
) callconv(.winapi) ?*const anyopaque;

// Memory ---------------------

pub const MEM_COMMIT: u32 = 0x0000_1000;
pub const MEM_RESERVE: u32 = 0x0000_2000;
pub const MEM_RELEASE: u32 = 0x0000_8000;
pub const PAGE_READWRITE: u32 = 0x04;

pub extern "kernel32" fn VirtualAlloc(
    address: ?*anyopaque,
    size: usize,
    allocation_type: u32,
    protect: u32,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn VirtualFree(
    address: *anyopaque,
    size: usize,
    free_type: u32,
) callconv(.winapi) c_int;

// Time----------------------------------
pub extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

// The console --------------------------------------------------

pub const STD_INPUT_HANDLE: u32 = @bitCast(@as(i32, -10));
pub const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));

// Input modes
pub const ENABLE_PROCESSED_INPUT: u32 = 0x0001;
pub const ENABLE_LINE_INPUT: u32 = 0x0002;
pub const ENABLE_ECHO_INPUT: u32 = 0x0004;
pub const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;

// Output Modes
pub const ENABLE_PROCESSED_OUTPUT: u32 = 0x0001;
pub const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;

pub const CP_UTF8 = 65001;

pub extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleCP(code_page: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetConsoleCP() callconv(.winapi) u32;
pub extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;

pub extern "kernel32" fn ReadFile(
    file: HANDLE,
    buffer: [*]u8,
    bytes_to_read: u32,
    bytes_read: ?*u32,
    overlapped: ?*anyopaque,
) callconv(.winapi) BOOL;
