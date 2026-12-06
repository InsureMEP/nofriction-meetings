// Today, on the idle Record screen: the day's meetings from the calendar,
// each with its Record switch, and (opened) Screens, Type, Notebook and one
// Always record… menu for the rules. While Today is off and the calendar is
// allowed, one line offers it (Plan today / Not now). Opening the screen reads the calendar again (today_refresh). The
// meetings that are switched on record by themselves (src-tauri/src/
// autorecord.rs). docs/AUTO_RECORDING.md §5.2, §18.11.
//
// No control sits inside another control: a row's title is one button
// (open/close the item), its switch is another, side by side (CLAUDE.md:
// a row that is a button can't hold controls).
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { invoke } from "@tauri-apps/api/core";
import { CalendarIcon, ChevronDownIcon } from "./icons";
import { RECORDING_KINDS, parseKind } from "../lib/recordingKind";
import { openRecording, openSettings } from "../lib/navigation";
import { TODAY_CHANGED_EVENT, loginItemApi, onEvent, todayApi, type ItemPatch } from "../lib/today";
import { getCalendarAccessStatus } from "../lib/tauri";
import {
    RECORD_ON_CHOICES,
    SCREENS_CHOICES,
    TODAY_NOTICE,
    errorText,
    recordsOnLabel,
    SCREENS_OFF,
    WINDOW_NOT_FOUND,
    moreLine,
    seriesValue,
    sortItems,
    stateLabel,
    timeLabel,
    todayErrorLine,
    todaySummary,
    whyLabel,
    type LoginStatus,
    type PlanItem,
    type Rule,
    type RuleInput,
    type Screens,
    type TodayView,
} from "../lib/todayLogic";
import "./TodayCard.css";

// ── Shared bits (the Always on card and Settings use them too) ──────────

/** A labeled on/off switch (a real button, so it is keyboard- and VoiceOver-friendly). */
export function Switch({
    checked,
    label,
    onChange,
    disabled = false,
}: {
    checked: boolean;
    label: string;
    onChange: (next: boolean) => void;
    disabled?: boolean;
}) {
    return (
        <button
            type="button"
            role="switch"
            aria-checked={checked}
            aria-label={label}
            title={label}
            className={`tday-switch${checked ? " is-on" : ""}`}
            disabled={disabled}
            onClick={() => onChange(!checked)}
        >
            <span className="tday-switch__knob" aria-hidden />
        </button>
    );
}

/** The Today and Always on notices (§5.6): Continue / Not now, never "Allow". */
export function NoticeDialog({
    title,
    text,
    onContinue,
    onNotNow,
    busy = false,
    error,
    loginOption = false,
}: {
    title: string;
    text: string;
    /** `loginError`: Open at login couldn't be set; the caller shows it once the dialog closes */
    onContinue: (loginError: string | null) => void;
    onNotNow: () => void;
    busy?: boolean;
    error?: string | null;
    /** Offer "Also open noFriction when I log in", unchecked (D4), unless it already opens at login */
    loginOption?: boolean;
}) {
    const [loginStatus, setLoginStatus] = useState<LoginStatus | null>(null);
    const [login, setLogin] = useState(false);
    const [loginError, setLoginError] = useState<string | null>(null);
    useEffect(() => {
        if (!loginOption) return;
        loginItemApi
            .status()
            .then(setLoginStatus)
            .catch(() => setLoginStatus(null));
    }, [loginOption]);
    const showLogin = loginOption && loginStatus !== null && loginStatus !== "enabled";
    // Open at login never holds the feature back: a failure is a line here
    // and, once the feature is on and the dialog gone, the caller's
    const cont = async () => {
        let failed: string | null = null;
        if (showLogin && login) {
            try {
                setLoginStatus(await loginItemApi.set(true));
            } catch (e) {
                failed = `noFriction couldn't be set to open at login: ${errorText(e)}`;
                setLoginError(failed);
            }
        }
        onContinue(failed);
    };
    useEffect(() => {
        const onKey = (e: KeyboardEvent) => e.key === "Escape" && onNotNow();
        window.addEventListener("keydown", onKey);
        return () => window.removeEventListener("keydown", onKey);
    }, [onNotNow]);
    return (
        <div className="tday-notice__scrim" onMouseDown={(e) => e.target === e.currentTarget && onNotNow()}>
            <div className="tday-notice" role="dialog" aria-modal="true" aria-labelledby="tday-notice-title">
                <h2 id="tday-notice-title">{title}</h2>
                <p>{text}</p>
                {showLogin && (
                    <label className="tday-notice__login">
                        <input type="checkbox" checked={login} onChange={(e) => setLogin(e.target.checked)} disabled={busy} />
                        Also open noFriction when I log in
                    </label>
                )}
                {loginError && (
                    <p className="tday-notice__error" role="alert">
                        {loginError}
                    </p>
                )}
                {error && (
                    <p className="tday-notice__error" role="alert">
                        {error}
                    </p>
                )}
                <div className="tday-notice__actions">
                    <button type="button" className="tday-btn" onClick={onNotNow} disabled={busy}>
                        Not now
                    </button>
                    <button type="button" className="tday-btn is-primary" onClick={() => void cont()} disabled={busy} autoFocus>
                        {busy ? "Starting…" : "Continue"}
                    </button>
                </div>
            </div>
        </div>
    );
}

