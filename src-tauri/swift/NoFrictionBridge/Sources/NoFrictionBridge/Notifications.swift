// Notification permission + "app became active" observer.
//
// Notifications themselves are posted by tauri-plugin-notification. This
// file only (1) asks macOS for permission at a sensible moment (the first
// recording, not at launch) and (2) tells Rust when the app is activated,
// which is what clicking one of our notifications does — Rust then shows
// and focuses the main window (it may be hidden: closing it only hides it).
// Neither needs an entitlement and both work in the App Sandbox.
// (3) The automatic "recording started" notifications are posted here, with
// a Copy recording notice action (nf_notify_with_copy).

import AppKit
import Foundation
import UserNotifications

/// UNUserNotificationCenter throws an Objective-C exception when the process
/// isn't a bundled .app (e.g. `cargo run`/`tauri dev`), so only use it there.
private func nfIsBundledApp() -> Bool {
    Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
}

/// Ask for alert/sound permission. Result: `{"ok":true,"granted":Bool,"asked":Bool}`.
/// macOS shows its prompt only the first time; later calls just report.
@_cdecl("nf_notifications_request")
public func nf_notifications_request(_ ctx: UnsafeMutableRawPointer?, _ cb: NFCallback) {
    let context = NFContext(ptr: ctx, cb: cb)
    guard nfIsBundledApp() else {
        context.send(["ok": true, "granted": false, "asked": false, "reason": "not_bundled"])
        return
    }
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
        if let error = error {
            context.send(["ok": false, "error": "\(error.localizedDescription)"])
        } else {
            context.send(["ok": true, "granted": granted, "asked": true])
        }
    }
}

private final class NFActivationObserver: @unchecked Sendable {
    let cb: NFCallback
    var token: NSObjectProtocol?
    init(cb: NFCallback) { self.cb = cb }
}

private var nfActivationObserver: NFActivationObserver?

/// Call `cb(nil, "{}")` on the main thread every time the app becomes
/// active. Registering again replaces the previous observer.
@_cdecl("nf_observe_app_activation")
public func nf_observe_app_activation(_ cb: NFCallback) {
    let register = {
        if let old = nfActivationObserver?.token {
            NotificationCenter.default.removeObserver(old)
        }
        let observer = NFActivationObserver(cb: cb)
        observer.token = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            "{}".withCString { observer.cb(nil, $0) }
        }
        nfActivationObserver = observer
    }
    if Thread.isMainThread {
        register()
    } else {
        DispatchQueue.main.async(execute: register)
    }
}
// MARK: - Start notifications with "Copy recording notice"

private let nfStartedCategory = "NF_RECORDING_STARTED"
private let nfCopyNoticeAction = "copy-notice"

/// Owns the UNUserNotificationCenter delegate for the start notifications:
/// the Copy recording notice action calls back into Rust; everything else
/// (a click activates the app) is left to the activation observer.
private final class NFStartedDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    var cb: NFCallback
    init(cb: NFCallback) { self.cb = cb }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == nfCopyNoticeAction {
            let cb = self.cb
            DispatchQueue.main.async {
                "{\"action\":\"copy-notice\"}".withCString { cb(nil, $0) }
            }
        }
        completionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
private var nfStartedDelegate: NFStartedDelegate?
private let nfStartedLock = NSLock()

/// Post a "recording started" notification with a Copy recording notice
/// action (`actionTitle`). `cb(nil, "{\"action\":\"copy-notice\"}")` runs on
/// the main thread when the action is chosen. Returns false when it can't
/// post here (not a bundled .app); the caller then posts as usual. If macOS
/// refuses it later, `cb(nil, {"action":"failed","title":…,"body":…})` so
/// the caller can post it as usual then.
@_cdecl("nf_notify_with_copy")
public func nf_notify_with_copy(
    _ titlePtr: UnsafePointer<CChar>?,
    _ bodyPtr: UnsafePointer<CChar>?,
    _ actionTitlePtr: UnsafePointer<CChar>?,
    _ cb: NFCallback
) -> Bool {
    guard nfIsBundledApp(), let titlePtr, let bodyPtr, let actionTitlePtr else { return false }
    let title = String(cString: titlePtr)
    let body = String(cString: bodyPtr)
    let actionTitle = String(cString: actionTitlePtr)
    let center = UNUserNotificationCenter.current()
    nfStartedLock.lock()
    defer { nfStartedLock.unlock() }
    if nfStartedDelegate == nil {
        let delegate = NFStartedDelegate(cb: cb)
        nfStartedDelegate = delegate
        center.delegate = delegate
        let action = UNNotificationAction(identifier: nfCopyNoticeAction, title: actionTitle, options: [])
        let category = UNNotificationCategory(
            identifier: nfStartedCategory,
            actions: [action],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    } else {
        nfStartedDelegate?.cb = cb
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.categoryIdentifier = nfStartedCategory
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    center.add(request) { error in
        guard let error else { return }
        NSLog("noFriction: couldn't post a start notification (%@)", error.localizedDescription)
        // The start notice must still appear: Rust posts it the usual way
        let payload: [String: String] = ["action": "failed", "title": title, "body": body]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        json.withCString { cb(nil, $0) }
    }
    return true
}
