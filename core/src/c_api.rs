//! C ABI for the Swift app (include/fipsvnc.h). One mesh per process.
//! Every char* returned is the caller's: free with fipsvnc_free_string.

use std::ffi::{CStr, CString, c_char};
use std::sync::Mutex;

static MESH: Mutex<Option<crate::Mesh>> = Mutex::new(None);

fn s(p: *const c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok().map(str::to_owned)
}
fn out(v: String) -> *mut c_char {
    CString::new(v).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}
fn err(slot: *mut *mut c_char, e: impl std::fmt::Display) {
    if !slot.is_null() {
        unsafe { *slot = out(e.to_string()) };
    }
}

/// Start the mesh as `nsec` with `yaml` (NULL or "": the starter). Blocks up
/// to ~30 s. 0 ok, -1 bad input, -2 already running, -4 would not start.
#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_start(nsec: *const c_char, yaml: *const c_char, error_out: *mut *mut c_char) -> i32 {
    let Some(nsec) = s(nsec) else { return -1 };
    let yaml = s(yaml).filter(|y| !y.trim().is_empty()).unwrap_or_else(|| crate::config::STARTER.to_owned());
    let mut g = MESH.lock().unwrap();
    if g.is_some() {
        return -2;
    }
    match std::panic::catch_unwind(|| crate::Mesh::start(&nsec, &yaml)) {
        Ok(Ok(m)) => {
            *g = Some(m);
            0
        }
        Ok(Err(e)) => {
            err(error_out, format!("{e:#}"));
            -4
        }
        Err(_) => {
            err(error_out, "the node panicked while starting");
            -4
        }
    }
}

/// A loopback port spliced to `[npub]:port` over the mesh, or <0
/// (-1 bad npub, -3 not running, -4 failed; *error_out says why).
#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_forward(npub: *const c_char, port: u16, error_out: *mut *mut c_char) -> i32 {
    let Some(npub) = s(npub) else { return -1 };
    let g = MESH.lock().unwrap();
    let Some(m) = g.as_ref() else { return -3 };
    match m.forward(&npub, port) {
        Ok(p) => p as i32,
        Err(e) => {
            err(error_out, format!("{e:#}"));
            -1
        }
    }
}

/// Close the forward on loopback port `local` and its connection. No-op if
/// it's gone (forwards close themselves after one connection or 10 s).
#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_unforward(local: u16) {
    if let Some(m) = MESH.lock().unwrap().as_ref() {
        m.unforward(local);
    }
}

/// Status JSON ({"running":false} when stopped).
#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_status_json() -> *mut c_char {
    let g = MESH.lock().unwrap();
    out(g.as_ref().map(|m| {
        let mut v: serde_json::Value = serde_json::from_str(&m.status_json()).unwrap_or_default();
        v["running"] = true.into();
        v.to_string()
    }).unwrap_or_else(|| r#"{"running":false}"#.into()))
}

#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_stop() {
    let m = MESH.lock().unwrap().take();
    drop(m);
}

#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_generate_nsec() -> *mut c_char {
    out(crate::generate_nsec())
}

#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_npub(nsec: *const c_char) -> *mut c_char {
    s(nsec).and_then(|n| crate::npub_of(&n).ok()).map(out).unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_free_string(p: *mut c_char) {
    if !p.is_null() {
        drop(unsafe { CString::from_raw(p) });
    }
}

/// The npub's mesh address (fd…), for the FIPS Node route. NULL on a bad npub.
#[unsafe(no_mangle)]
pub extern "C" fn fipsvnc_address(npub: *const c_char) -> *mut c_char {
    s(npub).and_then(|n| crate::address_of_npub(&n).ok()).map(|a| out(a.to_string())).unwrap_or(std::ptr::null_mut())
}
