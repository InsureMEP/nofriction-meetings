// Settings for Today and Always on (docs/AUTO_RECORDING.md §5.1-§5.6, §6.9):
// Recording → Starting → Plan today from my calendar and Open at login;
// Recording → Rules and the meeting apps on this Mac (while Today is on),
// Always on, Quiet hours (while Always on is on), Keep Always on for and the
// recording notice. Every value is checked
// again by the backend (commands/today.rs, commands/always_on.rs).
import { useCallback, useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { ask } from "@tauri-apps/plugin-dialog";
import { NoticeDialog } from "../../components/TodayCard";
import { getCalendarAccessStatus, requestCalendarAccess } from "../../lib/tauri";
import {
    ALWAYS_ON_CHANGED_EVENT,
    TODAY_CHANGED_EVENT,
    alwaysOnApi,
    loginItemApi,
    onEvent,
    recordingNoticeApi,
    todayApi,
} from "../../lib/today";
import {
    ALWAYS_ON_NOTICE,
    DEFAULT_QUIET_HOURS,
    DEFAULT_KEEP,
    KEEP_CHOICES,
    MAX_RECORDING_NOTICE,
    TODAY_NOTICE,
    alwaysOnError,
    errorCode,
    errorText,
    keepConfirm,
    meetingAppsLine,
    parseQuietHours,
    quietHoursText,
    ruleLine,
    type AlwaysOnView,
    type InstalledApp,
    type LoginStatus,
    type Rule,
} from "../../lib/todayLogic";
import "./StorageSettings.css";

type ShowToast = (text: string, error?: boolean) => void;

function Toggle({ on, label, onChange, disabled = false }: { on: boolean; label: string; onChange: (next: boolean) => void; disabled?: boolean }) {
    return (
        <div
            className={`toggle-switch ${on ? "active" : ""}${disabled ? " is-disabled" : ""}`}
            onClick={() => !disabled && onChange(!on)}
            role="switch"
            aria-checked={on}
            aria-label={label}
            aria-disabled={disabled || undefined}
            tabIndex={0}
            onKeyDown={(e) => {
                if (!disabled && (e.key === " " || e.key === "Enter")) {
                    e.preventDefault();
                    onChange(!on);
                }
            }}
        >
            <div className="toggle-knob" />
        </div>
    );
}

// ── Starting → Plan today from my calendar ──────────────────────────────

export function PlanTodayRow({ showToast }: { showToast: ShowToast }) {
    const [enabled, setEnabled] = useState<boolean | null>(null);
    const [notice, setNotice] = useState(false);
    const [busy, setBusy] = useState(false);

    useEffect(() => {
        const load = () =>
            todayApi
                .get()
                .then((v) => setEnabled(v.enabled))
                .catch(() => setEnabled(false));
        load();
        return onEvent(TODAY_CHANGED_EVENT, load);
    }, []);

    const turn = async (next: boolean, noticeAccepted: boolean) => {
        setBusy(true);
        try {
            // Turning it on is the owner's own act: the one place this feature
            // lets macOS ask for the calendar, and only if it never asked
            if (next && noticeAccepted && (await getCalendarAccessStatus().catch(() => "unknown")) === "not_determined") {
                await requestCalendarAccess().catch(() => false);
            }
            const v = await todayApi.setEnabled(next, noticeAccepted);
            setEnabled(v.enabled);
            setNotice(false);
            if (v.error && errorCode(v.error) === "CALENDAR_DENIED") showToast("Today is on, but noFriction can't read your calendar", true);
        } catch (e) {
            if (errorCode(e) === "NOTICE_REQUIRED") setNotice(true);
            else showToast(`Couldn't save: ${errorText(e)}`, true);
        } finally {
            setBusy(false);
        }
    };

    return (
        <>
            <div className="settings-row">
                <div className="settings-label">
                    <span className="label-main">Plan today from my calendar</span>
                    <span className="label-sub">
                        Once a day, the day's meetings are listed on the Record screen. The ones you leave on record by themselves when
                        they start, and stop when they're over.
                    </span>
                </div>
                <Toggle
                    on={!!enabled}
                    label="Plan today from my calendar"
                    disabled={enabled === null || busy}
                    onChange={(next) => void turn(next, false)}
                />
            </div>
            {notice && (
                <NoticeDialog
                    title="Plan today from my calendar"
                    text={TODAY_NOTICE}
                    busy={busy}
                    loginOption
                    onContinue={(loginError) => {
                        if (loginError) showToast(loginError, true);
                        void turn(true, true);
                    }}
                    onNotNow={() => setNotice(false)}
                />
            )}
        </>
    );
}

// ── Rules, Always on, Quiet hours, Keep Always on for, the notice ───────

export function TodaySettings({ showToast }: { showToast: ShowToast }) {
    // Rules only matter while Today is on
    const [todayOn, setTodayOn] = useState(false);
    useEffect(() => {
        const load = () =>
            todayApi
                .get()
                .then((v) => setTodayOn(v.enabled))
                .catch(() => setTodayOn(false));
        load();
        return onEvent(TODAY_CHANGED_EVENT, load);
    }, []);
    return (
        <>
            {todayOn && <RulesSection showToast={showToast} />}
            <AlwaysOnSection showToast={showToast} />
            <RecordingNoticeSection showToast={showToast} />
        </>
    );
}

function RulesSection({ showToast }: { showToast: ShowToast }) {
    const [rules, setRules] = useState<Rule[] | null>(null);
    const [apps, setApps] = useState<InstalledApp[] | null>(null);
    const load = useCallback(() => {
        todayApi
            .rules()
            .then(setRules)
            .catch(() => setRules([]));
    }, []);
    useEffect(() => {
        load();
        todayApi
            .meetingApps()
            .then(setApps)
            .catch(() => setApps([]));
        return onEvent(TODAY_CHANGED_EVENT, load);
    }, [load]);

    const remove = async (r: Rule) => {
        setRules((list) => list?.filter((x) => x.id !== r.id) ?? null);
        try {
            await todayApi.deleteRule(r.id);
        } catch (e) {
            showToast(`Couldn't delete the rule: ${errorText(e)}`, true);
            load();
        }
    };

    return (
        <section className="settings-section">
            <h3>Rules</h3>
            <p className="section-desc">
                Which meetings Today turns on or off by itself. Add one from a meeting in Today on the Record screen. A switch you set by
                hand always wins.
            </p>
            {rules && rules.length === 0 && <p className="section-desc">No rules yet.</p>}
            {rules?.map((r) => (
                <div className="settings-row" key={r.id}>
                    <div className="settings-label">
                        <span className="label-main">{ruleLine(r)}</span>
                    </div>
                    <button className="btn-secondary" onClick={() => void remove(r)} aria-label={`Delete the rule ${ruleLine(r)}`}>
                        Delete
                    </button>
                </div>
            ))}
            {apps && (
                <p className="section-desc" style={{ marginTop: 12 }}>
                    {meetingAppsLine(apps)}. Meeting window screens follow these apps.
                </p>
            )}
        </section>
    );
}

function AlwaysOnSection({ showToast }: { showToast: ShowToast }) {
    const [view, setView] = useState<AlwaysOnView | null>(null);
    const [notice, setNotice] = useState(false);
    const [busy, setBusy] = useState(false);
    const [quietFrom, setQuietFrom] = useState("21:00");
    const [quietTo, setQuietTo] = useState("07:00");

    const load = useCallback(() => {
        alwaysOnApi
            .status()
            .then((v) => {
                setView(v);
                const q = parseQuietHours(v.quiet_hours);
                if (q) {
                    setQuietFrom(q[0]);
                    setQuietTo(q[1]);
                }
            })
            .catch(() => {});
    }, []);
    useEffect(() => {
        load();
        return onEvent(ALWAYS_ON_CHANGED_EVENT, load);
    }, [load]);

    const turn = async (next: boolean, noticeAccepted: boolean) => {
        setBusy(true);
        try {
            setView(await alwaysOnApi.set(next, noticeAccepted));
            setNotice(false);
        } catch (e) {
            const why = alwaysOnError(e);
            if (why.notice) setNotice(true);
            else {
                setNotice(false);
                showToast(why.text, true);
            }
        } finally {
            setBusy(false);
        }
    };

    const saveQuiet = async (value: string) => {
        try {
            const saved = await alwaysOnApi.setQuietHours(value);
            setView((v) => (v ? { ...v, quiet_hours: saved } : v));
        } catch (e) {
            showToast(`Couldn't save quiet hours: ${errorText(e)}`, true);
            load();
        }
    };

    const chooseKeep = async (value: string) => {
        if (!view || value === view.keep) return;
        try {
            if (value !== "forever") {
                const count = await alwaysOnApi.keepPreview(value);
                const ok = await ask(keepConfirm(value, count), {
                    title: "Keep Always on for",
                    okLabel: count > 0 ? "Delete" : "Continue",
                    cancelLabel: "Cancel",
                    kind: "warning",
                });
                if (!ok) return;
            }
            const r = await alwaysOnApi.setKeep(value);
            setView((v) => (v ? { ...v, keep: r.keep, not_removed: r.failed } : v));
            if (r.waiting) showToast("Saved. Older recordings are removed once the recording stops.");
            else if (r.removed > 0) showToast(r.removed === 1 ? "1 recording removed" : `${r.removed} recordings removed`);
            else showToast("Saved");
        } catch (e) {
            showToast(`Couldn't save: ${errorText(e)}`, true);
            load();
        }
    };

    if (!view) return null;
    const quietOn = parseQuietHours(view.quiet_hours) !== null;

    return (
        <section className="settings-section">
            <h3>Always on</h3>
            <div className="settings-row">
                <div className="settings-label">
                    <span className="label-main">Always on</span>
                    <span className="label-sub">
                        Keeps the microphone on and writes down every conversation on this Mac as it's said. Each one is saved in the
                        Always on notebook. It pauses while the Mac sleeps, on low battery and in quiet hours.
                    </span>
                </div>
                <Toggle on={view.enabled} label="Always on" disabled={busy} onChange={(next) => (next && !view.notice_accepted ? setNotice(true) : void turn(next, false))} />
            </div>
            {view.enabled && (
            <div className="settings-row">
                <div className="settings-label">
                    <span className="label-main">Quiet hours</span>
                    <span className="label-sub">{quietOn ? `Always on doesn't listen from ${quietHoursText(view.quiet_hours)}.` : "Always on doesn't listen between the times you choose."} Today still records.</span>
                </div>
                <div className="settings-path">
                    {quietOn && (
                        <>
                            <input
                                type="time"
                                className="space-select"
                                style={{ width: 108, minWidth: 0, flex: "none" }}
                                value={quietFrom}
                                aria-label="Quiet hours start"
                                onChange={(e) => setQuietFrom(e.target.value)}
                                onBlur={() => quietFrom !== quietTo && void saveQuiet(`${quietFrom}-${quietTo}`)}
                            />
                            <span className="label-sub">to</span>
                            <input
                                type="time"
                                className="space-select"
                                style={{ width: 108, minWidth: 0, flex: "none" }}
                                value={quietTo}
                                aria-label="Quiet hours end"
                                onChange={(e) => setQuietTo(e.target.value)}
                                onBlur={() => quietFrom !== quietTo && void saveQuiet(`${quietFrom}-${quietTo}`)}
                            />
                        </>
                    )}
                    <Toggle
                        on={quietOn}
                        label="Quiet hours"
                        onChange={(next) => void saveQuiet(next ? (quietFrom !== quietTo ? `${quietFrom}-${quietTo}` : DEFAULT_QUIET_HOURS) : "off")}
                    />
                </div>
            </div>
            )}
            <div className="settings-row">
                <div className="settings-label">
                    <span className="label-main">Keep Always on for</span>
                    <span className="label-sub">
                        {view.keep === DEFAULT_KEEP
                            ? "Always on recordings you never opened, marked, typed a note into or used in Your day are deleted after 90 days, with everything made from them. Meetings keep your Storage settings."
                            : "Older Always on recordings are deleted, with everything made from them. Meetings keep your Storage settings."}
                        {view.not_removed > 0 && ` ${view.not_removed === 1 ? "1 recording" : `${view.not_removed} recordings`} couldn't be removed.`}
                    </span>
                </div>
                <select className="space-select" value={view.keep} onChange={(e) => void chooseKeep(e.target.value)} aria-label="Keep Always on for">
                    {KEEP_CHOICES.map((k) => (
                        <option key={k.value} value={k.value}>
                            {k.label}
                        </option>
                    ))}
                </select>
            </div>
            {notice && (
                <NoticeDialog
                    title="Always on"
                    text={ALWAYS_ON_NOTICE}
                    busy={busy}
                    loginOption
                    onContinue={(loginError) => {
                        if (loginError) showToast(loginError, true);
                        void turn(true, true);
                    }}
                    onNotNow={() => setNotice(false)}
                />
            )}
        </section>
    );
}

function RecordingNoticeSection({ showToast }: { showToast: ShowToast }) {
    const [text, setText] = useState<string | null>(null);
    const [saved, setSaved] = useState("");
    useEffect(() => {
        recordingNoticeApi
            .get()
            .then((t) => {
                setText(t);
                setSaved(t);
            })
            .catch(() => {});
    }, []);
    if (text === null) return null;
    const save = async () => {
        const t = text.trim();
        if (t === saved) return;
        if (!t) {
            setText(saved);
            return;
        }
        try {
            const s = await recordingNoticeApi.set(t);
            setText(s);
            setSaved(s);
            showToast("Saved");
        } catch (e) {
            showToast(`Couldn't save the notice: ${errorText(e)}`, true);
        }
    };
    return (
        <section className="settings-section">
            <h3>Recording notice</h3>
            <p className="section-desc">Copy recording notice (the capture bar and the menu bar icon) puts this on the clipboard for the meeting chat.</p>
            <textarea
                className="space-select" style={{ width: "100%", resize: "vertical" }}
                value={text}
                maxLength={MAX_RECORDING_NOTICE}
                rows={2}
                aria-label="Recording notice"
                onChange={(e) => setText(e.target.value)}
                onBlur={() => void save()}
            />
            <p className="section-desc">
                {[...text].length} / {MAX_RECORDING_NOTICE}
            </p>
        </section>
    );
}

// ── Starting → Open at login ────────────────────────────────────────────
export function OpenAtLoginRow({ showToast }: { showToast: ShowToast }) {
    const [status, setStatus] = useState<LoginStatus | null>(null);
    const [error, setError] = useState<string | null>(null);
    const [busy, setBusy] = useState(false);
    const load = useCallback(() => {
        loginItemApi
            .status()
            .then(setStatus)
            .catch((e) => setError(errorText(e)));
    }, []);
    useEffect(() => {
        load();
        window.addEventListener("focus", load);
        return () => window.removeEventListener("focus", load);
    }, [load]);

    const on = status === "enabled" || status === "requires_approval";
    const set = async (next: boolean) => {
        setBusy(true);
        setError(null);
        try {
            setStatus(await loginItemApi.set(next));
        } catch (e) {
            // The switch goes back and shows the system's message
            setError(errorText(e));
            load();
        } finally {
            setBusy(false);
        }
    };

    return (
            <div className="settings-row">
                <div className="settings-label">
                    <span className="label-main">Open at login</span>
                    <span className="label-sub">
                        noFriction opens when you log in to this Mac, so Today and Always on start without you opening it.
                    </span>
                    {status === "requires_approval" && <span className="label-sub">Allow noFriction in System Settings → General → Login Items.</span>}
                    {error && (
                        <span className="label-sub" role="alert" style={{ color: "var(--accent-danger, #ef4444)" }}>
                            {error}
                        </span>
                    )}
                </div>
                <div className="settings-path">
                    {status === "requires_approval" && (
                        <button
                            className="btn-secondary"
                            onClick={() => invoke("open_system_settings", { pane: "login_items" }).catch((e) => showToast(`Couldn't open System Settings: ${errorText(e)}`, true))}
                        >
                            Open Login Items
                        </button>
                    )}
                    <Toggle on={on} label="Open at login" disabled={status === null || busy} onChange={(next) => void set(next)} />
                </div>
            </div>
    );
}
