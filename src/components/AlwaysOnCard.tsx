// Always on, on the idle Record screen: the microphone stays on and every
// conversation is written down on this Mac as it is said (Whisper), each one
// saved as a Personal recording in the Always on notebook. The card shows
// Listening with a level meter, the current conversation's lines, Type a
// note (into the current conversation, starting one if none is open),
// Pause for 1 hour and Turn off, and the reason when paused. Off, it is one
// row with a switch and Not now (then hidden; the menu bar still turns it
// on). The first time, the Always on notice (Continue / Not now).
// docs/AUTO_RECORDING.md §5.5, §6.7.
import { useCallback, useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { MicIcon } from "./icons";
import { LiveTranscriptView } from "./LiveTranscript";
import { NoteComposer } from "./NoteComposer";
import { NoticeDialog, Switch, readFlag, writeFlag } from "./TodayCard";
import type { LiveTranscript } from "../hooks/useTranscripts";
import type { TranscriptEvent } from "../lib/tauri";
import { splitMarkers, type StoredMarker, type TypedNote } from "../lib/studyLogic";
import { notifyMarkersChanged } from "../lib/study";
import { ALWAYS_ON_CHANGED_EVENT, ALWAYS_ON_LEVEL_EVENT, TRAY_ALWAYS_ON_EVENT, alwaysOnApi, onEvent } from "../lib/today";
import { ALWAYS_ON_NOTICE, alwaysOnError, alwaysOnLine, type AlwaysOnView } from "../lib/todayLogic";
import "./TodayCard.css";

const errText = (e: unknown) => (e instanceof Error ? e.message : String(e));
/** Not now on the off row, kept on this Mac. */
const ALWAYS_ON_OFFER_DISMISSED = "nf.alwaysOnOfferDismissed";

/** The Always on status, kept fresh. */
export function useAlwaysOn() {
    const [view, setView] = useState<AlwaysOnView | null>(null);
    const load = useCallback(() => {
        alwaysOnApi
            .status()
            .then(setView)
            .catch(() => {});
    }, []);
    useEffect(() => {
        load();
        const off = onEvent(ALWAYS_ON_CHANGED_EVENT, load);
        window.addEventListener("focus", load);
        return () => {
            off();
            window.removeEventListener("focus", load);
        };
    }, [load]);
    return { view, setView, reload: load };
}

/** The lines heard while Always on listens (the last 40), and how loud it is now. */
function useHeard(listening: boolean) {
    const [lines, setLines] = useState<LiveTranscript[]>([]);
    const [level, setLevel] = useState(0);
    const n = useRef(0);
    useEffect(() => {
        if (!listening) {
            setLevel(0);
            return;
        }
        // The microphone's level (always_on_level, about 10 times a second)
        const offLevel = onEvent<{ level: number }>(ALWAYS_ON_LEVEL_EVENT, (p) => {
            const l = Number(p?.level);
            setLevel(Number.isFinite(l) ? Math.max(0, Math.min(1, l)) : 0);
        });
        const off = onEvent<TranscriptEvent>("live_transcript", (p) => {
            const text = p.text?.trim();
            if (!text) return;
            const at = p.start && p.start > 1e9 ? new Date(p.start * 1000) : new Date();
            const key = p.utterance_id ?? null;
            setLines((prev) => {
                const rest = prev.filter((l) => l.isFinal || (key !== null && l.utteranceId !== key));
                const line: LiveTranscript = {
                    id: p.is_final ? `ao-${++n.current}` : `ao-interim-${key ?? ""}`,
                    text,
                    timestamp: at,
                    isFinal: p.is_final,
                    confidence: p.confidence,
                    speaker: p.speaker ?? null,
                    utteranceId: key,
                };
                return [...rest, line].slice(-40);
            });
        });
        return () => {
            off();
            offLevel();
        };
    }, [listening]);
    return { lines, level, clear: () => setLines([]) };
}

interface DownloadProgress {
    downloaded_bytes: number;
    total_bytes: number;
    done: boolean;
    error: string | null;
}

export function AlwaysOnCard() {
    const { view, setView, reload } = useAlwaysOn();
    const [notice, setNotice] = useState(false);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState<{ text: string; download: boolean } | null>(null);
    const [downloadPct, setDownloadPct] = useState<number | null>(null);
    const [notes, setNotes] = useState<TypedNote[]>([]);
    const [dismissed, setDismissed] = useState(() => readFlag(ALWAYS_ON_OFFER_DISMISSED));
    const listening = view?.state === "listening";
    const heard = useHeard(!!view?.enabled);

    const turnOn = useCallback(
        async (accepted: boolean, loginError: string | null = null) => {
            setBusy(true);
            setError(null);
            try {
                setView(await alwaysOnApi.set(true, accepted));
                setNotice(false);
                if (loginError) setError({ text: loginError, download: false });
            } catch (e) {
                const why = alwaysOnError(e);
                if (why.notice) setNotice(true);
                else {
                    setNotice(false);
                    setError({ text: why.text, download: why.download });
                }
            } finally {
                setBusy(false);
            }
        },
        [setView],
    );

    const start = useCallback(() => {
        if (view && !view.notice_accepted) setNotice(true);
        else void turnOn(false);
    }, [view, turnOn]);

    // The tray's Always on: the notice, or why it couldn't start
    useEffect(() => onEvent(TRAY_ALWAYS_ON_EVENT, start), [start]);

    // A new conversation: its notes start empty
    const conversation = view?.conversation ?? null;
    useEffect(() => setNotes([]), [conversation]);
    useEffect(() => {
        if (!view?.enabled) heard.clear();
    }, [view?.enabled]); // eslint-disable-line react-hooks/exhaustive-deps

    const act = async (fn: () => Promise<AlwaysOnView>) => {
        setBusy(true);
        setError(null);
        try {
            setView(await fn());
        } catch (e) {
            setError({ text: alwaysOnError(e).text, download: false });
            reload();
        } finally {
            setBusy(false);
        }
    };

    // Always on needs the speech model: download it here, then start
    const download = async () => {
        setError(null);
        setDownloadPct(0);
        const off = onEvent<DownloadProgress>("whisper_download_progress", (p) => {
            if (p.error) {
                setDownloadPct(null);
                setError({ text: `Couldn't download the speech model: ${p.error}`, download: true });
            } else if (p.done) {
                setDownloadPct(null);
                off();
                void turnOn(true);
            } else if (p.total_bytes) setDownloadPct(Math.round((p.downloaded_bytes / p.total_bytes) * 100));
        });
        try {
            const status = await invoke<{ preferred_model: string }>("get_local_stt_status");
            await invoke("download_whisper_model", { model: status.preferred_model });
        } catch (e) {
            off();
            setDownloadPct(null);
            setError({ text: `Couldn't download the speech model: ${errText(e)}`, download: true });
        }
    };

    if (!view) return null;

    const noticeDialog = notice && (
        <NoticeDialog
            title="Always on"
            text={ALWAYS_ON_NOTICE}
            busy={busy}
            loginOption
            onContinue={(loginError) => void turnOn(true, loginError)}
            onNotNow={() => setNotice(false)}
        />
    );

    const errorLine = error && (
        <p className="tday__error" role="alert">
            {error.text}{" "}
            {error.download &&
                (downloadPct === null ? (
                    <button type="button" className="tday-link" onClick={() => void download()}>
                        Download the speech model
                    </button>
                ) : (
                    <span>Downloading… {downloadPct}%</span>
                ))}
        </p>
    );

    if (!view.enabled) {
        // Not now hides it; the menu bar's Always on still opens the notice
        if (dismissed && !error && !notice && downloadPct === null) return null;
        return (
            <section className="tday aocard is-off" aria-label="Always on">
                <div className="aocard__offer">
                    <MicIcon size={14} strokeWidth={1.75} />
                    <div className="aocard__offer-text">
                        <span className="tday__name">Always on</span>
                        <p className="tday__line">{busy ? "Starting…" : "Write down every conversation on this Mac."}</p>
                    </div>
                    {!dismissed && (
                        <button
                            type="button"
                            className="tday-btn is-quiet is-small"
                            onClick={() => {
                                writeFlag(ALWAYS_ON_OFFER_DISMISSED);
                                setDismissed(true);
                            }}
                        >
                            Not now
                        </button>
                    )}
                    <Switch checked={false} label="Always on" disabled={busy || downloadPct !== null} onChange={(next) => next && start()} />
                </div>
                {errorLine}
                {noticeDialog}
            </section>
        );
    }

    const paused = view.state === "paused";
    // "Microphone unavailable" and "Couldn't save" come back with Try again
    const retry = paused && (view.reason === "mic" || view.reason === "couldnt_save");
    return (
        <section className={`tday aocard is-${view.state}`} aria-label="Always on">
            <header className="tday__head">
                <MicIcon size={14} strokeWidth={1.75} />
                <span className="tday__name">Always on</span>
                <span className="tday__summary" role="status">
                    {listening && <span className="aocard__dot" aria-hidden />}
                    {alwaysOnLine(view)}
                </span>
                {listening && (
                    <span className="aocard__meter" role="meter" aria-label="Level" aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(heard.level * 100)}>
                        <span className="aocard__meter-fill" style={{ transform: `scaleX(${Math.max(0.04, heard.level)})` }} />
                    </span>
                )}
            </header>
            {view.waiting_lines > 0 && <p className="tday__note">{view.waiting_lines} lines are waiting to be saved.</p>}
            {listening && (
                <>
                    <div className="aocard__lines">
                        {heard.lines.length === 0 && notes.length === 0 ? (
                            <p className="tday__line">Nothing said yet. Lines appear here as they're spoken.</p>
                        ) : (
                            <LiveTranscriptView isRecording transcripts={heard.lines} notes={notes} />
                        )}
                    </div>
                    {/* Into the current conversation; a note starts one if none is open */}
                    <NoteComposer
                        meetingId={view.conversation}
                        onSaved={(row: StoredMarker) => {
                            const [note] = splitMarkers([row]).notes;
                            if (note) setNotes((prev) => (prev.some((n) => n.id === note.id) ? prev : [...prev, note]));
                            notifyMarkersChanged(row.meeting_id);
                            reload();
                        }}
                    />
                </>
            )}
            {errorLine}
            <div className="aocard__actions">
                {paused ? (
                    <button type="button" className="tday-btn" onClick={() => void act(alwaysOnApi.resume)} disabled={busy}>
                        {retry ? "Try again" : "Resume"}
                    </button>
                ) : (
                    <button type="button" className="tday-btn" onClick={() => void act(alwaysOnApi.pause)} disabled={busy || view.state === "starting"}>
                        Pause for 1 hour
                    </button>
                )}
                <button type="button" className="tday-btn is-quiet" onClick={() => void act(() => alwaysOnApi.set(false, false))} disabled={busy}>
                    Turn off
                </button>
            </div>
            {noticeDialog}
        </section>
    );
}
