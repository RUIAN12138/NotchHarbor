import React, {useEffect, useMemo, useRef, useState} from 'react';
import {createRoot} from 'react-dom/client';
import {useMotionValue, MotionConfig, motion, AnimatePresence} from 'framer-motion';
import MonetLyricsRail from 'folia/MonetLyricsRail';
import {buildMonetVisibleLineEntries} from 'folia/monetLyricsModel';
import {estimateLrcLineEndTime} from 'foliaUtils/lyrics/estimatedLineTiming';

type SnapshotWord = {
    text: string;
    startTime: number;
    endTime: number;
};

type SnapshotLine = {
    time: number;
    endTime?: number;
    text: string;
    words?: SnapshotWord[];
};

type Snapshot = {
    key: string;
    trackKey?: string;
    lines: SnapshotLine[];
    elapsed: number;
    anchorElapsed?: number;
    anchorWallMs?: number;
    duration: number;
    rate?: number;
    playing?: boolean;
    repeatOne?: boolean;
    reduced: boolean;
    albumInk?: string;
    lightSurface?: boolean;
    strongContrast?: boolean;
    lineCount: number;
    desktop?: boolean;
    horizontal?: boolean;
    wordPop?: boolean;
    desktopFont?: number;
    fontFamily?: string;
};

type PlaybackAnchor = {
    elapsed: number;
    anchorElapsed: number;
    anchorWallMs: number | null;
    at: number;
    rate: number;
    playing: boolean;
    repeatOne: boolean;
    duration: number;
    lines: SnapshotLine[];
};

let update: (data: Snapshot) => void = () => {};
const baseTheme = {
    name: 'Notch', backgroundColor: '#17191e', primaryColor: '#ffffff', accentColor: '#ffffff',
    secondaryColor: '#adb2bf', fontStyle: 'sans', fontWeight: 700, animationIntensity: 'normal',
} as const;
const defaultFonts = '-apple-system, BlinkMacSystemFont, "PingFang SC", "SF Pro Display", sans-serif';

function findLineIndex(lines: SnapshotLine[], elapsed: number): number {
    let low = 0, high = lines.length;
    while (low < high) {
        const mid = (low + high) >>> 1;
        if (lines[mid].time <= elapsed) low = mid + 1; else high = mid;
    }
    return low - 1;
}

function estimateElapsed(anchor: PlaybackAnchor, nowPerf: number): number {
    let elapsed: number;
    if (anchor.anchorWallMs !== null && anchor.anchorWallMs > 0) {
        elapsed = anchor.anchorElapsed;
        if (anchor.playing && anchor.rate > 0) {
            const wallDeltaSec = Math.max(0, (Date.now() - anchor.anchorWallMs) / 1000);
            elapsed += wallDeltaSec * anchor.rate;
        }
    } else {
        elapsed = anchor.elapsed;
        if (anchor.playing && anchor.rate > 0) {
            elapsed += Math.max(0, (nowPerf - anchor.at) / 1000) * anchor.rate;
        }
    }
    if (Number.isFinite(anchor.duration) && anchor.duration > 0) {
        elapsed = anchor.repeatOne && anchor.playing && anchor.rate > 0
            ? elapsed % anchor.duration : Math.min(anchor.duration, elapsed);
    }
    return Math.max(0, elapsed);
}

type PopToken = {
    text: string;
    startTime: number;
    endTime: number;
};

