//! The one start path and the one finish path (docs/AUTO_RECORDING.md §6.5).

use super::*;

async fn db() -> (std::path::PathBuf, crate::database::DatabaseManager) {
    let dir = std::env::temp_dir().join(format!("nf-start-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = crate::database::DatabaseManager::new(&dir.join("nofriction_meetings.db"))
        .await
        .unwrap();
    db.run_migrations().await.unwrap();
    (dir, db)
}

#[tokio::test]
async fn a_failed_start_leaves_no_recording() {
    let (dir, db) = db().await;
    let r: Result<(), StartError> = with_new_meeting(&db, "m-fail", "Meeting — Dec 3", || async {
        Err(StartError::Failed("capture engine refused".into()))
    })
    .await;
    assert_eq!(r, Err(StartError::Failed("capture engine refused".into())));
    assert!(
        db.get_meeting("m-fail").await.unwrap().is_none(),
        "the row made for it is gone"
    );

    let ok = with_new_meeting(&db, "m-ok", "Meeting — Dec 3", || async { Ok(7) }).await;
    assert_eq!(ok, Ok(7));
    assert!(db.get_meeting("m-ok").await.unwrap().is_some());
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn the_window_cant_claim_a_backend_start() {
    let p = crate::timed_recording::StartPlan {
        started_by: Some("today".into()),
        plan_item_id: Some("p1".into()),
        screens: Some("window".into()),
        ..Default::default()
    };
    let p = ui_plan(p);
    assert_eq!((p.started_by, p.plan_item_id), (None, None));
    let p = ui_plan(crate::timed_recording::StartPlan {
        started_by: Some("up_next".into()),
        ..Default::default()
    });
    assert_eq!(p.started_by.as_deref(), Some("up_next"));
    // The window's existing plans still parse (serde defaults)
    let p: crate::timed_recording::StartPlan =
        serde_json::from_str(r#"{"duration":"60","remember":true}"#).unwrap();
    assert_eq!((p.started_by, p.screens, p.event_id), (None, None, None));
}

#[test]
fn a_recording_is_finished_once() {
    let id = format!("m-{}", uuid::Uuid::new_v4());
    let wins: usize = std::thread::scope(|s| {
        let handles: Vec<_> = (0..16)
            .map(|_| s.spawn(|| finish_once(&id) as usize))
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).sum()
    });
    assert_eq!(wins, 1, "two stops racing finish it once");
    assert!(
        finish_once(&format!("m-{}", uuid::Uuid::new_v4())),
        "another recording is finished on its own"
    );
}

/// `end_meeting` is reached only through `finish_meeting` (every stop and
/// every Always on conversation, CLAUDE.md "Stop must reach end_meeting").
#[test]
fn end_meeting_is_called_only_in_finish_meeting() {
    let src = include_str!("mod.rs");
    let calls: Vec<usize> = src
        .match_indices("database.end_meeting")
        .map(|(i, _)| i)
        .collect();
    assert_eq!(calls.len(), 1, "one call site");
    let finish = src
        .find("pub async fn finish_meeting(")
        .expect("finish_meeting exists");
    let next_fn = src[finish + 1..]
        .find("\npub ")
        .map(|i| i + finish + 1)
        .unwrap_or(src.len());
    assert!(
        calls[0] > finish && calls[0] < next_fn,
        "the call is inside finish_meeting"
    );
    let stop = src.find("pub async fn stop_recording_core(").unwrap();
    let stop_body = &src[stop..src[stop..].find("\n}\n").map(|i| i + stop).unwrap()];
    assert!(
        stop_body.contains("finish_meeting(state"),
        "the stop path finishes the recording"
    );
    for other in [
        include_str!("today.rs"),
        include_str!("../autorecord.rs"),
        include_str!("../always_on.rs"),
    ] {
        assert!(
            !other.contains("end_meeting("),
            "only finish_meeting ends a recording"
        );
    }
}
