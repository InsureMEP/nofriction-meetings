//! Open at login (docs/AUTO_RECORDING.md §6.9): the app registers itself as
//! a login item with `[SMAppService mainAppService]` (macOS 13+, allowed in
//! the App Sandbox, so both flavors). Opened at login, the app starts as it
//! does today; Today and Always on run from the backend whether or not the
//! window is looked at.

use serde::Serialize;

/// `SMAppServiceStatus`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LoginStatus {
    NotRegistered,
    Enabled,
    /// Registered; the owner has to allow it in System Settings → Login Items
    RequiresApproval,
    NotFound,
}

impl LoginStatus {
    /// 0 not registered, 1 enabled, 2 requires approval, 3 not found.
    pub fn from_raw(v: isize) -> Self {
        match v {
            1 => LoginStatus::Enabled,
            2 => LoginStatus::RequiresApproval,
            3 => LoginStatus::NotFound,
            _ => LoginStatus::NotRegistered,
        }
    }
}

/// The wire error (§11): the system's own words.
pub fn failed(description: &str) -> String {
    format!("LOGIN_ITEM_FAILED: {}", description.trim())
}

#[cfg(target_os = "macos")]
mod mac {
    use objc::runtime::{Class, Object, BOOL, NO};
    use objc::{class, msg_send, sel, sel_impl};

    #[link(name = "ServiceManagement", kind = "framework")]
    extern "C" {}

    fn ns_text(s: *mut Object) -> Option<String> {
        if s.is_null() {
            return None;
        }
        unsafe {
            let utf8: *const std::os::raw::c_char = msg_send![s, UTF8String];
            if utf8.is_null() {
                return None;
            }
            Some(
                std::ffi::CStr::from_ptr(utf8)
                    .to_string_lossy()
                    .into_owned(),
            )
        }
    }

    /// `[SMAppService mainAppService]`. The framework is linked; if the
    /// class still isn't loaded, load the framework bundle once.
    fn service() -> Result<*mut Object, String> {
        let cls = match Class::get("SMAppService") {
            Some(c) => c,
            None => unsafe {
                let path: *mut Object = msg_send![class!(NSString),
                    stringWithUTF8String: c"/System/Library/Frameworks/ServiceManagement.framework".as_ptr()];
                let bundle: *mut Object = msg_send![class!(NSBundle), bundleWithPath: path];
                if !bundle.is_null() {
                    let _: BOOL = msg_send![bundle, load];
                }
                Class::get("SMAppService")
                    .ok_or_else(|| super::failed("Open at login needs macOS 13 or later"))?
            },
        };
        let svc: *mut Object = unsafe { msg_send![cls, mainAppService] };
        if svc.is_null() {
            return Err(super::failed("The login item service isn't available"));
        }
        Ok(svc)
    }

    pub fn status() -> Result<isize, String> {
        let svc = service()?;
        Ok(unsafe { msg_send![svc, status] })
    }

    /// `[SMAppService openSystemSettingsLoginItems]`.
    pub fn open_settings() -> Result<(), String> {
        service()?;
        let cls = Class::get("SMAppService").ok_or_else(|| super::failed("Login items aren't available"))?;
        let _: () = unsafe { msg_send![cls, openSystemSettingsLoginItems] };
        Ok(())
    }

    pub fn set(enabled: bool) -> Result<(), String> {
        let svc = service()?;
        let mut error: *mut Object = std::ptr::null_mut();
        let ok: BOOL = unsafe {
            if enabled {
                msg_send![svc, registerAndReturnError: &mut error]
            } else {
                msg_send![svc, unregisterAndReturnError: &mut error]
            }
        };
        if ok != NO {
            return Ok(());
        }
        let description = if error.is_null() {
            None
        } else {
            ns_text(unsafe { msg_send![error, localizedDescription] })
        };
        Err(super::failed(
            &description.unwrap_or_else(|| "The system refused the change".into()),
        ))
    }
}

/// Is noFriction a login item?
pub fn status() -> Result<LoginStatus, String> {
    #[cfg(target_os = "macos")]
    {
        mac::status().map(LoginStatus::from_raw)
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(failed("Open at login is only on the Mac"))
    }
}

/// System Settings → Login Items, where a login item that "requires
/// approval" is allowed (§5.1).
pub fn open_settings() -> Result<(), String> {
    #[cfg(target_os = "macos")]
    {
        mac::open_settings()
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(failed("Open at login is only on the Mac"))
    }
}

/// Turn Open at login on or off; the new status, or the system's message.
pub fn set(enabled: bool) -> Result<LoginStatus, String> {
    #[cfg(target_os = "macos")]
    {
        if let Err(e) = mac::set(enabled) {
            log::warn!(
                "Open at login: couldn't turn it {} ({})",
                if enabled { "on" } else { "off" },
                e
            );
            return Err(e);
        }
        log::info!(
            "Open at login: turned {}",
            if enabled { "on" } else { "off" }
        );
        status()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = enabled;
        Err(failed("Open at login is only on the Mac"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn statuses_and_errors() {
        assert_eq!(LoginStatus::from_raw(0), LoginStatus::NotRegistered);
        assert_eq!(LoginStatus::from_raw(1), LoginStatus::Enabled);
        assert_eq!(LoginStatus::from_raw(2), LoginStatus::RequiresApproval);
        assert_eq!(LoginStatus::from_raw(3), LoginStatus::NotFound);
        assert_eq!(LoginStatus::from_raw(-1), LoginStatus::NotRegistered);
        assert_eq!(
            serde_json::to_value(LoginStatus::RequiresApproval).unwrap(),
            serde_json::json!("requires_approval")
        );
        assert_eq!(
            failed(" Operation not permitted "),
            "LOGIN_ITEM_FAILED: Operation not permitted"
        );
    }
}
