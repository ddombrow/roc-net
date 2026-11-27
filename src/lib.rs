//! Roc platform host implementation for Roc's symbol-based host ABI.
//!
//! This host provides memory management and I/O effects for Roc programs.

use std::ffi::c_void;
use std::io::{self, Write};
use std::mem::ManuallyDrop;

mod alloc;
mod channels;
mod copy;
mod crypto;
mod files;
mod limits;
mod log;
mod resource;
mod roc_platform_abi;
mod sockets;
mod sockopts;
mod tasks;
mod time;
mod tls;
mod net;
mod noise;
mod random;
mod resolve;
mod sched;
mod signals;
mod stdin;
mod select;

use crate::roc_platform_abi::{
    make_roc_host, roc_main, DefaultHandlers, HostStderrLineResult,
    HostStderrLineResultPayload, HostStderrLineResultTag, HostStdinLineResult,
    HostStdinLineResultPayload, HostStdinLineResultTag, HostStdoutLineResult,
    HostStdoutLineResultPayload, HostStdoutLineResultTag, RocHost, RocList, RocStr,
};

/// Flush generated instructions from the AArch64 caches.
///
/// TODO: Remove this compatibility symbol once Roc ships the upstream fix.
/// Tracking: https://github.com/lukewilliamboswell/roc-platform-template-rust/issues/11
/// Upstream: https://github.com/roc-lang/roc/issues/11161
#[cfg(all(target_os = "linux", target_arch = "aarch64"))]
#[no_mangle]
pub unsafe extern "C" fn __clear_cache(begin: *mut c_void, end: *mut c_void) {
    use core::arch::asm;

    let begin = begin as usize;
    let end = end as usize;
    let cache_type: usize;

    asm!(
        "mrs {cache_type}, ctr_el0",
        cache_type = out(reg) cache_type,
        options(nomem, nostack, preserves_flags),
    );

    // IDC means instruction-to-data cache coherency does not require explicit
    // data-cache cleaning to the point of unification.
    if cache_type & (1 << 28) == 0 {
        let data_cache_line_size = 4 << ((cache_type >> 16) & 0xf);
        let mut address = begin & !(data_cache_line_size - 1);

        while address < end {
            asm!(
                "dc cvau, {address}",
                address = in(reg) address,
                options(nostack, preserves_flags),
            );
            address += data_cache_line_size;
        }
    }

    asm!("dsb ish", options(nostack, preserves_flags));

    // DIC means data-to-instruction cache coherency does not require explicit
    // instruction-cache invalidation to the point of unification.
    if cache_type & (1 << 29) == 0 {
        let instruction_cache_line_size = 4 << (cache_type & 0xf);
        let mut address = begin & !(instruction_cache_line_size - 1);

        while address < end {
            asm!(
                "ic ivau, {address}",
                address = in(reg) address,
                options(nostack, preserves_flags),
            );
            address += instruction_cache_line_size;
        }
    }

    asm!("dsb ish", "isb", options(nostack, preserves_flags));
}

static mut ROC_HOST: *mut RocHost = core::ptr::null_mut();

fn set_roc_host(roc_host: *mut RocHost) {
    unsafe {
        ROC_HOST = roc_host;
    }
}

fn roc_host_ptr() -> *mut RocHost {
    unsafe {
        if ROC_HOST.is_null() {
            eprintln!("roc host error: RocHost not initialized");
            std::process::exit(1);
        }
        ROC_HOST
    }
}

pub(crate) fn roc_host() -> &'static RocHost {
    unsafe { &*roc_host_ptr() }
}

fn unit_ok_payload() -> [u8; 0] {
    []
}

fn err_str(err: impl std::fmt::Display) -> ManuallyDrop<RocStr> {
    ManuallyDrop::new(RocStr::from_str(&err.to_string(), roc_host()))
}

/// Hosted function: Host.stderr_line!
#[no_mangle]
pub extern "C" fn roc_stderr_line(message: RocStr) -> HostStderrLineResult {
    let result = writeln!(io::stderr(), "{}", message.as_str());
    unsafe { message.decref(roc_host()) };

    match result {
        Ok(()) => HostStderrLineResult {
            payload: HostStderrLineResultPayload {
                ok: unit_ok_payload(),
            },
            tag: HostStderrLineResultTag::Ok,
        },
        Err(err) => HostStderrLineResult {
            payload: HostStderrLineResultPayload { err: err_str(err) },
            tag: HostStderrLineResultTag::Err,
        },
    }
}