const CJK_CHAR_RE = /[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]/;
const CLOSING_PUNCT_RE = /^[,.;:!?\'"’”)\]]/;

function tokenizeForPop(line: {startTime: number; endTime: number; fullText: string; words: SnapshotWord[]}): PopToken[] {
    const out: PopToken[] = [];
    const hasWordLevel = line.words.length > 1;
    if (hasWordLevel) {
        for (const w of line.words) {
            if (!w.text) continue;
            const chars = Array.from(w.text);
            const hasCJK = CJK_CHAR_RE.test(w.text);
            if (hasCJK && chars.length > 1) {
                const span = Math.max(0.06, w.endTime - w.startTime);
                const step = span / chars.length;
                chars.forEach((ch, idx) => {
                    out.push({text: ch, startTime: w.startTime + idx * step, endTime: w.startTime + (idx + 1) * step});
                });
            } else {
                if (out.length > 0) {
                    const prev = out[out.length - 1];
                    const prevEndsSpace = /\s$/.test(prev.text);
                    const prevEndsCJK = CJK_CHAR_RE.test(prev.text.slice(-1));
                    const nextStartsSpace = /^\s/.test(w.text);
                    const nextStartsCJK = CJK_CHAR_RE.test(w.text[0] ?? '');
                    if (!prevEndsSpace && !prevEndsCJK && !nextStartsSpace && !nextStartsCJK && !CLOSING_PUNCT_RE.test(w.text)) {
                        prev.text = prev.text + ' ';
                    }
                }
                out.push({text: w.text, startTime: w.startTime, endTime: w.endTime});
            }
        }
        if (out.length > 0) return out;
    }
    const rawTokens = line.fullText.match(/[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]|[^\s\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]+\s*|\s+/g) ?? [line.fullText];
    const tokens = rawTokens.filter(t => t.length > 0);
    const totalWeight = tokens.reduce((sum, t) => sum + (t.trim().length === 0 ? 0.25 : Math.min(2.2, 0.7 + t.trim().length * 0.25)), 0) || 1;
    const span = Math.max(0.25, (line.endTime - line.startTime) * 0.90);
    let cursor = line.startTime;
    for (const t of tokens) {
        const w = t.trim().length === 0 ? 0.25 : Math.min(2.2, 0.7 + t.trim().length * 0.25);
        const dur = (w / totalWeight) * span;
        out.push({text: t, startTime: cursor, endTime: cursor + dur});
        cursor += dur;
    }
    return out;
}

function computeLineSweepPercent(line: {startTime: number; endTime: number; fullText: string; words: SnapshotWord[]}, time: number): number {
    if (time <= line.startTime) return 0;
    if (time >= line.endTime) return 100;
    if (line.words.length > 1) {
        const totalChars = Math.max(1, line.words.reduce((sum, w) => sum + Math.max(1, w.text.length), 0));
        let doneChars = 0;
        for (const w of line.words) {
            const weight = Math.max(1, w.text.length);
            if (time >= w.endTime) {
                doneChars += weight;
            } else if (time > w.startTime) {
                const frac = (time - w.startTime) / Math.max(0.03, w.endTime - w.startTime);
                doneChars += weight * Math.max(0, Math.min(1, frac));
                break;
            } else {
                break;
            }
        }
        return Math.max(0, Math.min(100, (doneChars / totalChars) * 100));
    }
    return Math.max(0, Math.min(100, ((time - line.startTime) / Math.max(0.1, line.endTime - line.startTime)) * 100));
}

function DesktopLyricsStage({
    lines,
    currentIndex,
    clock,
    fontPx,
    fontStack,
    color,
    singleLine,
    horizontal,
    reduced,
    onSeek,
}: {
    lines: {startTime: number; endTime: number; fullText: string; words: SnapshotWord[]}[];
    currentIndex: number;
    clock: ReturnType<typeof useMotionValue<number>>;
    fontPx: number;
    fontStack: string;
    color: string;
    singleLine: boolean;
    horizontal: boolean;
    reduced: boolean;
    onSeek: (time: number) => void;
}) {
    const safeIndex = Math.max(0, currentIndex);
    const activeLine = lines[safeIndex] ?? null;
    const [sweepPct, setSweepPct] = useState(0);

    useEffect(() => {
        if (!activeLine) {
            setSweepPct(0);
            return;
        }
        const update = (time: number) => {
            const next = Math.round(computeLineSweepPercent(activeLine, time) * 2) / 2;
            setSweepPct(prev => (prev === next ? prev : next));
        };
        update(clock.get());
        return clock.on('change', update);
    }, [activeLine, clock]);

    const renderLine = (line: {startTime: number; endTime: number; fullText: string; words: SnapshotWord[]} | undefined, idx: number, isActive: boolean, align: 'left' | 'center' | 'right', sizePx: number) => {
        if (!line) return <div key={`empty-${idx}`} />;
        const pct = isActive ? sweepPct : (idx < safeIndex ? 100 : 0);
        const activeStyle: React.CSSProperties = isActive ? {
            backgroundImage: `linear-gradient(90deg, ${color} ${pct}%, color-mix(in srgb, ${color} 44%, transparent) ${pct}%)`,
            WebkitBackgroundClip: 'text',
            backgroundClip: 'text',
            WebkitTextFillColor: 'transparent',
            filter: 'drop-shadow(0 1.5px 5px rgba(0,0,0,0.58))',
        } : {
            color,
            opacity: idx < safeIndex ? 0.56 : 0.62,
            textShadow: '0 1px 4px rgba(0,0,0,0.45)',
        };
        return (
            <div
                key={`desk-${idx}-${line.startTime}`}
                role="button"
                tabIndex={0}
                className="desktop-lyric-line"
                onClick={() => onSeek(line.startTime)}
                onKeyDown={e => { if (e.key === 'Enter') onSeek(line.startTime); }}
                style={{
                    fontSize: sizePx,
                    fontWeight: isActive ? 700 : 600,
                    textAlign: align,
                    transform: reduced ? undefined : (isActive ? 'scale(1)' : 'scale(0.96)'),
                    ...activeStyle,
                }}
            >
                {line.fullText}
            </div>
        );
    };

    if (horizontal) {
        const pairStart = 2 * Math.floor(safeIndex / 2);
        const leftLine = lines[pairStart];
        const rightLine = lines[pairStart + 1];
        return (
            <div className="desktop-lyrics-stage horizontal" style={{fontFamily: fontStack}}>
                {renderLine(leftLine, pairStart, pairStart === safeIndex, 'left', fontPx)}
                {renderLine(rightLine, pairStart + 1, pairStart + 1 === safeIndex, 'right', fontPx)}
            </div>
        );
    }

    const nextLine = singleLine ? undefined : lines[safeIndex + 1];
    return (
        <div className="desktop-lyrics-stage" style={{fontFamily: fontStack}}>
            {renderLine(activeLine ?? undefined, safeIndex, true, 'center', fontPx)}
            {!singleLine && nextLine ? renderLine(nextLine, safeIndex + 1, false, 'center', Math.max(14, Math.round(fontPx * 0.78))) : null}
        </div>
    );
}

function WordPopLyrics({
    lines,
    currentIndex,
    clock,
    fontPx,
    fontStack,
    color,
    reduced,
    onSeek,
}: {
    lines: {startTime: number; endTime: number; fullText: string; words: SnapshotWord[]}[];
    currentIndex: number;
    clock: ReturnType<typeof useMotionValue<number>>;
    fontPx: number;
    fontStack: string;
    color: string;
    reduced: boolean;
    onSeek: (time: number) => void;
}) {
    const activeLine = lines[currentIndex] ?? null;
    const tokens = useMemo(() => (activeLine ? tokenizeForPop(activeLine) : []), [activeLine]);
    const [revealedCount, setRevealedCount] = useState(0);

    useEffect(() => {
        if (!tokens.length) {
            setRevealedCount(0);
            return;
        }
        const computeCount = (time: number) => {
            let count = 0;
            for (let i = 0; i < tokens.length; i++) {
                if (time + 0.04 >= tokens[i].startTime) count = i + 1;
                else break;
            }
            return Math.max(1, count);
        };
        setRevealedCount(computeCount(clock.get()));
        return clock.on('change', time => {
            const next = computeCount(time);
            setRevealedCount(prev => (prev === next ? prev : next));
        });
    }, [tokens, clock]);

    const visibleTokens = tokens.slice(0, revealedCount);

    return (
        <div className="word-pop-stage" style={{fontFamily: fontStack, color}}>
            <AnimatePresence mode="wait">
                {activeLine ? (
                    <motion.div
                        key={`pop-line-${currentIndex}-${activeLine.startTime}`}
                        role="button"
                        tabIndex={0}
                        onClick={() => onSeek(activeLine.startTime)}
                        onKeyDown={e => { if (e.key === 'Enter') onSeek(activeLine.startTime); }}
                        initial={reduced ? {opacity: 1} : {opacity: 0, y: 8}}
                        animate={{opacity: 1, y: 0}}
                        exit={reduced ? {opacity: 0} : {opacity: 0, y: -8}}
                        transition={{duration: 0.20, ease: [0.22, 1, 0.36, 1]}}
                        style={{
                            fontSize: fontPx,
                            fontWeight: 700,
                            lineHeight: 1.30,
                            cursor: 'pointer',
                            maxWidth: '100%',
                            width: '100%',
                            display: 'block',
                            textAlign: 'center',
                            textWrap: 'balance',
                            wordBreak: 'break-word',
                            textShadow: '0 1.5px 5px rgba(0,0,0,0.62)',
                        }}
                    >
                        {visibleTokens.map((tok, idx) => {
                            const isNewest = idx === visibleTokens.length - 1;
                            const rendered = tok.text.replace(/ /g, '\u00A0');
                            return (
                                <motion.span
                                    key={`${currentIndex}-${idx}`}
                                    initial={reduced ? {opacity: 1} : {opacity: 0, y: 10, scale: 0.78}}
                                    animate={{
                                        opacity: 1,
                                        y: 0,
                                        scale: isNewest && !reduced ? 1.05 : 1,
                                    }}
                                    transition={reduced ? {duration: 0.08} : {
                                        type: 'spring',
                                        stiffness: 440,
                                        damping: 26,
                                        mass: 0.65,
                                    }}
                                    style={{
                                        display: 'inline-block',
                                        whiteSpace: 'pre',
                                        transformOrigin: 'center bottom',
                                        willChange: 'transform, opacity',
                                    }}
                                >
                                    {rendered}
                                </motion.span>
                            );
                        })}
                    </motion.div>
                ) : (
                    <motion.div
                        key="pop-prelude"
                        initial={{opacity: 0}}
                        animate={{opacity: 0.72}}
                        exit={{opacity: 0}}
                        style={{fontSize: Math.max(16, fontPx * 0.78), fontWeight: 600}}
                    >
                        •••
                    </motion.div>
                )}
            </AnimatePresence>
        </div>
    );
}

function Rail() {
    const [snapshot, setSnapshot] = useState<Snapshot>();
    const [current, setCurrent] = useState(-1);
    const clock = useMotionValue(0);
    const anchorRef = useRef<PlaybackAnchor | null>(null);
    const rafRef = useRef<number | null>(null);

    useEffect(() => {
        const stopLoop = () => {
            if (rafRef.current !== null) {
                cancelAnimationFrame(rafRef.current);
                rafRef.current = null;
            }
        };
        const step = () => {
            rafRef.current = null;
            const anchor = anchorRef.current;
            if (!anchor) return;
            const nowElapsed = estimateElapsed(anchor, performance.now());
            clock.set(nowElapsed);
            const nextIndex = findLineIndex(anchor.lines, nowElapsed);
            setCurrent(prev => (prev === nextIndex ? prev : nextIndex));
            if (anchor.playing && anchor.rate > 0 && !document.hidden) {
                rafRef.current = requestAnimationFrame(step);
            }
        };
        const handleVisibility = () => {
            stopLoop();
            if (!document.hidden && anchorRef.current) step();
        };
        document.addEventListener('visibilitychange', handleVisibility);

        update = data => {
            document.documentElement.classList.toggle('desktop-lyrics', Boolean(data.desktop));
            const nowPerf = performance.now();
            const validWallMs = typeof data.anchorWallMs === 'number' && Number.isFinite(data.anchorWallMs) && data.anchorWallMs > 0
                ? data.anchorWallMs
                : null;
            const anchorElapsed = typeof data.anchorElapsed === 'number' && Number.isFinite(data.anchorElapsed)
                ? data.anchorElapsed
                : (Number.isFinite(data.elapsed) ? data.elapsed : 0);
            const anchor: PlaybackAnchor = {
                elapsed: Number.isFinite(data.elapsed) ? data.elapsed : 0,
                anchorElapsed,
                anchorWallMs: validWallMs,
                at: nowPerf,
                rate: typeof data.rate === 'number' && Number.isFinite(data.rate) ? data.rate : 1,
                playing: Boolean(data.playing),
                repeatOne: Boolean(data.repeatOne),
                duration: Number.isFinite(data.duration) ? data.duration : 0,
                lines: data.lines,
            };
            anchorRef.current = anchor;
            const initialElapsed = estimateElapsed(anchor, nowPerf);
            clock.set(initialElapsed);
            setSnapshot(previous => previous?.key === data.key
                && previous.reduced === data.reduced
                && previous.desktopFont === data.desktopFont
                && previous.albumInk === data.albumInk
                && previous.lightSurface === data.lightSurface
                && previous.strongContrast === data.strongContrast
                && previous.lineCount === data.lineCount
                && previous.horizontal === data.horizontal
                && previous.wordPop === data.wordPop ? previous : data);
            const nextIndex = findLineIndex(data.lines, initialElapsed);
            setCurrent(prev => (prev === nextIndex ? prev : nextIndex));
            if (anchor.playing && anchor.rate > 0 && !document.hidden) {
                if (rafRef.current === null) rafRef.current = requestAnimationFrame(step);
            } else {
                stopLoop();
            }
        };
        (window as any).webkit.messageHandlers.foliaReady.postMessage(null);
        return () => {
            stopLoop();
            document.removeEventListener('visibilitychange', handleVisibility);
        };
    }, [clock]);

    const lines = useMemo(() => snapshot?.lines.map((line, index, list) => {
        const nextTime = list[index + 1]?.time;
        const maxEnd = nextTime !== undefined
            ? Math.max(line.time + 0.05, nextTime)
            : Math.max(line.time + 0.5, snapshot.duration > 0 ? snapshot.duration : line.time + 5);
        const text = line.text || '间奏';
        const naturalEnd = typeof line.endTime === 'number' && Number.isFinite(line.endTime) && line.endTime > line.time
            ? Math.min(maxEnd, line.endTime)
            : Math.min(maxEnd, Math.max(line.time + 0.25, estimateLrcLineEndTime(text, line.time, nextTime)));
        const words = line.words && line.words.length > 0
            ? line.words.map(w => ({
                text: w.text,
                startTime: w.startTime,
                endTime: Math.min(maxEnd, Math.max(w.startTime + 0.03, w.endTime)),
            }))
            : [{text, startTime: line.time, endTime: naturalEnd}];
        return {
            startTime: line.time,
            endTime: naturalEnd,
            fullText: text,
            words,
        };
    }) ?? [], [snapshot?.lines, snapshot?.duration]);

    const theme = useMemo(() => ({
        ...baseTheme,
        primaryColor: snapshot?.albumInk ?? baseTheme.primaryColor,
        accentColor: snapshot?.albumInk ?? baseTheme.accentColor,
        secondaryColor: baseTheme.secondaryColor,
    }), [snapshot?.albumInk]);

    const singleLine = snapshot?.lineCount === 1;
    const isWordPop = Boolean(snapshot?.desktop && snapshot?.wordPop);
    const fonts = snapshot?.desktop && snapshot.fontFamily === 'noto-sans' ? '"Noto Sans SC", "PingFang SC", "Hiragino Sans GB", ' + defaultFonts
        : snapshot?.desktop && snapshot.fontFamily === 'noto-serif' ? '"Noto Serif SC", "Songti SC", "STSong", ' + defaultFonts : defaultFonts;
    const [viewport, setViewport] = useState(() => [window.innerWidth, window.innerHeight]);
    useEffect(() => {
        const resize = () => setViewport([window.innerWidth, window.innerHeight]);
        window.addEventListener('resize', resize);
        return () => window.removeEventListener('resize', resize);
    }, []);
    const desktopFont = useMemo(() => {
        if (!snapshot) return 16;
        const requestedDesktopFont = Math.max(12, Math.min(64, snapshot.desktopFont ?? 27));
        const canvas = document.createElement('canvas');
        const ctx = canvas.getContext('2d');
        if (snapshot.desktop) {
            const maxForHeight = Math.max(20, Math.floor(viewport[1] * (singleLine || snapshot.horizontal || isWordPop ? 0.62 : 0.44)));
            const upper = Math.min(requestedDesktopFont, maxForHeight);
            if (!ctx) return upper;
            const start = snapshot.horizontal ? 2 * Math.floor(Math.max(0, current) / 2) : Math.max(0, current);
            const candidates = [lines[start]?.fullText ?? '',
                ...(singleLine || isWordPop ? [] : [lines[start + 1]?.fullText ?? ''])].filter(Boolean);
            if (!candidates.length) return upper;
            const availW = Math.max(180, viewport[0] * (snapshot.horizontal ? 0.44 : 0.90));
            const availH = Math.max(36, viewport[1] * 0.88);
            const maxWraps = 2;
            for (let font = upper; font >= 14; font -= 1) {
                let totalH = 0;
                let fits = true;
                candidates.forEach((line, index) => {
                    const size = snapshot.horizontal || index === 0 ? font : font * 0.78;
                    ctx.font = `700 ${size}px ${fonts}`;
                    const wraps = line.split('\n').reduce((sum, part) => sum + Math.max(1, Math.ceil(ctx.measureText(part).width / availW)), 0);
                    if (wraps > maxWraps) fits = false;
                    const h = wraps * size * 1.32 + 4;
                    totalH = snapshot.horizontal ? Math.max(totalH, h) : totalH + h;
                });
                if (fits && totalH <= availH) return font;
            }
            return Math.max(14, Math.min(upper, 18));
        }
        if (!ctx) return 15;
        const start = snapshot.horizontal ? 2 * Math.floor(Math.max(0, current) / 2) : Math.max(0, current);
        const candidates = [lines[start]?.fullText ?? '',
            ...(singleLine ? [] : [lines[start + 1]?.fullText ?? ''])];
        const width = Math.max(100, viewport[0] * (snapshot.horizontal ? 0.44 : 0.92));
        const height = Math.max(10, viewport[1] * 0.90);
        for (let font = singleLine ? 16 : 15; font >= 9; font--) {
            let used = 0;
            candidates.forEach((line, index) => {
                const size = snapshot.horizontal || index === 0 ? font : font * 0.74;
                ctx.font = `700 ${size}px ${fonts}`;
                const wraps = line.split('\n').reduce((sum, part) => sum + Math.max(1, Math.ceil(ctx.measureText(part).width / width)), 0);
                const lineHeight = wraps * size * 1.36 + 6;
                used = snapshot.horizontal ? Math.max(used, lineHeight) : used + lineHeight;
            });
            if (used <= height) return font;
        }
        return 0;
    }, [snapshot?.desktop, snapshot?.desktopFont, snapshot?.horizontal, isWordPop, lines, current, singleLine, viewport, fonts]);
    const entries = useMemo(() => buildMonetVisibleLineEntries({
        lines,
        currentLineIndex: current,
        activeLine: lines[current] ?? null,
        recentCompletedLine: lines[current - 1] ?? null,
        upcomingLine: lines[current + 1] ?? null,
        currentTime: clock.get(),
        before: snapshot?.horizontal ? (current % 2 === 1 ? 1 : 0) : 0,
        after: snapshot?.horizontal ? (current < 0 || current % 2 === 0 ? 1 : 0) : singleLine ? 0 : 1,
    }), [lines, current, clock, singleLine, snapshot?.desktop, snapshot?.horizontal]);

    useEffect(() => {
        if (!lines.length) return;
        let frame: number | null = null;
        let attempts = 0;
        const check = () => {
            frame = null;
            if (document.hidden) return;
            const rail = document.querySelector('#rail .word-pop-stage, #rail .desktop-lyrics-stage, #rail .lyrics-layout .relative, #rail .compact-overflow');
            const bounds = rail?.getBoundingClientRect();
            const visible = bounds && (rail!.classList.contains('word-pop-stage') || rail!.classList.contains('desktop-lyrics-stage')
                || [...rail!.querySelectorAll('[role=button]')].some(row => {
                    const rect = row.getBoundingClientRect();
                    return rect.height > 0 && rect.bottom > bounds.top && rect.top < bounds.bottom
                        && Number(getComputedStyle(row).opacity) > 0.2;
                }));
            if (visible) {
                (window as any).webkit.messageHandlers.foliaRendered?.postMessage(null);
            } else if (++attempts < 120) {
                frame = requestAnimationFrame(check);
            }
        };
        frame = requestAnimationFrame(check);
        return () => {
            if (frame !== null) cancelAnimationFrame(frame);
        };
    }, [lines, isWordPop, snapshot?.horizontal, snapshot?.lineCount]);

    const overflowRow = useRef<HTMLDivElement>(null);
    useEffect(() => {
        if (desktopFont !== 0 || current < 0) return;
        const move = (time: number) => {
            const row = overflowRow.current;
            if (!row) return;
            const line = lines[current];
            const duration = Math.max(0.1, line.endTime - line.startTime);
            const progress = Math.max(0, Math.min(1, ((time - line.startTime) / duration - 0.10) / 0.80));
            row.scrollLeft = (row.scrollWidth - row.clientWidth) * progress;
        };
        move(clock.get());
        return clock.on('change', move);
    }, [desktopFont, current, lines, clock]);
    if (!snapshot || !lines.length) return null;
    const layoutClass = snapshot.strongContrast ? 'lyrics-layout bright-glass-lyrics' : 'lyrics-layout';
    if (isWordPop) {
        return <MotionConfig reducedMotion={snapshot.reduced ? 'always' : 'never'}>
            <div className={layoutClass}>
                <WordPopLyrics
                    lines={lines}
                    currentIndex={current}
                    clock={clock}
                    fontPx={desktopFont}
                    fontStack={fonts}
                    color={theme.primaryColor}
                    reduced={snapshot.reduced}
                    onSeek={elapsed => (window as any).webkit.messageHandlers.foliaSeek.postMessage(elapsed)}
                />
            </div>
        </MotionConfig>;
    }
    if (snapshot.desktop) {
        return <MotionConfig reducedMotion={snapshot.reduced ? 'always' : 'never'}>
            <div className={layoutClass}>
                <DesktopLyricsStage
                    lines={lines}
                    currentIndex={current}
                    clock={clock}
                    fontPx={desktopFont}
                    fontStack={fonts}
                    color={theme.primaryColor}
                    singleLine={singleLine}
                    horizontal={Boolean(snapshot.horizontal)}
                    reduced={snapshot.reduced}
                    onSeek={elapsed => (window as any).webkit.messageHandlers.foliaSeek.postMessage(elapsed)}
                />
            </div>
        </MotionConfig>;
    }
    if (!snapshot.desktop && desktopFont === 0) {
        const index = Math.max(current, 0);
        return <div className={layoutClass + ' compact-overflow'} style={{color: theme.primaryColor}}>
            {lines.slice(index, index + (singleLine ? 1 : 2)).map((line, slot) =>
                <div ref={slot === 0 ? overflowRow : undefined} key={line.startTime} role="button" tabIndex={0}
                    onClick={() => (window as any).webkit.messageHandlers.foliaSeek.postMessage(line.startTime)}
                    onKeyDown={e => { if (e.key === 'Enter') e.currentTarget.click(); }}
                    style={{overflowX:'auto',scrollbarWidth:'none',whiteSpace:'nowrap',fontSize:slot ? 11 : 13,
                        lineHeight:'1.2',fontWeight:slot ? 500 : 700,opacity:slot ? 0.8 : 1}}>
                    {line.fullText}
                </div>)}
        </div>;
    }
    const isAsymmetricDesktop = Boolean(snapshot.desktop && snapshot.horizontal);
    return <MotionConfig reducedMotion={snapshot.reduced ? 'always' : 'never'}>
        <div
            className={layoutClass}
            style={snapshot.horizontal ? {
                display: 'grid',
                gridTemplateColumns: 'minmax(0, 1fr) minmax(0, 1fr)',
                gap: isAsymmetricDesktop ? 28 : 16,
                alignItems: isAsymmetricDesktop ? 'stretch' : 'center',
            } : undefined}
        >
        {(snapshot.horizontal ? [0, 1] : [-1]).map(slot => {
            const rail = <MonetLyricsRail
                key={`${snapshot.trackKey ?? ''}|${slot}|${snapshot.lineCount}|${snapshot.horizontal ? 1 : 0}|${snapshot.desktop ? desktopFont : 0}|${snapshot.fontFamily ?? ''}`}
                entries={slot < 0 ? entries : entries.filter(entry => entry.index % 2 === slot)}
                lines={lines}
                currentLineIndex={current}
                currentTime={clock}
                theme={theme}
                lyricFontPx={desktopFont}
                inactiveFontPx={desktopFont * 0.78}
                translationFontPx={snapshot.desktop ? 17 : 11}
                fontStack={fonts}
                keywordColoringEnabled={false}
                alignEnd={isAsymmetricDesktop && slot === 1}
                freezeCompletedLines={Boolean(snapshot.desktop && snapshot.horizontal)}
                emptyText=""
                onLyricLineSeek={elapsed => (window as any).webkit.messageHandlers.foliaSeek.postMessage(elapsed)}
            />;
            if (!isAsymmetricDesktop) return rail;
            return <div
                key={`slot-wrap-${slot}`}
                className="slot-wrap"
                style={{
                    display: 'block',
                    textAlign: slot === 0 ? 'left' : 'right',
                    transform: slot === 0 ? 'translateY(-10%)' : 'translateY(10%)',
                }}
            >{rail}</div>;
        })}
        </div>
    </MotionConfig>;
}

let cachedLines: SnapshotLine[] = [];
(window as any).updateFolia = (data: Snapshot) => {
    if (data.lines) cachedLines = data.lines;
    update({...data, lines: cachedLines});
};
createRoot(document.getElementById('rail')!).render(<Rail />);