// ── The card ────────────────────────────────────────────────────────────
/** Not now on the offer line, kept on this Mac (the SetupWizard precedent). */
export const TODAY_OFFER_DISMISSED = "nf.todayOfferDismissed";
export function readFlag(key: string): boolean {
    try {
        return localStorage.getItem(key) === "true";
    } catch {
        return false;
    }
}
export function writeFlag(key: string) {
    try {
        localStorage.setItem(key, "true");
    } catch {
        // Private storage off: the offer comes back next time
    }
}
const errText = (e: unknown) => (e instanceof Error ? e.message : String(e));

/** What an item looks like once `p` is saved (shown before the answer comes). */
function applyPatch(i: PlanItem, p: ItemPatch): PlanItem {
    return {
        ...i,
        record: p.record ?? i.record,
        record_on: p.record_on ?? i.record_on,
        screens: p.screens ?? i.screens,
        recording_kind: p.kind ?? i.recording_kind,
        notebook: p.notebook === undefined ? i.notebook : p.notebook || null,
    };
}

/** Today's plan, read again when the Record screen opens and kept fresh. */
export function useToday() {
    const [view, setView] = useState<TodayView | null>(null);
    const [loadError, setLoadError] = useState<string | null>(null);
    const [loading, setLoading] = useState(true);
    const live = useRef(true);
    const get = useCallback(() => {
        todayApi
            .get()
            .then((v) => {
                if (!live.current) return;
                setView((prev) => ({ ...v, error: v.error ?? prev?.error ?? null }));
                setLoadError(null);
            })
            .catch((e) => live.current && setLoadError(errText(e)));
    }, []);
    const refresh = useCallback(() => {
        setLoading(true);
        todayApi
            .refresh()
            .then((v) => {
                if (!live.current) return;
                setView(v);
                setLoadError(null);
            })
            .catch((e) => {
                if (!live.current) return;
                // The calendar couldn't be read: what was planned still shows
                setLoadError(errText(e));
                get();
            })
            .finally(() => live.current && setLoading(false));
    }, [get]);
    useEffect(() => {
        live.current = true;
        refresh();
        const off = onEvent(TODAY_CHANGED_EVENT, get);
        window.addEventListener("focus", get);
        return () => {
            live.current = false;
            off();
            window.removeEventListener("focus", get);
        };
    }, [refresh, get]);
    return { view, setView, loadError, loading, refresh, reload: get };
}

interface TodayCardProps {
    /** Screen Recording is allowed (null: not known yet) */
    screensAllowed?: boolean | null;
}