/// Hosted function: Host.stdin_line!
#[no_mangle]
pub extern "C" fn roc_stdin_line() -> HostStdinLineResult {
    // From the shared reader (src/stdin.rs), so waiting for input doesn't
    // stall the other tasks on this worker. The end of input is "".
    let read = match stdin::next_line() {
        stdin::Line::Text(line) => Ok(line),
        stdin::Line::End => Ok(String::new()),
        stdin::Line::TooLong => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("line too long (over {} bytes); skipped", stdin::MAX_LINE),
        )),
        stdin::Line::Failed(err) => Err(err),
    };

    match read {
        Ok(line) => {
            HostStdinLineResult {
                payload: HostStdinLineResultPayload {
                    ok: ManuallyDrop::new(RocStr::from_str(&line, roc_host())),
                },
                tag: HostStdinLineResultTag::Ok,
            }
        }
        Err(err) => HostStdinLineResult {
            payload: HostStdinLineResultPayload { err: err_str(err) },
            tag: HostStdinLineResultTag::Err,
        },
    }
}

/// Hosted function: Host.stdin_read_line!
#[no_mangle]
pub extern "C" fn roc_stdin_read_line() -> roc_platform_abi::EndOrFailedOrLineOrTooLong {
    use roc_platform_abi::{
        EndOrFailedOrLineOrTooLong as Out, EndOrFailedOrLineOrTooLongPayload as P, EndOrFailedOrLineOrTooLongTag as T,
    };
    match stdin::next_line() {
        stdin::Line::Text(line) => Out { payload: P { line: ManuallyDrop::new(RocStr::from_str(&line, roc_host())) }, tag: T::Line },
        stdin::Line::End => Out { payload: P { end: [] }, tag: T::End },
        stdin::Line::TooLong => Out { payload: P { too_long: [] }, tag: T::TooLong },
        stdin::Line::Failed(err) => Out { payload: P { failed: err_str(err) }, tag: T::Failed },
    }
}

/// Hosted function: Host.stdin_try_line!
#[no_mangle]
pub extern "C" fn roc_stdin_try_line() -> roc_platform_abi::EndOrFailedOrLineOrNotReadyOrTooLong {
    use roc_platform_abi::{
        EndOrFailedOrLineOrNotReadyOrTooLong as Out, EndOrFailedOrLineOrNotReadyOrTooLongPayload as P,
        EndOrFailedOrLineOrNotReadyOrTooLongTag as T,
    };
    match stdin::try_line() {
        None => Out { payload: P { not_ready: [] }, tag: T::NotReady },
        Some(stdin::Line::Text(line)) => Out { payload: P { line: ManuallyDrop::new(RocStr::from_str(&line, roc_host())) }, tag: T::Line },
        Some(stdin::Line::End) => Out { payload: P { end: [] }, tag: T::End },
        Some(stdin::Line::TooLong) => Out { payload: P { too_long: [] }, tag: T::TooLong },
        Some(stdin::Line::Failed(err)) => Out { payload: P { failed: err_str(err) }, tag: T::Failed },
    }
}

