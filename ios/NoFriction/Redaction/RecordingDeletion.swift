import Foundation
import SwiftData

/// Delete recording: everything of one recording, everywhere on this
/// iPhone (docs/REDACTION.md "Deleting a whole meeting"). Used by the
/// recording's Delete and by Sync when the Mac deleted it (docs/SYNC.md).
@MainActor
enum RecordingDeletion {
    /// Always on on this iPhone (the one listening), told first when its open
    /// conversation is deleted (docs/AUTO_RECORDING.md §10.1)
    static weak var alwaysOn: AlwaysOnController?

    static func delete(_ meeting: Meeting, context: ModelContext, redactions: RedactionCenter?, screenCapture: ScreenCaptureCenter?) {
        // The open Always on conversation: it stops being written (its part
        // being written is closed) before its files go
        alwaysOn?.forget(meeting.id)
        redactions?.discardPending(for: meeting)
        // A package made for sharing holds a copy of it (docs/EXPORT.md)
        ExportPackage.clearWorkFolder()
        if let name = meeting.audioFileName { try? FileManager.default.removeItem(at: Storage.audio.appending(path: name)) }
        // And any file under the recording's own names: a Strike from the Mac
        // that was rewriting the audio while it was removed to save space
        // (Settings → Storage) can leave one that no property points to
        for name in SpacePrune.audioFileNames(of: meeting) {
            try? FileManager.default.removeItem(at: Storage.audio.appending(path: name))
        }
        // An Apple Watch recording: any copy still staged from the watch goes
        // too, and the import log keeps a re-delivery from bringing it back
        if let id = meeting.sourceRecordingID.flatMap(UUID.init(uuidString:)) { WatchInbox.shared.remove(id) }
        // An Always on conversation still in 5-minute parts (docs/AUTO_RECORDING.md §10.1)
        for part in meeting.audioParts { try? FileManager.default.removeItem(at: Storage.audio.appending(path: part.file)) }
        // A watch conversation still being made: the session's audio up to
        // now isn't imported into another conversation
        if let session = meeting.audioParts.lazy.compactMap({ AlwaysOnImporter.session(ofPartFile: $0.file) }).first {
            WatchAlwaysOnDeletions.shared.record(session, until: Date())
        }
        for s in meeting.snapshots { try? FileManager.default.removeItem(at: s.fileURL) }
        // Screen capture: app audio still waiting to be transcribed, and any
        // broadcast files of this recording still in the shared container
        screenCapture?.purge(meeting)
        // Chat answers that cited this recording go with it (docs/TOPICS_AND_CHAT.md)
        ChatStore.purge(meetingID: meeting.id, title: meeting.title, deleted: true, context: context)
        // Your day notes made from it go too (docs/AUTO_RECORDING.md §10.1)
        DayNoteStore.purge(meetingID: meeting.id, context: context)
        context.delete(meeting)
        try? context.save()
    }
}