export function TodayCard({ screensAllowed = null }: TodayCardProps) {
    const { view, setView, loadError, loading, refresh, reload } = useToday();
    const [open, setOpen] = useState<string | null>(null);
    const [itemError, setItemError] = useState<string | null>(null);
    // Today is off: offered once the calendar is allowed, until Not now
    const enabled = view?.enabled;
    const [calendarAllowed, setCalendarAllowed] = useState(false);
    const [offerDismissed, setOfferDismissed] = useState(() => readFlag(TODAY_OFFER_DISMISSED));
    const [offerNotice, setOfferNotice] = useState(false);
    const [offerBusy, setOfferBusy] = useState(false);
    const [offerError, setOfferError] = useState<string | null>(null);
    useEffect(() => {
        if (enabled !== false) return;
        getCalendarAccessStatus()
            .then((a) => setCalendarAllowed(a === "authorized"))
            .catch(() => setCalendarAllowed(false));
    }, [enabled]);
    const acceptOffer = async (loginError: string | null) => {
        setOfferBusy(true);
        setOfferError(null);
        try {
            setView(await todayApi.setEnabled(true, true));
            setOfferNotice(false);
            setItemError(loginError);
            refresh();
        } catch (e) {
            setOfferError(`Couldn't turn on Today: ${errText(e).replace(/^[A-Z_]+:\s*/, "")}`);
        } finally {
            setOfferBusy(false);
        }
    };
    if (!view && loading) {
        return (
            <section className="tday" aria-label="Today" aria-busy="true">
                <CardHead />
                <p className="tday__line">Reading your calendar…</p>
            </section>
        );
    }
    if (!view) {
        return (
            <section className="tday" aria-label="Today">
                <CardHead />
                <ErrorLine error={loadError} onRetry={refresh} />
            </section>
        );
    }
    // Plan today from my calendar is off: one line offering it, or nothing
    if (!view.enabled) {
        if (!calendarAllowed || offerDismissed) return null;
        return (
            <section className="tday is-offer" aria-label="Today">
                <CalendarIcon size={14} strokeWidth={1.75} />
                <p className="tday__line">
                    Record your meetings by themselves?{" "}
                    <button type="button" className="tday-link" onClick={() => setOfferNotice(true)}>
                        Plan today
                    </button>
                </p>
                <button
                    type="button"
                    className="tday-btn is-quiet is-small"
                    onClick={() => {
                        writeFlag(TODAY_OFFER_DISMISSED);
                        setOfferDismissed(true);
                    }}
                >
                    Not now
                </button>
                {offerNotice && (
                    <NoticeDialog
                        title="Plan today from my calendar"
                        text={TODAY_NOTICE}
                        busy={offerBusy}
                        error={offerError}
                        loginOption
                        onContinue={(loginError) => void acceptOffer(loginError)}
                        onNotNow={() => {
                            setOfferNotice(false);
                            setOfferError(null);
                        }}
                    />
                )}
            </section>
        );
    }

    const items = sortItems(view.items);
    const error = todayErrorLine(view.error ?? loadError);
    const more = moreLine(view.more);
    const modelMissing = items.some((i) => i.state === "missed" && i.reason === "model");

    const patch = async (item: PlanItem, p: Parameters<typeof todayApi.setItem>[1]) => {
        setItemError(null);
        // The switch moves at once; if it can't be saved it goes back
        setView((v) => (v ? { ...v, items: v.items.map((i) => (i.id === item.id ? applyPatch(i, p) : i)) } : v));
        try {
            const saved = await todayApi.setItem(item.id, p);
            setView((v) => (v ? { ...v, items: v.items.map((i) => (i.id === saved.id ? saved : i)) } : v));
        } catch (e) {
            setItemError(`Couldn't change ${item.title}: ${errText(e).replace(/^[A-Z_]+:\s*/, "")}`);
            reload();
        }
    };

    return (
        <section className="tday" aria-label="Today">
            <CardHead summary={todaySummary(items)} busy={loading} />
            {error && <ErrorLine error={view.error ?? loadError} onRetry={refresh} />}
            {items.length === 0 && !error && <p className="tday__line">Nothing on your calendar today</p>}
            {items.length > 0 && (
                <ul className="tday__list">
                    {items.map((item) => (
                        <TodayRow
                            key={item.id}
                            item={item}
                            items={items}
                            people={view.people?.[item.id] ?? []}
                            open={open === item.id}
                            onToggleOpen={() => setOpen((o) => (o === item.id ? null : item.id))}
                            onPatch={(p) => void patch(item, p)}
                            onRule={async (rule) => {
                                setItemError(null);
                                try {
                                    const saved = await todayApi.addRule(rule);
                                    reload();
                                    return saved;
                                } catch (e) {
                                    setItemError(`Couldn't save the rule: ${errText(e).replace(/^[A-Z_]+:\s*/, "")}`);
                                    return null;
                                }
                            }}
                            onUndoRule={async (rule) => {
                                setItemError(null);
                                try {
                                    await todayApi.deleteRule(rule.id);
                                    reload();
                                    return true;
                                } catch (e) {
                                    setItemError(`Couldn't undo the rule: ${errText(e).replace(/^[A-Z_]+:\s*/, "")}`);
                                    return false;
                                }
                            }}
                            screensAllowed={screensAllowed}
                            paired={!!view.paired}
                            windowNotFound={!!view.window_not_found?.includes(item.id)}
                        />
                    ))}
                </ul>
            )}
            {more && <p className="tday__more">{more}</p>}
            {modelMissing && (
                <p className="tday__line">
                    A meeting couldn't record without the speech model.{" "}
                    <button type="button" className="tday-link" onClick={() => openSettings("transcription")}>
                        Download the speech model
                    </button>
                </p>
            )}
            {itemError && (
                <p className="tday__error" role="alert">
                    {itemError}
                </p>
            )}
        </section>
    );
}

