import Foundation
import Observation
import os
import SwiftData
import SwiftUI
import UIKit
import WatchConnectivity

/// The iPhone end of WatchConnectivity. Activated at launch (App.init),
/// because the system may launch the app in the background to hand over a
/// recording. Receives files; sends the watch only acknowledgments (part
/// ids) and the application context (latest wins): the names of the recent
/// notebooks, what this app can take (`caps`), today's meetings with their
/// times and titles cut to 80 characters (docs/AUTO_RECORDING.md §8.5), and
/// quiet hours. Never audio or transcripts.
@MainActor
@Observable
final class PhoneWatchLink: NSObject {
    static let shared = PhoneWatchLink()

    /// WatchConnectivity exists on this device (not on iPad)
    let isSupported = WCSession.isSupported()
    private(set) var activated = false
    private(set) var isPaired = false
    private(set) var isWatchAppInstalled = false
    /// Recordings partly received (a paused recording whose other parts are
    /// still on their way) or not yet imported
    private(set) var arrivingCount = 0

    @ObservationIgnored var importer: WatchImporter?
    /// The newest recent-notebooks list, sent once the watch app can take it
    @ObservationIgnored private var notebooks: [String]?
    /// Today's items for the watch's Today page (today only, at most 40)
    @ObservationIgnored var todayItems: (@MainActor () -> [WatchTodayItem])?
    /// The watch's **On Apple Watch** switch: `(item id, "watch" | "iphone")`
    @ObservationIgnored var onTodayChange: (@MainActor (String, String) -> Void)?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    /// A part from the watch couldn't be read and was left on the watch (Settings → Apple Watch)
    static let unreadablePartKey = "watchUnreadablePartAt"
    nonisolated static let log = Logger(subsystem: "com.nofriction.meetings", category: "watch")

    /// The watch's notebook picker offers these (names only; `WatchTransfer`
    /// cleans and caps them). Sent with `updateApplicationContext`, so only
    /// the latest list is delivered, also while the watch app isn't running.
    /// An empty list is sent too: a notebook whose last recording was deleted
    /// leaves the watch as well.
    func sendRecentNotebooks(_ names: [String]) {
        notebooks = names
        sendContext()
    }

    /// Send the context again if anything in it changed (Today's plan, quiet
    /// hours, the notebooks). The whole context goes every time: the latest
    /// replaces the one before.
    func sendContext() {
        guard isSupported, activated, isPaired, isWatchAppInstalled else { return }
        let context = WatchTransfer.phoneContext(notebooks: notebooks ?? [], today: todayItems?() ?? [],
                                                 quietHours: UserDefaults.standard.string(forKey: AlwaysOnController.Keys.quietHours) ?? QuietHours.off)
        guard !(WCSession.default.applicationContext as NSDictionary).isEqual(to: context) else { return }
        try? WCSession.default.updateApplicationContext(context)
    }

    func activate() {
        guard isSupported, WCSession.default.delegate == nil else { return }
        // Quiet hours changed in Settings: the watch stops at them too
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhoneWatchLink.shared.sendContext() }
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Store a received part, and say what to acknowledge (nil: nothing).
    /// Only a part that passed the checks (§12: an Always on part's session,
    /// `seq`, times and length) and was stored is acknowledged; anything
    /// else stays on the watch, which keeps it and sends it again.
    nonisolated static func accept(_ file: URL, metadata raw: [String: Any], now: Date, inbox: WatchInbox) -> String? {
        guard let metadata = WatchRecordingMetadata(dictionary: raw), metadata.acceptable(now: now) else {
            log.warning("A part from the watch couldn't be read; left on the watch")
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: unreadablePartKey)
            return nil
        }
        do {
            try inbox.stage(file, metadata: metadata)
        } catch {
            return nil
        }
        // The Always on card says whether the watch listens (ids and times only)
        if metadata.isAlwaysOn {
            WatchListeningLine.record(session: metadata.recordingID, startedAt: metadata.startedAt,
                                      endedAt: metadata.endedAt, final: metadata.final)
        }
        return WatchTransfer.partKey(metadata.recordingID, metadata.part)
    }

    /// The watch's **On Apple Watch** switch (§8.5): `id` known, `recordOn`
    /// `watch` | `iphone`; anything else is ignored.
    nonisolated static func todayChange(_ userInfo: [String: Any]) -> (id: String, recordOn: String)? {
        guard userInfo[WatchTransfer.Key.todayChange] != nil else { return nil }
        guard let change = WatchTodayItem.parseChange(userInfo) else {
            log.warning("A Today change from the watch couldn't be read; ignored")
            return nil
        }
        return change
    }

    /// A recording was staged in the inbox: import it, and transcribe while
    /// the system gives us time. Anything left resumes in the foreground.
    func received() {
        guard let importer else { return }
        let box = BackgroundTaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "Import Apple Watch recording") { [weak importer] in
            importer?.cancel()
            box.end()
        }
        Task {
            await importer.processInbox()
            self.refreshInbox()
            importer.resume { box.end() }
        }
    }

    func refreshInbox() {
        arrivingCount = WatchInbox.shared.recordingCount
    }

    private func refresh(_ state: SessionState) {
        activated = state.activated
        isPaired = state.paired
        isWatchAppInstalled = state.installed
        sendContext()
    }

    fileprivate struct SessionState: Sendable {
        var activated: Bool
        var paired: Bool
        var installed: Bool

        init(_ session: WCSession) {
            activated = session.activationState == .activated
            paired = activated && session.isPaired
            installed = activated && session.isWatchAppInstalled
        }
    }

    /// Ends a UIKit background task exactly once.
    private final class BackgroundTaskBox {
        var id: UIBackgroundTaskIdentifier = .invalid
        @MainActor func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
}

extension PhoneWatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let state = SessionState(session)
        Task { @MainActor in self.refresh(state) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // The user switched watches: reactivate for the new one
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let state = SessionState(session)
        Task { @MainActor in self.refresh(state) }
    }

    /// The system deletes `file.fileURL` when this returns, so it is moved
    /// into the inbox right here, on WatchConnectivity's queue. Once it is
    /// stored, the watch is told (`WatchTransfer.Key.ack`) and only then
    /// deletes its copy. Nothing is acknowledged that wasn't stored, so the
    /// watch keeps anything the iPhone couldn't take and sends it again.
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let key = Self.accept(file.fileURL, metadata: file.metadata ?? [:], now: Date(), inbox: .shared) else { return }
        session.transferUserInfo([WatchTransfer.Key.ack: [key]])
        Task { @MainActor in self.received() }
    }

    /// The watch's **On Apple Watch** switch.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let change = Self.todayChange(userInfo) else { return }
        Task { @MainActor in
            self.onTodayChange?(change.id, change.recordOn)
            self.sendContext()
        }
    }
}

/// Keeps the watch's notebook picker in step with this iPhone's recent
/// notebooks: derived from the saved recordings (like the Record sheet's
/// chips), so adding, renaming or deleting one updates the watch.
struct WatchNotebookSync: ViewModifier {
    @Query(filter: #Predicate<Meeting> { $0.courseName != nil }, sort: \Meeting.startedAt, order: .reverse)
    private var notebookMeetings: [Meeting]

    private var recents: [String] {
        Notebook.recent(notebookMeetings.map { ($0.courseName, $0.startedAt) }, limit: WatchTransfer.maxRecentNotebooks)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { PhoneWatchLink.shared.sendRecentNotebooks(recents) }
            .onChange(of: recents) { _, names in PhoneWatchLink.shared.sendRecentNotebooks(names) }
    }
}
