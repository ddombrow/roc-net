//! A minimal host for the standalone reproduction: the Roc runtime hooks,
//! pretend sockets, and `stash!`/`fetch!`, which keep a boxed closure and
//! hand it back. Nothing here reads or changes what a boxed closure captures.

#![allow(clippy::missing_safety_doc)]

mod roc_platform_abi;

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Mutex;

use roc_platform_abi::{
    incref_erased_callable, make_roc_host, roc_main, DefaultAllocators, DefaultHandlers,
    HostListenResult, HostListenResultPayload, HostListenResultTag, HostSocketWriteResult,
    HostSocketWriteResultPayload, HostSocketWriteResultTag, RocErasedCallable, RocHost,
    RocListWith, RocStr,
};

fn host() -> RocHost {
    make_roc_host(std::ptr::null_mut())
}

// The runtime hooks compiled Roc code calls.

#[no_mangle]
pub extern "C" fn roc_alloc(length: usize, alignment: usize) -> NonNull<c_void> {
    DefaultAllocators::roc_alloc(std::ptr::null_mut(), length, alignment)
}

#[no_mangle]
pub extern "C" fn roc_dealloc(ptr: *mut c_void, alignment: usize) {
    DefaultAllocators::roc_dealloc(std::ptr::null_mut(), ptr, alignment)
}

#[no_mangle]
pub extern "C" fn roc_realloc(ptr: *mut c_void, new_length: usize, alignment: usize) -> NonNull<c_void> {
    DefaultAllocators::roc_realloc(std::ptr::null_mut(), ptr, new_length, alignment)
}

#[no_mangle]
pub extern "C" fn roc_dbg(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_dbg(std::ptr::null_mut(), bytes, len)
}

#[no_mangle]
pub extern "C" fn roc_expect_failed(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_expect_failed(std::ptr::null_mut(), bytes, len)
}

#[no_mangle]
pub extern "C" fn roc_crashed(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_crashed(std::ptr::null_mut(), bytes, len);
    std::process::exit(1)
}

// Hosted functions.

fn ok_socket(socket: u64) -> HostListenResult {
    HostListenResult {
        payload: HostListenResultPayload { ok: std::mem::ManuallyDrop::new(socket) },
        tag: HostListenResultTag::Ok,
    }
}

/// Host.listen!: a pretend listener.
#[no_mangle]
pub extern "C" fn roc_listen() -> HostListenResult {
    ok_socket(1)
}

/// Host.accept!: a pretend connection.
#[no_mangle]
pub extern "C" fn roc_accept(_listener: u64) -> HostListenResult {
    ok_socket(2)
}

/// Host.socket_write!: always succeeds.
#[no_mangle]
pub extern "C" fn roc_socket_write(_socket: u64, bytes: RocListWith<u8, false>) -> HostSocketWriteResult {
    unsafe { bytes.decref(&host()) };
    HostSocketWriteResult { payload: HostSocketWriteResultPayload { ok: [] }, tag: HostSocketWriteResultTag::Ok }
}

/// Host.line!
#[no_mangle]
pub extern "C" fn roc_line(text: RocStr) {
    println!("{}", text.as_str());
    unsafe { text.decref(&host()) };
}

/// Host.always_false!
#[no_mangle]
pub extern "C" fn roc_always_false() -> bool {
    std::env::var_os("REPRO_NEVER_SET_THIS").is_some()
}

/// The stashed closures, as addresses. Kept until the program exits.
static STASH: Mutex<Vec<usize>> = Mutex::new(Vec::new());

/// Host.stash!: keep the reference Roc handed over.
#[no_mangle]
pub extern "C" fn roc_stash(callable: RocErasedCallable) -> u64 {
    let mut stash = STASH.lock().unwrap();
    stash.push(callable as usize);
    (stash.len() - 1) as u64
}

/// Host.fetch!: hand Roc another reference to a stashed closure.
#[no_mangle]
pub extern "C" fn roc_fetch(id: u64) -> RocErasedCallable {
    let callable = STASH.lock().unwrap()[id as usize] as RocErasedCallable;
    unsafe { incref_erased_callable(callable, 1) };
    callable
}

/// The program's entry point (musl's startup file calls `main`).
#[no_mangle]
pub extern "C" fn main() -> i32 {
    unsafe { roc_main() }
}