function CardHead({ summary, busy = false }: { summary?: string; busy?: boolean }) {
    return (
        <header className="tday__head">
            <CalendarIcon size={14} strokeWidth={1.75} />
            <span className="tday__name">Today</span>
            {summary && <span className="tday__summary">{summary}</span>}
            {busy && <span className="tday__busy" aria-label="Reading your calendar…" />}
        </header>
    );
}

function ErrorLine({ error, onRetry }: { error: string | null | undefined; onRetry: () => void }) {
    const line = todayErrorLine(error) ?? { text: "Couldn't read your calendar. Try again", settings: false };
    return (
        <p className="tday__error" role="alert">
            {line.text}{" "}
            {line.settings ? (
                <button type="button" className="tday-link" onClick={() => invoke("open_system_settings", { pane: "calendar" }).catch(() => {})}>
                    Open System Settings
                </button>
            ) : (
                <button type="button" className="tday-link" onClick={onRetry}>
                    Try again
                </button>
            )}
        </p>
    );
}

interface TodayRowProps {
    item: PlanItem;
    items: PlanItem[];
    people: { email: string; name: string | null }[];
    open: boolean;
    onToggleOpen: () => void;
    onPatch: (p: Parameters<typeof todayApi.setItem>[1]) => void;
    /** The saved rule, or null when it couldn't be saved */
    onRule: (rule: RuleInput) => Promise<Rule | null>;
    onUndoRule: (rule: Rule) => Promise<boolean>;
    screensAllowed: boolean | null;
    /** Today syncs with an iPhone: Record on is shown */
    paired: boolean;
    /** The Meeting window wasn't found: the whole screen was used (§11) */
    windowNotFound: boolean;
}

