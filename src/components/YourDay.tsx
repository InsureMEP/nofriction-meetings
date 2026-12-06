// Your day (Pro): one page of notes for a day, made from the day's
// recordings (what was decided, to-dos, follow-ups, people, a line per
// conversation, each linking to its recording). Shown at the top of the
// Always on notebook's page (one entry per day, newest first) and on each
// day's group in Recordings. Make Your day / Make again; the paywall is
// `your_day`. The text is rendered as text nodes, never HTML; its
// `recording:<id>` links open the recording in the app, other links are
// shown as text. docs/AUTO_RECORDING.md §5.7, §18.11.
import { useCallback, useEffect, useState } from "react";
import { parseMarkdown, type Block, type Inline } from "../lib/markdown";
import { openRecording } from "../lib/navigation";
import { useCapabilities, useIsPro } from "../lib/build";
import { proSuffix } from "../lib/pro";
import { withAiConsent } from "../lib/ai";
import { YOUR_DAY_CHANGED_EVENT, onEvent, yourDayApi } from "../lib/today";
import { YOUR_DAY_REMOVED, madeFromLine, recordingLink, yourDayError, type DayNote } from "../lib/todayLogic";
import "./TodayCard.css";

/** "Dec 3" for `YYYY-MM-DD`. */
export function dayTitle(day: string): string {
    const [y, m, d] = day.split("-").map(Number);
    return new Date(y, m - 1, d).toLocaleDateString("en-US", { month: "short", day: "numeric" });
}

function Inlines({ inl }: { inl: Inline[] }) {
    return (
        <>
            {inl.map((i, k) => {
                switch (i.t) {
                    case "bold":
                        return <strong key={k}>{i.v}</strong>;
                    case "code":
                        return <code key={k}>{i.v}</code>;
                    case "link": {
                        const id = recordingLink(i.href);
                        return id ? (
                            <button key={k} type="button" className="tday-link" onClick={() => openRecording(id)} title="Open this recording">
                                {i.v}
                            </button>
                        ) : (
                            <span key={k}>{i.v}</span>
                        );
                    }
                    default:
                        return <span key={k}>{i.v}</span>;
                }
            })}
        </>
    );
}

function Blocks({ blocks }: { blocks: Block[] }) {
    return (
        <>
            {blocks.map((b, k) => {
                switch (b.t) {
                    case "h":
                        return (
                            <h4 key={k}>
                                <Inlines inl={b.inl} />
                            </h4>
                        );
                    case "ul":
                    case "ol": {
                        const List = b.t;
                        return (
                            <List key={k}>
                                {b.items.map((it, j) => (
                                    <li key={j}>
                                        <Inlines inl={it} />
                                    </li>
                                ))}
                            </List>
                        );
                    }
                    case "p":
                    case "quote":
                        return (
                            <p key={k}>
                                <Inlines inl={b.inl} />
                            </p>
                        );
                    case "pre":
                        return <p key={k}>{b.v}</p>;
                    default:
                        return null;
                }
            })}
        </>
    );
}

interface YourDayProps {
    /** `YYYY-MM-DD` */
    day: string;
    /** How many recordings the day has (for "Made from 12 of 15") */
    recordings?: number;
    /** On a day's group in Recordings: one line, the page opens below it */
    compact?: boolean;
    /** false: no Make Your day on this day; a Your day that exists (or was removed) still shows */
    offer?: boolean;
}

export function YourDay({ day, recordings, compact = false, offer = true }: YourDayProps) {
    const caps = useCapabilities();
    const isPro = useIsPro();
    const [note, setNote] = useState<DayNote | null | undefined>(undefined);
    const [making, setMaking] = useState(false);
    const [error, setError] = useState<string | null>(null);
    const [open, setOpen] = useState(!compact);

    const load = useCallback(() => {
        yourDayApi
            .get(day)
            .then(setNote)
            .catch(() => setNote(null));
    }, [day]);
    useEffect(() => {
        load();
        return onEvent<{ day?: string } | null>(YOUR_DAY_CHANGED_EVENT, (p) => {
            if (!p?.day || p.day === day) load();
        });
    }, [load, day]);

    const make = async () => {
        if (making) return;
        setMaking(true);
        setError(null);
        try {
            setNote(await withAiConsent(() => yourDayApi.make(day), "your_day"));
            setOpen(true);
        } catch (e) {
            setError(yourDayError(e));
        } finally {
            setMaking(false);
        }
    };

    if (note === undefined) return null;
    if (!offer && !note?.markdown && !note?.removed) return null;
    const made = !!note?.markdown;
    const button = (
        <button type="button" className={compact ? "tday-link" : "tday-btn"} onClick={() => void make()} disabled={making}>
            {making ? "Making Your day…" : made || note?.removed ? "Make again" : `Make Your day${proSuffix(caps?.pro_gating, isPro)}`}
        </button>
    );
    const capLine = made && recordings !== undefined ? madeFromLine(note!.sources.length, recordings) : null;

    const body = (
        <>
            {note?.removed && !made && <p className="tday__note">{YOUR_DAY_REMOVED}</p>}
            {made && open && (
                <div className="yday__body">
                    <Blocks blocks={parseMarkdown(note!.markdown!)} />
                </div>
            )}
            {capLine && open && <p className="tday__note">{capLine}</p>}
            {error && (
                <p className="tday__error" role="alert">
                    {error}
                </p>
            )}
        </>
    );

    if (compact) {
        return (
            <div className="yday is-compact">
                <div className="yday__actions">
                    {made ? (
                        <button type="button" className="tday-link" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
                            {open ? "Hide Your day" : "Your day"}
                        </button>
                    ) : null}
                    {(!made || open) && button}
                </div>
                {body}
            </div>
        );
    }

    return (
        <article className="yday__entry" aria-label={`Your day, ${dayTitle(day)}`}>
            <header className="tday__head">
                <span className="tday__name">Your day · {dayTitle(day)}</span>
            </header>
            {body}
            <div className="yday__actions">{button}</div>
        </article>
    );
}

/** The top of the Always on notebook's page: Your day for its last days with recordings, newest first. */
export function YourDayList({ days }: { days: string[] }) {
    if (days.length === 0) return null;
    return (
        <section className="nb-card yday" aria-label="Your day">
            {days.map((d) => (
                <YourDay key={d} day={d} />
            ))}
        </section>
    );
}