/// Hosted function: Host.stdout_line!
#[no_mangle]
pub extern "C" fn roc_stdout_line(message: RocStr) -> HostStdoutLineResult {
    let result = writeln!(io::stdout(), "{}", message.as_str());
    unsafe { message.decref(roc_host()) };

    match result {
        Ok(()) => HostStdoutLineResult {
            payload: HostStdoutLineResultPayload {
                ok: unit_ok_payload(),
            },
            tag: HostStdoutLineResultTag::Ok,
        },
        Err(err) => HostStdoutLineResult {
            payload: HostStdoutLineResultPayload { err: err_str(err) },
            tag: HostStdoutLineResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_alloc(length: usize, alignment: usize) -> std::ptr::NonNull<c_void> {
    alloc::alloc(roc_host_ptr(), length, alignment)
}

#[no_mangle]
pub extern "C" fn roc_dealloc(ptr: *mut c_void, alignment: usize) {
    host_dealloc(roc_host_ptr(), ptr, alignment);
}

/// Every Roc deallocation, from compiled Roc code (via `roc_dealloc`) or from
/// glue helpers (via `RocHost`), comes through here. Socket handles are routed
/// to the socket heap, which closes them; everything else is ordinary memory.
extern "C" fn host_dealloc(roc_host: *mut RocHost, ptr: *mut c_void, alignment: usize) {
    if !sockets::release(ptr) && !channels::release(ptr) && !tasks::release(ptr) {
        let _ = roc_host;
        alloc::dealloc(ptr, alignment);
    }
}

#[no_mangle]
pub extern "C" fn roc_realloc(
    ptr: *mut c_void,
    new_length: usize,
    alignment: usize,
) -> std::ptr::NonNull<c_void> {
    alloc::realloc(roc_host_ptr(), ptr, new_length, alignment)
}

#[no_mangle]
pub extern "C" fn roc_dbg(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_dbg(roc_host_ptr(), bytes, len);
}

#[no_mangle]
pub extern "C" fn roc_expect_failed(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_expect_failed(roc_host_ptr(), bytes, len);
}

#[no_mangle]
pub extern "C" fn roc_crashed(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_crashed(roc_host_ptr(), bytes, len);
}

/// Build a RocList<RocStr> from command-line arguments.
fn build_args_list(args: &[String], roc_host: &RocHost) -> RocList<RocStr> {
    if args.is_empty() {
        return RocList::empty();
    }

    let list = unsafe { RocList::<RocStr>::allocate(args.len(), roc_host) };
    let elements = list.elements;
    for (i, arg) in args.iter().enumerate() {
        let roc_str = RocStr::from_str(arg, roc_host);
        unsafe {
            elements.add(i).write(roc_str);
        }
    }
    list
}

/// C-compatible main entry point for the Roc program.
/// This is exported so the linker can find it.
///
/// The arguments come from `argc`/`argv`, not `std::env::args()`: on Linux,
/// std fills that from a startup hook that relies on the C library passing
/// argc/argv to it, which glibc does and musl doesn't, so with musl it would
/// be empty.
#[no_mangle]
pub extern "C" fn main(argc: i32, argv: *const *const std::ffi::c_char) -> i32 {
    let args = (0..argc.max(0) as usize)
        .map(|i| {
            let arg = unsafe { *argv.add(i) };
            if arg.is_null() {
                String::new()
            } else {
                unsafe { std::ffi::CStr::from_ptr(arg) }.to_string_lossy().into_owned()
            }
        })
        .collect::<Vec<_>>();
    run(&args)
}

/// Entry point for the `host` binary target, which runs without Roc's `main`.
pub fn rust_main() -> i32 {
    run(&std::env::args().collect::<Vec<_>>())
}

fn run(args: &[String]) -> i32 {
    time::init();
    // Read the limits now so a bad setting is reported at startup.
    limits::max_tasks();
    limits::max_sockets();
    limits::max_channels();
    limits::workers();
    limits::task_stack_bytes();
    limits::share_after();
    limits::log_level();
    limits::log_json();
    limits::log_buffer_bytes();

    // Leaked so it stays valid for tasks that are still running when `main!` returns.
    let roc_host: &'static mut RocHost = Box::leak(Box::new(RocHost {
        roc_alloc: alloc::alloc,
        roc_dealloc: host_dealloc,
        roc_realloc: alloc::realloc,
        ..make_roc_host(core::ptr::null_mut())
    }));
    set_roc_host(roc_host);

    let args_list = build_args_list(args, roc_host);

    // `main!` may resume on another thread (see `sched.rs`); the list is
    // only ever used by it.
    struct Args(RocList<RocStr>);
    unsafe impl Send for Args {}
    impl Args {
        fn into_list(self) -> RocList<RocStr> {
            self.0
        }
    }
    let args = Args(args_list);
    let code = sched::run_main(move || unsafe { roc_main(args.into_list()) });
    // Log lines still queued get a moment to be written.
    log::flush(std::time::Duration::from_secs(1));
    code
}