function TodayRow({ item, items, people, open, onToggleOpen, onPatch, onRule, onUndoRule, screensAllowed, paired, windowNotFound }: TodayRowProps) {
    const planned = item.state === "planned";
    const rowRef = useRef<HTMLLIElement>(null);
    // Opening an item brings all of it into view
    useEffect(() => {
        if (open) rowRef.current?.scrollIntoView?.({ block: "nearest" });
    }, [open]);
    const state = stateLabel(item, items);
    const why = planned ? whyLabel(item.why) : "";
    const sub = [why, recordsOnLabel(item), state, windowNotFound ? WINDOW_NOT_FOUND : ""].filter(Boolean).join(" · ");
    const panelId = `tday-item-${item.id}`;
    return (
        <li ref={rowRef} className={`tday__item is-${item.state}${open ? " is-open" : ""}`}>
            <div className="tday__row">
                <span className="tday__time">{timeLabel(item.start_at)}</span>
                <button type="button" className="tday__title" aria-expanded={open} aria-controls={panelId} onClick={onToggleOpen}>
                    <span className="tday__title-line">
                        <span className="tday__title-text">{item.title}</span>
                        <ChevronDownIcon size={12} className="tday__chev" />
                    </span>
                    {sub && <span className={`tday__sub${item.state === "missed" ? " is-missed" : ""}`}>{sub}</span>}
                </button>
                {item.state === "recorded" && item.meeting_id ? (
                    <button type="button" className="tday-btn is-small" onClick={() => openRecording(item.meeting_id!)}>
                        Open
                    </button>
                ) : item.state === "recording" ? (
                    <span className="tday__live" aria-label="Recording now" />
                ) : planned ? (
                    <Switch checked={item.record} label={`Record ${item.title}`} onChange={(record) => onPatch({ record })} />
                ) : (
                    // Missed or canceled: nothing left to switch
                    <span className="tday__gap" aria-hidden />
                )}
            </div>
            {open && (
                <div className="tday__panel" id={panelId}>
                    <ItemPanel item={item} people={people} onPatch={onPatch} onRule={onRule} onUndoRule={onUndoRule} screensAllowed={screensAllowed} paired={paired} />
                </div>
            )}
        </li>
    );
}

function Field({ label, children }: { label: string; children: ReactNode }) {
    return (
        <div className="tday__field">
            <span className="tday__label">{label}</span>
            {children}
        </div>
    );
}

function ItemPanel({
    item,
    people,
    onPatch,
    onRule,
    onUndoRule,
    screensAllowed,
    paired,
}: {
    item: PlanItem;
    people: { email: string; name: string | null }[];
    onPatch: TodayRowProps["onPatch"];
    onRule: TodayRowProps["onRule"];
    onUndoRule: TodayRowProps["onUndoRule"];
    screensAllowed: boolean | null;
    paired: boolean;
}) {
    const planned = item.state === "planned";
    // While it records only the type and notebook still change
    const labelsEditable = planned || item.state === "recording";
    const [notebook, setNotebook] = useState(item.notebook ?? "");
    const [ruleSaved, setRuleSaved] = useState<{ said: string; rule: Rule; undo: boolean } | null>(null);
    const [menu, setMenu] = useState(false);
    const menuRef = useRef<HTMLDivElement>(null);
    useEffect(() => setNotebook(item.notebook ?? ""), [item.notebook]);
    // Undo for 5 seconds after a rule is saved
    useEffect(() => {
        if (!ruleSaved?.undo) return;
        const t = window.setTimeout(() => setRuleSaved((r) => (r ? { ...r, undo: false } : r)), 5000);
        return () => window.clearTimeout(t);
    }, [ruleSaved]);
    // Escape and a click outside close the menu
    useEffect(() => {
        if (!menu) return;
        const onDown = (e: MouseEvent) => {
            if (menuRef.current && !menuRef.current.contains(e.target as Node)) setMenu(false);
        };
        const onKey = (e: KeyboardEvent) => {
            if (e.key === "Escape") setMenu(false);
        };
        document.addEventListener("mousedown", onDown);
        document.addEventListener("keydown", onKey);
        return () => {
            document.removeEventListener("mousedown", onDown);
            document.removeEventListener("keydown", onKey);
        };
    }, [menu]);
    const series = seriesValue(item);
    const rule = async (r: RuleInput, said: string) => {
        setMenu(false);
        const saved = await onRule(r);
        if (saved) setRuleSaved({ said, rule: saved, undo: true });
    };
    const undo = async () => {
        if (ruleSaved && (await onUndoRule(ruleSaved.rule))) setRuleSaved(null);
    };
    const named = people.filter((p) => p.email).slice(0, 3);
    const always = !!series || named.length > 0 || !!item.meeting_url;

    return (
        <>
            {/* Only the device named records it (§5.4); without sync it's this Mac */}
            {(paired || item.record_on !== "mac") && (
                <Field label="Record on">
                    <div className="tday-seg" role="radiogroup" aria-label="Record on">
                        {RECORD_ON_CHOICES.map((c) => (
                            <button
                                key={c.value}
                                type="button"
                                role="radio"
                                aria-checked={item.record_on === c.value}
                                className={`tday-seg__opt${item.record_on === c.value ? " is-on" : ""}`}
                                disabled={!planned || (!paired && c.value !== "mac")}
                                onClick={() => onPatch({ record_on: c.value })}
                            >
                                {c.label}
                            </button>
                        ))}
                    </div>
                </Field>
            )}
            {item.record_on === "mac" && (
            <Field label="Screens">
                <div className="tday-seg" role="radiogroup" aria-label="Screens">
                    {SCREENS_CHOICES.map((c) => (
                        <button
                            key={c.value}
                            type="button"
                            role="radio"
                            aria-checked={item.screens === c.value}
                            className={`tday-seg__opt${item.screens === c.value ? " is-on" : ""}`}
                            disabled={!planned}
                            onClick={() => onPatch({ screens: c.value as Screens })}
                        >
                            {c.label}
                        </button>
                    ))}
                </div>
            </Field>
            )}
            {item.record_on === "mac" && item.screens !== "none" && screensAllowed === false && <p className="tday__note">{SCREENS_OFF}. It records audio only.</p>}
            <Field label="Type">
                <select
                    className="tday-select"
                    value={parseKind(item.recording_kind)}
                    disabled={!labelsEditable}
                    onChange={(e) => onPatch({ kind: e.target.value })}
                    aria-label="Type"
                >
                    {RECORDING_KINDS.map((k) => (
                        <option key={k.value} value={k.value}>
                            {k.label}
                        </option>
                    ))}
                </select>
            </Field>
            <Field label="Notebook">
                <input
                    className="tday-input"
                    value={notebook}
                    placeholder="None"
                    maxLength={120}
                    disabled={!labelsEditable}
                    aria-label="Notebook"
                    onChange={(e) => setNotebook(e.target.value)}
                    onBlur={() => {
                        if ((item.notebook ?? "") !== notebook.trim()) onPatch({ notebook: notebook.trim() || null });
                    }}
                    onKeyDown={(e) => e.key === "Enter" && (e.target as HTMLInputElement).blur()}
                />
            </Field>
            {always && (
                <div className="tday__rules" ref={menuRef}>
                    <button type="button" className="tday-link" aria-haspopup="menu" aria-expanded={menu} onClick={() => setMenu((m) => !m)}>
                        Always record…
                    </button>
                    {menu && (
                        <div className="tday-menu" role="menu" aria-label="Always record">
                            {series && (
                                <button type="button" role="menuitem" className="tday-menu__item" onClick={() => void rule({ kind: "series", value: series, action: "always" }, "Always recorded from now on")}>
                                    This series
                                </button>
                            )}
                            {named.map((p) => (
                                <button
                                    key={p.email}
                                    type="button"
                                    role="menuitem"
                                    className="tday-menu__item"
                                    onClick={() => void rule({ kind: "person", value: p.email, action: "always", label: p.name ?? undefined }, `Meetings with ${p.name ?? p.email} record from now on`)}
                                >
                                    Meetings with {p.name ?? p.email}
                                </button>
                            ))}
                            {item.meeting_url && (
                                <button type="button" role="menuitem" className="tday-menu__item" onClick={() => void rule({ kind: "call_link", value: "", action: "always" }, "Meetings with a call link record from now on")}>
                                    Meetings with a call link
                                </button>
                            )}
                            {series && (
                                <>
                                    <div className="tday-menu__sep" role="separator" />
                                    <button type="button" role="menuitem" className="tday-menu__item" onClick={() => void rule({ kind: "series", value: series, action: "never" }, "Never recorded from now on")}>
                                        Never record this series
                                    </button>
                                </>
                            )}
                        </div>
                    )}
                </div>
            )}
            {ruleSaved && (
                <p className="tday__note" role="status">
                    {ruleSaved.said}. Rules are in Settings → Recording.{" "}
                    {ruleSaved.undo && (
                        <button type="button" className="tday-link" onClick={() => void undo()}>
                            Undo
                        </button>
                    )}
                </p>
            )}
        </>
    );
}
