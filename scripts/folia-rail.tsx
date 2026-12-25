import React, {useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState} from 'react';
import {createRoot} from 'react-dom/client';
import {
    AnimatePresence,
    MotionConfig,
    MotionValue,
    motion,
    motionValue,
    useMotionValue,
    useTransform,
} from 'framer-motion';
import MonetLyricsRail from 'folia/MonetLyricsRail';
import {buildMonetVisibleLineEntries} from 'folia/monetLyricsModel';
import {resolveMonetGlow} from 'folia/monetLyricMotion';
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
    translation?: string;
};

type DesktopStyle = 'stage3d' | 'kinetic' | 'karaoke' | 'duet' | 'vertical' | 'minimal';
type AnimationIntensity = 'calm' | 'normal' | 'vivid';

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
    desktopStyle?: DesktopStyle;
    animationIntensity?: AnimationIntensity;
    accentInk?: string;
    secondaryAccentInk?: string;
    particles?: boolean;
    showTranslation?: boolean;
    alignLeft?: boolean;
    songTitle?: string;
    artistName?: string;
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

type NormalizedLine = {
    startTime: number;
    endTime: number;
    fullText: string;
    words: SnapshotWord[];
    translation?: string;
    isInterlude: boolean;
};

type SweepToken = {
    text: string;
    startTime: number;
    endTime: number;
    isSpace: boolean;
};

let update: (data: Snapshot) => void = () => {};
let pushAudioPower: (level: number) => void = () => {};
let kickLayout: () => void = () => {};

const STILL_CLOCK = motionValue(0);
const STILL_POWER = motionValue(0);

const baseTheme = {
    name: 'Notch',
    backgroundColor: '#17191e',
    primaryColor: '#ffffff',
    accentColor: '#ffffff',
    secondaryColor: '#adb2bf',
    fontStyle: 'sans',
    fontWeight: 700,
    animationIntensity: 'normal',
} as const;

const defaultFonts = '-apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif';
const FOLIA_EASE: [number, number, number, number] = [0.22, 1, 0.36, 1];
const FOLIA_SPRING = {type: 'spring' as const, stiffness: 235, damping: 29, mass: 0.78};

const CJK_CHAR_RE = /[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]/;
const CLOSING_PUNCT_RE = /^[,.;:!?\'"’”)\]，。！？、；：）》】]/;
const PAUSE_PUNCT_RE = /[，。！？、；：,.!?;:]/;
const INTERLUDE_PLACEHOLDER_RE = /^[\s·•●○\-—~～/\\|]+$/;

function clamp(v: number, min: number, max: number): number {
    return Math.min(max, Math.max(min, v));
}

function smoothstep(x: number): number {
    const t = clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

function intensityScale(intensity: AnimationIntensity | undefined): number {
    if (intensity === 'calm') return 0.52;
    if (intensity === 'vivid') return 1.32;
    return 1.0;
}

function hexToRgb(hex: string): [number, number, number] {
    const clean = hex.replace('#', '').trim();
    if (clean.length === 6) {
        const r = parseInt(clean.slice(0, 2), 16);
        const g = parseInt(clean.slice(2, 4), 16);
        const b = parseInt(clean.slice(4, 6), 16);
        if (Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b)) {
            return [r, g, b];
        }
    }
    return [126, 247, 212];
}

function hexToRgba(hex: string, alpha: number): string {
    const [r, g, b] = hexToRgb(hex);
    return `rgba(${r}, ${g}, ${b}, ${clamp(alpha, 0, 1).toFixed(3)})`;
}

function mixHex(a: string, b: string, ratio: number): string {
    const [r1, g1, b1] = hexToRgb(a);
    const [r2, g2, b2] = hexToRgb(b);
    const t = clamp(ratio, 0, 1);
    const r = Math.round(r1 + (r2 - r1) * t);
    const g = Math.round(g1 + (g2 - g1) * t);
    const bl = Math.round(b1 + (b2 - b1) * t);
    return `rgb(${r}, ${g}, ${bl})`;
}

function findLineIndex(lines: SnapshotLine[], elapsed: number): number {
    let low = 0;
    let high = lines.length;
    while (low < high) {
        const mid = (low + high) >>> 1;
        if (lines[mid].time <= elapsed) low = mid + 1;
        else high = mid;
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
            ? elapsed % anchor.duration
            : Math.min(anchor.duration, elapsed);
    }
    return Math.max(0, elapsed);
}

function tokenizeForFolia(line: NormalizedLine): SweepToken[] {
    const out: SweepToken[] = [];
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
                    out.push({
                        text: ch,
                        startTime: w.startTime + idx * step,
                        endTime: w.startTime + (idx + 1) * step,
                        isSpace: /^\s+$/.test(ch),
                    });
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
                out.push({
                    text: w.text,
                    startTime: w.startTime,
                    endTime: Math.max(w.startTime + 0.04, w.endTime),
                    isSpace: /^\s+$/.test(w.text),
                });
            }
        }
        if (out.length > 0) return out;
    }

    const rawTokens = line.fullText.match(/[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]|[^\s\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]+\s*|\s+/g) ?? [line.fullText];
    const tokens = rawTokens.filter(t => t.length > 0);
    const weightOf = (t: string) => {
        if (!t.trim()) return 0.22;
        if (PAUSE_PUNCT_RE.test(t) && t.trim().length === 1) return 1.15;
        return Math.min(2.4, 0.72 + t.trim().length * 0.26);
    };
    const totalWeight = tokens.reduce((sum, t) => sum + weightOf(t), 0) || 1;
    const span = Math.max(0.28, (line.endTime - line.startTime) * 0.92);
    let cursor = line.startTime;
    for (const t of tokens) {
        const dur = (weightOf(t) / totalWeight) * span;
        out.push({
            text: t,
            startTime: cursor,
            endTime: cursor + Math.max(0.04, dur),
            isSpace: !t.trim(),
        });
        cursor += dur;
    }
    return out;
}

// MARK: - Zero-Rerender Folia Syllable Sweep (Framer Motion MotionValue)

const FoliaSweepToken: React.FC<{
    token: SweepToken;
    tokenIndex: number;
    lineEndTime: number;
    isActive: boolean;
    isPassed: boolean;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    litColor: string;
    accentColor: string;
    baseColor: string;
    fontPx: number;
    mult: number;
    kinetic?: boolean;
    vertical?: boolean;
    reduced: boolean;
}> = ({
    token,
    tokenIndex,
    lineEndTime,
    isActive,
    isPassed,
    clock,
    audioPower,
    litColor,
    accentColor,
    baseColor,
    fontPx,
    mult,
    kinetic = false,
    vertical = false,
    reduced,
}) => {
    const activeClock = isActive ? clock : STILL_CLOCK;
    const activePower = isActive ? audioPower : STILL_POWER;
    const span = Math.max(0.05, token.endTime - token.startTime);

    const sweepMask = useTransform(activeClock, t => {
        if (!isActive) return 'none';
        if (t <= token.startTime) return 'linear-gradient(90deg, rgba(0,0,0,0) 0%, rgba(0,0,0,0) 100%)';
        if (t >= token.endTime) return 'none';
        const p = (t - token.startTime) / span;
        const feather = 28;
        const head = p * (100 + feather);
        const solid = Math.max(0, head - feather);
        const edge = Math.min(100, head);
        const dir = vertical ? '180deg' : '90deg';
        return `linear-gradient(${dir}, rgba(0,0,0,1) 0%, rgba(0,0,0,1) ${solid.toFixed(1)}%, rgba(0,0,0,0.88) ${((solid + edge) * 0.5).toFixed(1)}%, rgba(0,0,0,0) ${edge.toFixed(1)}%, rgba(0,0,0,0) 100%)`;
    });

    const glowOpacity = useTransform([activeClock, activePower], ([rawT, rawP]) => {
        if (!isActive || token.isSpace) return 0;
        const t = rawT as number;
        const p = rawP as number;
        if (t <= token.startTime) return 0;
        const baseGlow = resolveMonetGlow(t, token.startTime, token.endTime, lineEndTime);
        return clamp(baseGlow * (0.72 + 0.34 * mult) * (0.86 + 0.32 * p), 0, 1);
    });

    const liftEnvelope = useTransform(activeClock, t => {
        if (!isActive || reduced || token.isSpace) return 0;
        if (t <= token.startTime) return 0;
        const attackDur = Math.max(0.08, Math.min(0.28, span * 0.72));
        const releaseDur = kinetic ? Math.max(0.26, span * 0.95) : Math.max(0.32, span * 1.1);
        const peakAt = token.startTime + attackDur;
        if (t <= peakAt) {
            return smoothstep((t - token.startTime) / attackDur);
        }
        const decay = 1 - smoothstep((t - peakAt) / releaseDur);
        return decay;
    });

    const yOffset = useTransform(liftEnvelope, env => {
        if (reduced || !isActive || vertical) return 0;
        const amp = kinetic ? -6.2 * mult : -2.1 * mult;
        return env * amp;
    });

    const scale = useTransform(liftEnvelope, env => {
        if (reduced || !isActive) return 1;
        const boost = kinetic ? 0.145 * mult : (vertical ? 0.045 * mult : 0.032 * mult);
        return 1 + env * boost;
    });

    const rotate = useTransform(liftEnvelope, env => {
        if (reduced || !isActive || !kinetic) return 0;
        const dir = tokenIndex % 2 === 0 ? -1 : 1;
        return dir * 1.6 * mult * Math.sin(env * Math.PI);
    });

    const glowHalo = useMemo(() => {
        const r1 = Math.round(fontPx * (kinetic ? 0.38 : 0.28));
        const r2 = Math.round(fontPx * (kinetic ? 0.85 : 0.68));
        return `0 0 ${r1}px ${hexToRgba(accentColor, 0.92)}, 0 0 ${r2}px ${hexToRgba(accentColor, 0.56)}`;
    }, [accentColor, fontPx, kinetic]);

    const glowPad = Math.max(24, Math.ceil(fontPx * 0.96));
    const crispShadow = '0 1px 3px rgba(0,0,0,0.72), 0 3px 14px rgba(0,0,0,0.38)';
    const litTextColor = useMemo(() => mixHex(litColor, accentColor, kinetic ? 0.22 : 0.12), [litColor, accentColor, kinetic]);
    const rendered = token.text.replace(/ /g, '\u00A0');
    const padY = Math.round(fontPx * 0.35);

    if (!isActive) {
        return (
            <span
                style={{
                    color: isPassed ? litColor : baseColor,
                    textShadow: crispShadow,
                }}
            >
                {rendered}
            </span>
        );
    }

    return (
        <motion.span
            style={{
                position: 'relative',
                display: 'inline-block',
                whiteSpace: 'pre',
                transformOrigin: vertical ? 'center center' : 'center 78%',
                y: yOffset,
                scale,
                rotate,
                willChange: reduced ? 'auto' : 'transform',
            }}
        >
            {/* Compositor-only smoothstep glow halo */}
            {!token.isSpace && (
                <motion.span
                    aria-hidden
                    style={{
                        position: 'absolute',
                        left: -glowPad,
                        right: -glowPad,
                        top: -glowPad,
                        bottom: -glowPad,
                        padding: glowPad,
                        color: 'transparent',
                        textShadow: glowHalo,
                        opacity: glowOpacity,
                        pointerEvents: 'none',
                    }}
                >
                    {rendered}
                </motion.span>
            )}
            {/* Base upcoming glyph */}
            <span
                style={{
                    position: 'relative',
                    color: baseColor,
                    textShadow: crispShadow,
                }}
            >
                {rendered}
            </span>
            {/* Feathered masked lit glyph */}
            <motion.span
                aria-hidden
                style={{
                    position: 'absolute',
                    left: 0,
                    right: 0,
                    top: -padY,
                    bottom: -padY,
                    paddingTop: padY,
                    paddingBottom: padY,
                    color: litTextColor,
                    textShadow: 'none',
                    WebkitMaskImage: sweepMask,
                    maskImage: sweepMask,
                    WebkitMaskRepeat: 'no-repeat',
                    maskRepeat: 'no-repeat',
                    pointerEvents: 'none',
                }}
            >
                {rendered}
            </motion.span>
        </motion.span>
    );
};

const FoliaSweepLine: React.FC<{
    line: NormalizedLine;
    isActive: boolean;
    isPassed?: boolean;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    litColor: string;
    accentColor: string;
    baseColor: string;
    fontPx: number;
    mult: number;
    kinetic?: boolean;
    vertical?: boolean;
    reduced: boolean;
}> = ({
    line,
    isActive,
    isPassed = false,
    clock,
    audioPower,
    litColor,
    accentColor,
    baseColor,
    fontPx,
    mult,
    kinetic = false,
    vertical = false,
    reduced,
}) => {
    const tokens = useMemo(() => tokenizeForFolia(line), [line]);
    return (
        <>
            {tokens.map((tok, idx) => (
                <FoliaSweepToken
                    key={`${line.startTime}-${idx}`}
                    token={tok}
                    tokenIndex={idx}
                    lineEndTime={line.endTime}
                    isActive={isActive}
                    isPassed={isPassed}
                    clock={clock}
                    audioPower={audioPower}
                    litColor={litColor}
                    accentColor={accentColor}
                    baseColor={baseColor}
                    fontPx={fontPx}
                    mult={mult}
                    kinetic={kinetic}
                    vertical={vertical}
                    reduced={reduced}
                />
            ))}
        </>
    );
};

// MARK: - Folia Luminous / Fume Ambient Mist & Delicate Motes

const FoliaAmbientMist: React.FC<{
    accentColor: string;
    secondaryColor: string;
    audioPower: MotionValue<number>;
    intensity: AnimationIntensity;
    enabled: boolean;
    reduced: boolean;
    withMotes?: boolean;
}> = ({accentColor, secondaryColor, audioPower, intensity, enabled, reduced, withMotes = false}) => {
    const mult = intensityScale(intensity);
    const mistScale = useTransform(audioPower, p => 0.94 + p * 0.16 * mult);
    const mistOpacity = useTransform(audioPower, p => clamp((0.20 + p * 0.24) * mult, 0.10, 0.56));
    const secondaryOpacity = useTransform(audioPower, p => clamp((0.15 + p * 0.20) * mult, 0.08, 0.44));

    const motes = useMemo(() => (
        Array.from({length: 10}, (_, i) => ({
            left: `${8 + ((i * 23 + 7) % 84)}%`,
            top: `${26 + ((i * 19 + 11) % 58)}%`,
            size: 2.2 + (i % 3) * 1.1,
            dur: `${7.2 + (i % 4) * 2.1}s`,
            delay: `${-(i * 1.15)}s`,
            dx: `${(i % 2 === 0 ? 1 : -1) * (8 + (i % 4) * 5)}px`,
            op: (0.22 + (i % 3) * 0.10).toFixed(2),
            accent: i % 2 === 0,
        }))
    ), []);

    if (!enabled || reduced) return null;

    return (
        <div
            aria-hidden
            style={{
                position: 'absolute',
                inset: 0,
                pointerEvents: 'none',
                overflow: 'hidden',
                zIndex: 0,
                WebkitMaskImage: 'radial-gradient(ellipse 48% 46% at 50% 50%, black 36%, rgba(0,0,0,0.42) 72%, transparent 98%)',
                maskImage: 'radial-gradient(ellipse 48% 46% at 50% 50%, black 36%, rgba(0,0,0,0.42) 72%, transparent 98%)',
            }}
        >
            {/* Primary Luminous Lobe */}
            <motion.div
                style={{
                    position: 'absolute',
                    left: '12%',
                    right: '12%',
                    top: '8%',
                    bottom: '8%',
                    scale: mistScale,
                    opacity: mistOpacity,
                    background: `radial-gradient(closest-side at 42% 52%, ${hexToRgba(accentColor, 0.34)} 0%, ${hexToRgba(accentColor, 0.16)} 38%, ${hexToRgba(accentColor, 0.04)} 70%, transparent 100%)`,
                    willChange: 'transform, opacity',
                }}
            />
            {/* Secondary Fume Lobe */}
            <motion.div
                style={{
                    position: 'absolute',
                    left: '16%',
                    right: '8%',
                    top: '10%',
                    bottom: '10%',
                    scale: mistScale,
                    opacity: secondaryOpacity,
                    background: `radial-gradient(closest-side at 64% 48%, ${hexToRgba(secondaryColor, 0.30)} 0%, ${hexToRgba(secondaryColor, 0.12)} 42%, transparent 100%)`,
                    willChange: 'transform, opacity',
                }}
            />
            {/* Whisper-light Bokeh Motes (Kinetic mode only) */}
            {withMotes && motes.map((m, idx) => (
                <span
                    key={idx}
                    className="folia-mote"
                    style={{
                        left: m.left,
                        top: m.top,
                        width: m.size,
                        height: m.size,
                        background: m.accent ? hexToRgba(accentColor, 0.85) : 'rgba(255,255,255,0.78)',
                        boxShadow: `0 0 ${m.size * 3}px ${m.accent ? hexToRgba(accentColor, 0.65) : 'rgba(255,255,255,0.45)'}`,
                        ['--dur' as string]: m.dur,
                        ['--delay' as string]: m.delay,
                        ['--dx' as string]: m.dx,
                        ['--op' as string]: m.op,
                    }}
                />
            ))}
        </div>
    );
};

// MARK: - Folia Prelude / Interlude Breathing Dots

const FoliaPreludeOrbs: React.FC<{
    accentColor: string;
    upcomingText?: string;
    fontPx: number;
    fontStack: string;
    align: 'left' | 'center';
    audioPower: MotionValue<number>;
    reduced: boolean;
}> = ({accentColor, upcomingText, fontPx, fontStack, align, audioPower, reduced}) => {
    const dotSize = Math.max(7, Math.min(11, Math.round(fontPx * 0.30)));
    const orbScale = useTransform(audioPower, p => 1 + p * 0.22);

    return (
        <motion.div
            initial={{opacity: 0, y: 6}}
            animate={{opacity: 1, y: 0}}
            exit={{opacity: 0, y: -6}}
            transition={{duration: 0.32, ease: FOLIA_EASE}}
            style={{
                display: 'flex',
                flexDirection: 'column',
                alignItems: align === 'left' ? 'flex-start' : 'center',
                justifyContent: 'center',
                gap: 10,
                fontFamily: fontStack,
                maxWidth: '92%',
            }}
        >
            <motion.div
                style={{
                    display: 'inline-flex',
                    alignItems: 'center',
                    gap: Math.round(dotSize * 1.15),
                    scale: reduced ? 1 : orbScale,
                }}
            >
                {[0, 1, 2].map(idx => (
                    <span
                        key={idx}
                        style={{
                            width: dotSize,
                            height: dotSize,
                            borderRadius: 999,
                            background: idx === 1 ? accentColor : 'rgba(255,255,255,0.88)',
                            boxShadow: `0 0 12px ${hexToRgba(accentColor, 0.72)}, 0 1px 4px rgba(0,0,0,0.45)`,
                            animation: reduced ? undefined : `foliaDotBreath 1.75s ease-in-out ${(idx * 0.24).toFixed(2)}s infinite`,
                        }}
                    />
                ))}
            </motion.div>
            {upcomingText ? (
                <div
                    style={{
                        fontSize: Math.max(13, Math.round(fontPx * 0.56)),
                        fontWeight: 500,
                        color: 'rgba(255,255,255,0.52)',
                        textShadow: '0 1px 6px rgba(0,0,0,0.52)',
                        textAlign: align,
                        maxWidth: '100%',
                        whiteSpace: 'nowrap',
                        overflow: 'hidden',
                        textOverflow: 'ellipsis',
                    }}
                >
                    {upcomingText}
                </div>
            ) : null}
        </motion.div>
    );
};

// MARK: - Stage 1: 莫奈流光 (Folia Monet Floating Focus Stage — Default)

const FoliaMonetStage: React.FC<{
    lines: NormalizedLine[];
    currentIndex: number;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    fontPx: number;
    fontStack: string;
    litColor: string;
    accentColor: string;
    secondaryColor: string;
    intensity: AnimationIntensity;
    particles: boolean;
    showTranslation: boolean;
    alignLeft: boolean;
    reduced: boolean;
    onSeek: (time: number) => void;
}> = ({
    lines,
    currentIndex,
    clock,
    audioPower,
    fontPx,
    fontStack,
    litColor,
    accentColor,
    secondaryColor,
    intensity,
    particles,
    showTranslation,
    alignLeft,
    reduced,
    onSeek,
}) => {
    const [peekOffset, setPeekOffset] = useState(0);
    const peekTimerRef = useRef<number | null>(null);
    const mult = intensityScale(intensity);

    useEffect(() => {
        setPeekOffset(0);
    }, [currentIndex]);

    useEffect(() => () => {
        if (peekTimerRef.current !== null) window.clearTimeout(peekTimerRef.current);
    }, []);

    const handleWheel = useCallback((e: React.WheelEvent) => {
        if (!lines.length || Math.abs(e.deltaY) < 6) return;
        const step = e.deltaY > 0 ? 1 : -1;
        setPeekOffset(prev => {
            const base = Math.max(0, currentIndex);
            const nextIdx = clamp(base + prev + step, 0, lines.length - 1);
            return nextIdx - base;
        });
        if (peekTimerRef.current !== null) window.clearTimeout(peekTimerRef.current);
        peekTimerRef.current = window.setTimeout(() => setPeekOffset(0), 2200);
    }, [currentIndex, lines.length]);

    const activeLine = currentIndex >= 0 ? lines[currentIndex] : null;
    const isInterlude = !activeLine || activeLine.isInterlude;
    const anchorIndex = clamp((currentIndex < 0 ? 0 : currentIndex) + peekOffset, 0, Math.max(0, lines.length - 1));
    const align: 'left' | 'center' = alignLeft ? 'left' : 'center';
    const baseColor = 'rgba(255, 255, 255, 0.36)';

    const visibleIndices = useMemo(() => {
        const out: number[] = [];
        for (let offset = -1; offset <= 1; offset++) {
            const idx = anchorIndex + offset;
            if (idx >= 0 && idx < lines.length && !lines[idx].isInterlude) {
                out.push(idx);
            }
        }
        return out;
    }, [anchorIndex, lines]);

    return (
        <div
            className="folia-desk-stage folia-monet-mask"
            onWheel={handleWheel}
            style={{
                fontFamily: fontStack,
                padding: alignLeft ? '10px 20px 10px 6px' : '10px 26px',
                alignItems: alignLeft ? 'flex-start' : 'center',
            }}
        >
            <FoliaAmbientMist
                accentColor={accentColor}
                secondaryColor={secondaryColor}
                audioPower={audioPower}
                intensity={intensity}
                enabled={particles}
                reduced={reduced}
            />

            <div
                style={{
                    position: 'relative',
                    zIndex: 1,
                    width: '100%',
                    display: 'flex',
                    flexDirection: 'column',
                    alignItems: alignLeft ? 'flex-start' : 'center',
                    justifyContent: 'center',
                    gap: Math.max(8, Math.round(fontPx * 0.34)),
                }}
            >
                <AnimatePresence mode="popLayout" initial={false}>
                    {isInterlude && peekOffset === 0 ? (
                        <FoliaPreludeOrbs
                            key="monet-prelude"
                            accentColor={accentColor}
                            upcomingText={lines[Math.max(0, currentIndex + 1)]?.fullText}
                            fontPx={fontPx}
                            fontStack={fontStack}
                            align={align}
                            audioPower={audioPower}
                            reduced={reduced}
                        />
                    ) : (
                        visibleIndices.map(idx => {
                            const line = lines[idx];
                            const offset = idx - anchorIndex;
                            const isFocal = offset === 0;
                            const isActuallyActive = idx === currentIndex;
                            const isPassed = idx < currentIndex;
                            const targetScale = isFocal ? 1 : (offset < 0 ? 0.80 : 0.84);
                            const targetOpacity = isFocal ? 1 : (offset < 0 ? 0.32 : 0.54);
                            const subSize = Math.min(24, Math.max(12, Math.round(fontPx * 0.46)));

                            return (
                                <motion.div
                                    key={`monet-${idx}-${line.startTime}`}
                                    layout={reduced ? false : 'position'}
                                    role="button"
                                    tabIndex={0}
                                    onClick={() => {
                                        setPeekOffset(0);
                                        onSeek(line.startTime);
                                    }}
                                    onKeyDown={e => {
                                        if (e.key === 'Enter' || e.key === ' ') {
                                            e.preventDefault();
                                            setPeekOffset(0);
                                            onSeek(line.startTime);
                                        }
                                    }}
                                    initial={reduced ? {opacity: targetOpacity} : {
                                        opacity: 0,
                                        y: offset >= 0 ? 22 : -22,
                                        scale: targetScale * 0.96,
                                    }}
                                    animate={{
                                        opacity: targetOpacity,
                                        y: 0,
                                        scale: targetScale,
                                    }}
                                    exit={reduced ? {opacity: 0} : {
                                        opacity: 0,
                                        y: offset <= 0 ? -24 : 24,
                                        scale: targetScale * 0.94,
                                        transition: {duration: 0.22, ease: FOLIA_EASE},
                                    }}
                                    transition={{
                                        layout: FOLIA_SPRING,
                                        y: FOLIA_SPRING,
                                        scale: FOLIA_SPRING,
                                        opacity: {duration: 0.30, ease: FOLIA_EASE},
                                    }}
                                    style={{
                                        width: '100%',
                                        textAlign: align,
                                        transformOrigin: alignLeft ? 'left center' : 'center center',
                                        cursor: 'pointer',
                                        userSelect: 'none',
                                        WebkitUserSelect: 'none',
                                    }}
                                >
                                    <div
                                        style={{
                                            fontSize: fontPx,
                                            fontWeight: isFocal ? 800 : 600,
                                            lineHeight: 1.24,
                                            letterSpacing: '0.01em',
                                            textWrap: 'balance',
                                            wordBreak: 'break-word',
                                        }}
                                    >
                                        <FoliaSweepLine
                                            line={line}
                                            isActive={isActuallyActive}
                                            isPassed={isPassed}
                                            clock={clock}
                                            audioPower={audioPower}
                                            litColor={litColor}
                                            accentColor={accentColor}
                                            baseColor={isFocal ? baseColor : 'rgba(255, 255, 255, 0.72)'}
                                            fontPx={fontPx}
                                            mult={mult}
                                            reduced={reduced}
                                        />
                                    </div>
                                    {isFocal && showTranslation && line.translation ? (
                                        <motion.div
                                            key={`monet-tr-${idx}`}
                                            initial={reduced ? {opacity: 0.78} : {opacity: 0, y: 6}}
                                            animate={{opacity: 0.78, y: 0}}
                                            transition={{duration: 0.28, delay: 0.04, ease: FOLIA_EASE}}
                                            style={{
                                                marginTop: Math.max(4, Math.round(fontPx * 0.16)),
                                                fontSize: subSize,
                                                fontWeight: 500,
                                                lineHeight: 1.32,
                                                color: 'rgba(244, 248, 255, 0.84)',
                                                textShadow: '0 1px 6px rgba(0,0,0,0.58)',
                                                textWrap: 'balance',
                                            }}
                                        >
                                            {line.translation}
                                        </motion.div>
                                    ) : null}
                                </motion.div>
                            );
                        })
                    )}
                </AnimatePresence>
            </div>
        </div>
    );
};

// MARK: - Stage 2: 跃动 PV (Folia Kinetic / Tilt Stage)

const FoliaKineticStage: React.FC<{
    lines: NormalizedLine[];
    currentIndex: number;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    fontPx: number;
    fontStack: string;
    litColor: string;
    accentColor: string;
    secondaryColor: string;
    intensity: AnimationIntensity;
    particles: boolean;
    showTranslation: boolean;
    reduced: boolean;
    onSeek: (time: number) => void;
}> = ({
    lines,
    currentIndex,
    clock,
    audioPower,
    fontPx,
    fontStack,
    litColor,
    accentColor,
    secondaryColor,
    intensity,
    particles,
    showTranslation,
    reduced,
    onSeek,
}) => {
    const activeLine = currentIndex >= 0 ? lines[currentIndex] : null;
    const nextLine = lines[Math.max(0, currentIndex + 1)] ?? null;
    const isInterlude = !activeLine || activeLine.isInterlude;
    const mult = intensityScale(intensity);
    const pvFont = Math.min(62, Math.max(20, Math.round(fontPx * 1.08)));
    const subText = (showTranslation && activeLine?.translation)
        ? activeLine.translation
        : (!nextLine?.isInterlude ? nextLine?.fullText : undefined);

    return (
        <div
            className="folia-desk-stage"
            style={{
                fontFamily: fontStack,
                padding: '10px 26px',
                perspective: '980px',
            }}
        >
            <FoliaAmbientMist
                accentColor={accentColor}
                secondaryColor={secondaryColor}
                audioPower={audioPower}
                intensity={intensity}
                enabled={particles}
                reduced={reduced}
                withMotes
            />
            <div
                style={{
                    position: 'relative',
                    zIndex: 1,
                    width: '100%',
                    display: 'flex',
                    flexDirection: 'column',
                    alignItems: 'center',
                    justifyContent: 'center',
                }}
            >
                <AnimatePresence mode="wait">
                    {isInterlude ? (
                        <FoliaPreludeOrbs
                            key="kinetic-prelude"
                            accentColor={accentColor}
                            upcomingText={!nextLine?.isInterlude ? nextLine?.fullText : undefined}
                            fontPx={fontPx}
                            fontStack={fontStack}
                            align="center"
                            audioPower={audioPower}
                            reduced={reduced}
                        />
                    ) : (
                        <motion.div
                            key={`kinetic-${currentIndex}-${activeLine.startTime}`}
                            role="button"
                            tabIndex={0}
                            onClick={() => onSeek(activeLine.startTime)}
                            onKeyDown={e => { if (e.key === 'Enter') onSeek(activeLine.startTime); }}
                            initial={reduced ? {opacity: 1} : {
                                opacity: 0,
                                y: 18,
                                scale: 0.94,
                                rotateX: 12 * mult,
                            }}
                            animate={{
                                opacity: 1,
                                y: 0,
                                scale: 1,
                                rotateX: 0,
                            }}
                            exit={reduced ? {opacity: 0} : {
                                opacity: 0,
                                y: -14,
                                scale: 0.96,
                                rotateX: -8 * mult,
                            }}
                            transition={{duration: 0.30, ease: FOLIA_EASE}}
                            style={{
                                width: '100%',
                                maxWidth: '96%',
                                textAlign: 'center',
                                cursor: 'pointer',
                                userSelect: 'none',
                                WebkitUserSelect: 'none',
                                transformStyle: 'preserve-3d',
                            }}
                        >
                            <div
                                style={{
                                    fontSize: pvFont,
                                    fontWeight: 900,
                                    lineHeight: 1.24,
                                    letterSpacing: '0.02em',
                                    textWrap: 'balance',
                                    wordBreak: 'break-word',
                                }}
                            >
                                <FoliaSweepLine
                                    line={activeLine}
                                    isActive
                                    clock={clock}
                                    audioPower={audioPower}
                                    litColor={litColor}
                                    accentColor={accentColor}
                                    baseColor="rgba(255, 255, 255, 0.38)"
                                    fontPx={pvFont}
                                    mult={mult}
                                    kinetic
                                    reduced={reduced}
                                />
                            </div>
                            {subText ? (
                                <motion.div
                                    initial={reduced ? {opacity: 0.64} : {opacity: 0, y: 6}}
                                    animate={{opacity: showTranslation && activeLine.translation ? 0.78 : 0.48, y: 0}}
                                    transition={{duration: 0.28, delay: 0.05, ease: FOLIA_EASE}}
                                    style={{
                                        marginTop: Math.max(6, Math.round(pvFont * 0.20)),
                                        fontSize: Math.min(24, Math.max(12, Math.round(pvFont * 0.42))),
                                        fontWeight: 600,
                                        color: 'rgba(244, 248, 255, 0.88)',
                                        textShadow: '0 1px 8px rgba(0,0,0,0.58)',
                                        whiteSpace: 'nowrap',
                                        overflow: 'hidden',
                                        textOverflow: 'ellipsis',
                                        maxWidth: '90%',
                                        marginInline: 'auto',
                                    }}
                                >
                                    {subText}
                                </motion.div>
                            ) : null}
                        </motion.div>
                    )}
                </AnimatePresence>
            </div>
        </div>
    );
};

// MARK: - Stage 3 & 6: 浮名流光 (Dual-Line Karaoke) & 极简灵动 (Minimal Single-Line)

const FoliaSingleLineTrack: React.FC<{
    line: NormalizedLine;
    clock: MotionValue<number>;
    fontPx: number;
    fontStack: string;
    reduced: boolean;
    children: React.ReactNode;
}> = ({line, clock, fontPx, fontStack, reduced, children}) => {
    const viewportRef = useRef<HTMLDivElement>(null);
    const trackRef = useRef<HTMLDivElement>(null);
    const [layout, setLayout] = useState<{overflow: number; usableW: number; contentW: number}>({
        overflow: 0,
        usableW: 0,
        contentW: 0,
    });
    const x = useMotionValue(0);
    const edgeMask = useMotionValue('none');
    const inset = Math.max(18, Math.round(fontPx * 0.42));
    const padY = Math.max(28, Math.round(fontPx * 0.82));

    const wordTimeline = useMemo(() => {
        if (!line.words || line.words.length < 2) return null;
        const weights = line.words.map(w => {
            let sum = 0;
            for (const ch of w.text) {
                if (CJK_CHAR_RE.test(ch)) sum += 1.85;
                else if (/\s/.test(ch)) sum += 0.55;
                else sum += 1.0;
            }
            return Math.max(0.4, sum);
        });
        const total = weights.reduce((a, b) => a + b, 0);
        if (total <= 0) return null;
        const firstStart = line.words[0].startTime;
        const lastEnd = line.words[line.words.length - 1].endTime;
        if (lastEnd <= firstStart + 0.05) return null;
        let acc = 0;
        return line.words.map((w, i) => {
            const cumStart = acc / total;
            acc += weights[i];
            const cumEnd = acc / total;
            return {
                startTime: w.startTime,
                endTime: Math.max(w.startTime + 0.02, w.endTime),
                cumStart,
                cumEnd,
            };
        });
    }, [line]);

    useLayoutEffect(() => {
        const measure = () => {
            const vp = viewportRef.current;
            const tr = trackRef.current;
            if (!vp || !tr) return;
            const usableW = Math.max(1, vp.clientWidth - inset * 2);
            const contentW = Math.ceil(tr.scrollWidth);
            const overflow = contentW > usableW + 4 ? Math.ceil(contentW - usableW) : 0;
            setLayout(prev =>
                prev.overflow === overflow && prev.usableW === usableW && prev.contentW === contentW
                    ? prev
                    : {overflow, usableW, contentW}
            );
        };
        measure();
        let ro: ResizeObserver | null = null;
        if (typeof ResizeObserver !== 'undefined') {
            ro = new ResizeObserver(measure);
            if (viewportRef.current) ro.observe(viewportRef.current);
            if (trackRef.current) ro.observe(trackRef.current);
        }
        let cancelled = false;
        (document as any).fonts?.ready?.then(() => {
            if (!cancelled) measure();
        });
        return () => {
            cancelled = true;
            ro?.disconnect();
        };
    }, [line.fullText, fontPx, fontStack]);

    useLayoutEffect(() => {
        const {overflow, usableW, contentW} = layout;
        if (overflow <= 0 || contentW <= 0) {
            x.set(0);
            edgeMask.set('none');
            return;
        }
        const visibleRatio = clamp(usableW / contentW, 0.15, 0.95);
        const leadIn = clamp(visibleRatio * 0.42, 0.08, 0.36);
        const leadOut = 1 - leadIn;
        const span = Math.max(0.08, leadOut - leadIn);
        const lineDur = Math.max(0.25, line.endTime - line.startTime);

        let lastMask = '';
        let lastX = Number.NaN;
        let lastT = Number.NEGATIVE_INFINITY;
        let maxRawP = 0;

        const setMask = (nextMask: string) => {
            if (nextMask !== lastMask) {
                lastMask = nextMask;
                edgeMask.set(nextMask);
            }
        };

        const sync = (t: number) => {
            if (t < lastT - 0.1) {
                maxRawP = 0;
            }
            lastT = t;

            let rawP: number;
            if (wordTimeline && wordTimeline.length > 0) {
                const first = wordTimeline[0];
                const last = wordTimeline[wordTimeline.length - 1];
                if (t <= first.startTime) {
                    rawP = 0;
                } else if (t >= last.endTime) {
                    rawP = 1;
                } else {
                    rawP = 0;
                    for (let i = 0; i < wordTimeline.length; i++) {
                        const seg = wordTimeline[i];
                        if (t < seg.startTime) {
                            rawP = seg.cumStart;
                            break;
                        }
                        if (t <= seg.endTime) {
                            const frac = clamp((t - seg.startTime) / Math.max(0.02, seg.endTime - seg.startTime), 0, 1);
                            rawP = seg.cumStart + (seg.cumEnd - seg.cumStart) * frac;
                            break;
                        }
                        rawP = seg.cumEnd;
                    }
                }
            } else {
                rawP = clamp((t - line.startTime) / lineDur, 0, 1);
            }

            if (rawP > maxRawP) {
                maxRawP = rawP;
            } else {
                rawP = maxRawP;
            }

            let curX: number;
            if (reduced) {
                curX = rawP < 0.5 ? 0 : -overflow;
            } else {
                const u = clamp((rawP - leadIn) / span, 0, 1);
                curX = -overflow * smoothstep(u);
            }

            if (curX !== lastX) {
                lastX = curX;
                x.set(curX);
            }

            const leftFade = Math.round(clamp(-curX * 0.85, 0, 36));
            const rightFade = Math.round(clamp((overflow + curX) * 0.85, 0, 36));
            if (leftFade === 0 && rightFade === 0) {
                setMask('none');
            } else {
                const leftStop = leftFade > 0 ? `transparent 0px, black ${leftFade}px` : 'black 0px';
                const rightStop = rightFade > 0 ? `black calc(100% - ${rightFade}px), transparent 100%` : 'black 100%';
                setMask(`linear-gradient(90deg, ${leftStop}, ${rightStop})`);
            }
        };

        sync(clock.get());
        return clock.on('change', sync);
    }, [layout, line, wordTimeline, clock, reduced, x, edgeMask]);

    const isOverflowing = layout.overflow > 0;
    return (
        <motion.div
            ref={viewportRef}
            style={{
                position: 'relative',
                width: '100%',
                overflow: 'hidden',
                paddingTop: padY,
                paddingBottom: padY,
                marginTop: -padY,
                marginBottom: -padY,
                paddingLeft: inset,
                paddingRight: inset,
                boxSizing: 'border-box',
                display: 'flex',
                alignItems: 'center',
                justifyContent: isOverflowing ? 'flex-start' : 'center',
                WebkitMaskImage: edgeMask,
                maskImage: edgeMask,
            }}
        >
            <motion.div
                ref={trackRef}
                style={{
                    display: 'inline-flex',
                    alignItems: 'baseline',
                    whiteSpace: 'nowrap',
                    x,
                    willChange: isOverflowing && !reduced ? 'transform' : 'auto',
                }}
            >
                {children}
            </motion.div>
        </motion.div>
    );
};

const FoliaFlowStage: React.FC<{
    lines: NormalizedLine[];
    currentIndex: number;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    fontPx: number;
    fontStack: string;
    litColor: string;
    accentColor: string;
    secondaryColor: string;
    intensity: AnimationIntensity;
    particles: boolean;
    showTranslation: boolean;
    singleLine: boolean;
    reduced: boolean;
    onSeek: (time: number) => void;
}> = ({
    lines,
    currentIndex,
    clock,
    audioPower,
    fontPx,
    fontStack,
    litColor,
    accentColor,
    secondaryColor,
    intensity,
    particles,
    showTranslation,
    singleLine,
    reduced,
    onSeek,
}) => {
    const activeLine = currentIndex >= 0 ? lines[currentIndex] : null;
    const nextLine = lines[Math.max(0, currentIndex + 1)] ?? null;
    const isInterlude = !activeLine || activeLine.isInterlude;
    const mult = intensityScale(intensity);

    return (
        <div className="folia-desk-stage" style={{fontFamily: fontStack, padding: singleLine ? '6px 18px' : '8px 24px'}}>
            {!singleLine && (
                <FoliaAmbientMist
                    accentColor={accentColor}
                    secondaryColor={secondaryColor}
                    audioPower={audioPower}
                    intensity={intensity}
                    enabled={particles}
                    reduced={reduced}
                />
            )}
            <div
                style={{
                    position: 'relative',
                    zIndex: 1,
                    width: '100%',
                    display: 'flex',
                    flexDirection: 'column',
                    alignItems: 'center',
                    justifyContent: 'center',
                    gap: singleLine ? 4 : Math.max(7, Math.round(fontPx * 0.28)),
                }}
            >
                <AnimatePresence mode="wait">
                    {isInterlude ? (
                        <FoliaPreludeOrbs
                            key="flow-prelude"
                            accentColor={accentColor}
                            upcomingText={!nextLine?.isInterlude ? nextLine?.fullText : undefined}
                            fontPx={fontPx}
                            fontStack={fontStack}
                            align="center"
                            audioPower={audioPower}
                            reduced={reduced}
                        />
                    ) : (
                        <motion.div
                            key={`flow-${currentIndex}-${activeLine.startTime}`}
                            role="button"
                            tabIndex={0}
                            onClick={() => onSeek(activeLine.startTime)}
                            onKeyDown={e => { if (e.key === 'Enter') onSeek(activeLine.startTime); }}
                            initial={reduced ? {opacity: 1} : {opacity: 0, y: 12}}
                            animate={{opacity: 1, y: 0}}
                            exit={reduced ? {opacity: 0} : {opacity: 0, y: -10}}
                            transition={{duration: 0.26, ease: FOLIA_EASE}}
                            style={{
                                width: '100%',
                                textAlign: 'center',
                                cursor: 'pointer',
                                userSelect: 'none',
                                WebkitUserSelect: 'none',
                            }}
                        >
                            {singleLine ? (
                                <div
                                    style={{
                                        fontSize: fontPx,
                                        fontWeight: 800,
                                        lineHeight: 1.22,
                                    }}
                                >
                                    <FoliaSingleLineTrack
                                        line={activeLine}
                                        clock={clock}
                                        fontPx={fontPx}
                                        fontStack={fontStack}
                                        reduced={reduced}
                                    >
                                        <FoliaSweepLine
                                            line={activeLine}
                                            isActive
                                            clock={clock}
                                            audioPower={audioPower}
                                            litColor={litColor}
                                            accentColor={accentColor}
                                            baseColor="rgba(255, 255, 255, 0.36)"
                                            fontPx={fontPx}
                                            mult={mult}
                                            reduced={reduced}
                                        />
                                    </FoliaSingleLineTrack>
                                </div>
                            ) : (
                                <div
                                    style={{
                                        fontSize: fontPx,
                                        fontWeight: 800,
                                        lineHeight: 1.24,
                                        textWrap: 'balance',
                                        wordBreak: 'break-word',
                                    }}
                                >
                                    <FoliaSweepLine
                                        line={activeLine}
                                        isActive
                                        clock={clock}
                                        audioPower={audioPower}
                                        litColor={litColor}
                                        accentColor={accentColor}
                                        baseColor="rgba(255, 255, 255, 0.36)"
                                        fontPx={fontPx}
                                        mult={mult}
                                        reduced={reduced}
                                    />
                                </div>
                            )}
                            {showTranslation && activeLine.translation ? (
                                <div
                                    style={{
                                        marginTop: Math.max(4, Math.round(fontPx * 0.14)),
                                        fontSize: Math.min(24, Math.max(13, Math.round(fontPx * 0.44))),
                                        fontWeight: 500,
                                        color: 'rgba(244, 248, 255, 0.78)',
                                        textShadow: '0 1px 6px rgba(0,0,0,0.58)',
                                        ...(singleLine ? {
                                            whiteSpace: 'nowrap' as const,
                                            overflow: 'hidden' as const,
                                            textOverflow: 'ellipsis' as const,
                                            maxWidth: '94%',
                                            marginInline: 'auto',
                                        } : {
                                            textWrap: 'balance' as const,
                                        }),
                                    }}
                                >
                                    {activeLine.translation}
                                </div>
                            ) : null}
                        </motion.div>
                    )}
                </AnimatePresence>

                {!singleLine && !isInterlude && nextLine && !nextLine.isInterlude && !(showTranslation && activeLine?.translation) ? (
                    <motion.div
                        key={`flow-next-${currentIndex + 1}`}
                        role="button"
                        tabIndex={0}
                        onClick={() => onSeek(nextLine.startTime)}
                        onKeyDown={e => { if (e.key === 'Enter') onSeek(nextLine.startTime); }}
                        initial={reduced ? {opacity: 0.54} : {opacity: 0, y: 8}}
                        animate={{opacity: 0.54, y: 0}}
                        transition={{duration: 0.28, ease: FOLIA_EASE}}
                        style={{
                            fontSize: Math.max(14, Math.round(fontPx * 0.72)),
                            fontWeight: 600,
                            color: 'rgba(255,255,255,0.88)',
                            textShadow: '0 1px 6px rgba(0,0,0,0.52)',
                            textAlign: 'center',
                            maxWidth: '92%',
                            whiteSpace: 'nowrap',
                            overflow: 'hidden',
                            textOverflow: 'ellipsis',
                            cursor: 'pointer',
                            userSelect: 'none',
                        }}
                    >
                        {nextLine.fullText}
                    </motion.div>
                ) : null}
            </div>
        </div>
    );
};

// MARK: - Stage 4: 对位群唱 (Asymmetric Staggered Duet)

const FoliaDuetStage: React.FC<{
    lines: NormalizedLine[];
    currentIndex: number;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    fontPx: number;
    fontStack: string;
    litColor: string;
    accentColor: string;
    intensity: AnimationIntensity;
    showTranslation: boolean;
    reduced: boolean;
    onSeek: (time: number) => void;
}> = ({
    lines,
    currentIndex,
    clock,
    audioPower,
    fontPx,
    fontStack,
    litColor,
    accentColor,
    intensity,
    showTranslation,
    reduced,
    onSeek,
}) => {
    const safeIndex = Math.max(0, currentIndex);
    const pairStart = 2 * Math.floor(safeIndex / 2);
    const topLine = lines[pairStart] ?? null;
    const bottomLine = lines[pairStart + 1] ?? null;
    const isPrelude = currentIndex < 0;
    const mult = intensityScale(intensity);

    if (isPrelude) {
        return (
            <div className="folia-desk-stage" style={{fontFamily: fontStack, padding: '8px 26px'}}>
                <FoliaPreludeOrbs
                    accentColor={accentColor}
                    upcomingText={lines[0]?.fullText}
                    fontPx={fontPx}
                    fontStack={fontStack}
                    align="center"
                    audioPower={audioPower}
                    reduced={reduced}
                />
            </div>
        );
    }

    const renderTrack = (line: NormalizedLine | null, idx: number, align: 'left' | 'right') => {
        if (!line || line.isInterlude) return <div style={{minHeight: fontPx * 1.15}} />;
        const isActive = idx === currentIndex;
        const isPassed = idx < currentIndex;
        return (
            <motion.div
                key={`duet-${idx}-${line.startTime}`}
                role="button"
                tabIndex={0}
                onClick={() => onSeek(line.startTime)}
                onKeyDown={e => { if (e.key === 'Enter') onSeek(line.startTime); }}
                initial={reduced ? {opacity: isActive ? 1 : 0.56} : {
                    opacity: 0,
                    x: align === 'left' ? -14 : 14,
                }}
                animate={{
                    opacity: isActive ? 1 : (isPassed ? 0.52 : 0.62),
                    x: 0,
                    scale: isActive ? 1 : 0.94,
                }}
                transition={{duration: 0.30, ease: FOLIA_EASE}}
                style={{
                    width: '100%',
                    textAlign: align,
                    transformOrigin: align === 'left' ? 'left center' : 'right center',
                    cursor: 'pointer',
                    userSelect: 'none',
                    WebkitUserSelect: 'none',
                }}
            >
                <div
                    style={{
                        fontSize: fontPx,
                        fontWeight: isActive ? 800 : 600,
                        lineHeight: 1.24,
                        textWrap: 'balance',
                        wordBreak: 'break-word',
                    }}
                >
                    <FoliaSweepLine
                        line={line}
                        isActive={isActive}
                        isPassed={isPassed}
                        clock={clock}
                        audioPower={audioPower}
                        litColor={litColor}
                        accentColor={accentColor}
                        baseColor={isActive ? 'rgba(255,255,255,0.36)' : 'rgba(255,255,255,0.72)'}
                        fontPx={fontPx}
                        mult={mult}
                        reduced={reduced}
                    />
                </div>
                {isActive && showTranslation && line.translation ? (
                    <div
                        style={{
                            marginTop: 4,
                            fontSize: Math.min(24, Math.max(12, Math.round(fontPx * 0.46))),
                            fontWeight: 500,
                            color: 'rgba(244,248,255,0.76)',
                            textShadow: '0 1px 6px rgba(0,0,0,0.56)',
                        }}
                    >
                        {line.translation}
                    </div>
                ) : null}
            </motion.div>
        );
    };

    return (
        <div className="folia-duet-grid" style={{fontFamily: fontStack}}>
            {renderTrack(topLine, pairStart, 'left')}
            {renderTrack(bottomLine, pairStart + 1, 'right')}
        </div>
    );
};

// MARK: - Stage 5: 诗意竖排 (Folia Vertical Poetry)

const FoliaVerticalStage: React.FC<{
    lines: NormalizedLine[];
    currentIndex: number;
    clock: MotionValue<number>;
    audioPower: MotionValue<number>;
    fontPx: number;
    fontStack: string;
    litColor: string;
    accentColor: string;
    intensity: AnimationIntensity;
    showTranslation: boolean;
    songTitle?: string;
    reduced: boolean;
    onSeek: (time: number) => void;
}> = ({
    lines,
    currentIndex,
    clock,
    audioPower,
    fontPx,
    fontStack,
    litColor,
    accentColor,
    intensity,
    showTranslation,
    songTitle,
    reduced,
    onSeek,
}) => {
    const activeLine = currentIndex >= 0 ? lines[currentIndex] : null;
    const nextLine = lines[Math.max(0, currentIndex + 1)] ?? null;
    const isInterlude = !activeLine || activeLine.isInterlude;
    const mult = intensityScale(intensity);
    const mainSize = clamp(fontPx, 18, 40);
    const subSize = Math.max(13, Math.round(mainSize * 0.68));
    const cleanTitle = (songTitle ?? '').trim();

    if (isInterlude) {
        return (
            <div className="folia-desk-stage" style={{fontFamily: fontStack}}>
                <FoliaPreludeOrbs
                    accentColor={accentColor}
                    upcomingText={!nextLine?.isInterlude ? nextLine?.fullText : undefined}
                    fontPx={mainSize}
                    fontStack={fontStack}
                    align="center"
                    audioPower={audioPower}
                    reduced={reduced}
                />
            </div>
        );
    }

    return (
        <div className="folia-vertical-root" style={{fontFamily: fontStack}}>
            {/* Active Right Poetry Column */}
            <AnimatePresence mode="wait">
                <motion.div
                    key={`vert-main-${currentIndex}-${activeLine.startTime}`}
                    role="button"
                    tabIndex={0}
                    className="folia-vertical-col"
                    onClick={() => onSeek(activeLine.startTime)}
                    onKeyDown={e => { if (e.key === 'Enter') onSeek(activeLine.startTime); }}
                    initial={reduced ? {opacity: 1} : {opacity: 0, y: 14}}
                    animate={{opacity: 1, y: 0}}
                    exit={reduced ? {opacity: 0} : {opacity: 0, y: -12}}
                    transition={{duration: 0.30, ease: FOLIA_EASE}}
                    style={{
                        fontSize: mainSize,
                        fontWeight: 800,
                        userSelect: 'none',
                        WebkitUserSelect: 'none',
                    }}
                >
                    <FoliaSweepLine
                        line={activeLine}
                        isActive
                        clock={clock}
                        audioPower={audioPower}
                        litColor={litColor}
                        accentColor={accentColor}
                        baseColor="rgba(255, 255, 255, 0.38)"
                        fontPx={mainSize}
                        mult={mult}
                        vertical
                        reduced={reduced}
                    />
                </motion.div>
            </AnimatePresence>

            {/* Optional Translation or Next Line Column */}
            {showTranslation && activeLine.translation ? (
                <motion.div
                    key={`vert-tr-${currentIndex}`}
                    className="folia-vertical-col"
                    initial={reduced ? {opacity: 0.72} : {opacity: 0, y: 10}}
                    animate={{opacity: 0.72, y: 0}}
                    transition={{duration: 0.30, delay: 0.05, ease: FOLIA_EASE}}
                    style={{
                        fontSize: subSize,
                        fontWeight: 500,
                        color: 'rgba(244, 248, 255, 0.86)',
                        textShadow: '0 2px 8px rgba(0,0,0,0.58)',
                        marginTop: 18,
                    }}
                >
                    {activeLine.translation}
                </motion.div>
            ) : nextLine && !nextLine.isInterlude ? (
                <div
                    role="button"
                    tabIndex={0}
                    className="folia-vertical-col"
                    onClick={() => onSeek(nextLine.startTime)}
                    onKeyDown={e => { if (e.key === 'Enter') onSeek(nextLine.startTime); }}
                    style={{
                        fontSize: subSize,
                        fontWeight: 600,
                        color: 'rgba(255, 255, 255, 0.82)',
                        opacity: 0.44,
                        textShadow: '0 2px 8px rgba(0,0,0,0.55)',
                        marginTop: 24,
                        userSelect: 'none',
                    }}
                >
                    {nextLine.fullText}
                </div>
            ) : null}

            {/* Subtle Song Colophon Seal */}
            {cleanTitle ? (
                <div
                    aria-hidden
                    className="folia-vertical-col"
                    style={{
                        fontSize: 11,
                        fontWeight: 600,
                        letterSpacing: '0.18em',
                        color: hexToRgba(accentColor, 0.62),
                        textShadow: '0 1px 4px rgba(0,0,0,0.55)',
                        alignSelf: 'flex-end',
                        marginBottom: 8,
                        pointerEvents: 'none',
                        userSelect: 'none',
                    }}
                >
                    「{cleanTitle.slice(0, 12)}」
                </div>
            ) : null}
        </div>
    );
};

// MARK: - Root Rail Component

function Rail() {
    const [snapshot, setSnapshot] = useState<Snapshot>();
    const [current, setCurrent] = useState(-1);
    const clock = useMotionValue(0);
    const audioPower = useMotionValue(0);
    const anchorRef = useRef<PlaybackAnchor | null>(null);
    const rafRef = useRef<number | null>(null);
    const audioTargetRef = useRef(0);
    const audioSmoothRef = useRef(0);
    const lastAudioSignalAtRef = useRef(0);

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
            const nowPerf = performance.now();
            const nowElapsed = estimateElapsed(anchor, nowPerf);
            clock.set(nowElapsed);

            // Smooth audio energy envelope (real CoreAudio tap if fresh, gentle organic breath fallback)
            const hasLiveAudio = (nowPerf - lastAudioSignalAtRef.current) < 550;
            const targetPower = anchor.playing
                ? (hasLiveAudio ? audioTargetRef.current : (0.10 + 0.06 * Math.sin(nowPerf * 0.0022)))
                : 0;
            const coeff = targetPower > audioSmoothRef.current ? 0.24 : 0.10;
            audioSmoothRef.current += (targetPower - audioSmoothRef.current) * coeff;
            audioPower.set(audioSmoothRef.current);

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

        pushAudioPower = level => {
            if (!Number.isFinite(level)) return;
            audioTargetRef.current = clamp(level, 0, 1);
            lastAudioSignalAtRef.current = performance.now();
        };

        update = data => {
            document.documentElement.classList.toggle('desktop-lyrics', Boolean(data.desktop));
            if (window.innerWidth >= 40 && window.innerHeight >= 12) {
                setViewport(prev => (prev[0] === window.innerWidth && prev[1] === window.innerHeight ? prev : [window.innerWidth, window.innerHeight]));
            }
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
            if (!anchor.playing) {
                audioTargetRef.current = 0;
                audioSmoothRef.current = 0;
                audioPower.set(0);
            }
            setSnapshot(previous => previous?.key === data.key
                && previous.lines.length === data.lines.length
                && previous.reduced === data.reduced
                && previous.playing === data.playing
                && previous.desktopFont === data.desktopFont
                && previous.fontFamily === data.fontFamily
                && previous.albumInk === data.albumInk
                && previous.accentInk === data.accentInk
                && previous.secondaryAccentInk === data.secondaryAccentInk
                && previous.lightSurface === data.lightSurface
                && previous.strongContrast === data.strongContrast
                && previous.lineCount === data.lineCount
                && previous.horizontal === data.horizontal
                && previous.wordPop === data.wordPop
                && previous.desktopStyle === data.desktopStyle
                && previous.animationIntensity === data.animationIntensity
                && previous.particles === data.particles
                && previous.showTranslation === data.showTranslation
                && previous.alignLeft === data.alignLeft
                && previous.songTitle === data.songTitle ? previous : data);
            const nextIndex = findLineIndex(data.lines, initialElapsed);
            setCurrent(prev => (prev === nextIndex ? prev : nextIndex));
            if (anchor.playing && anchor.rate > 0 && !document.hidden) {
                if (rafRef.current === null) rafRef.current = requestAnimationFrame(step);
            } else {
                stopLoop();
            }
        };

        kickLayout = () => {
            if (window.innerWidth >= 40 && window.innerHeight >= 12) {
                setViewport(prev => (prev[0] === window.innerWidth && prev[1] === window.innerHeight ? prev : [window.innerWidth, window.innerHeight]));
            }
            const anchor = anchorRef.current;
            if (anchor) {
                const nowElapsed = estimateElapsed(anchor, performance.now());
                clock.set(nowElapsed);
                const nextIndex = findLineIndex(anchor.lines, nowElapsed);
                setCurrent(prev => (prev === nextIndex ? prev : nextIndex));
                if (anchor.playing && anchor.rate > 0 && !document.hidden && rafRef.current === null) {
                    rafRef.current = requestAnimationFrame(step);
                }
            }
        };

        (window as any).webkit.messageHandlers.foliaReady.postMessage(null);
        return () => {
            stopLoop();
            document.removeEventListener('visibilitychange', handleVisibility);
            kickLayout = () => {};
        };
    }, [clock, audioPower]);

    const lines = useMemo<NormalizedLine[]>(() => snapshot?.lines.map((line, index, list) => {
        const nextTime = list[index + 1]?.time;
        const maxEnd = nextTime !== undefined
            ? Math.max(line.time + 0.05, nextTime)
            : Math.max(line.time + 0.5, snapshot.duration > 0 ? snapshot.duration : line.time + 5);
        const trimmed = (line.text ?? '').trim();
        const isInterlude = !trimmed || INTERLUDE_PLACEHOLDER_RE.test(trimmed);
        const text = isInterlude ? '间奏' : trimmed;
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
            translation: line.translation?.trim() || undefined,
            isInterlude,
        };
    }) ?? [], [snapshot?.lines, snapshot?.duration]);

    const theme = useMemo(() => ({
        ...baseTheme,
        primaryColor: snapshot?.albumInk ?? baseTheme.primaryColor,
        accentColor: snapshot?.accentInk ?? snapshot?.albumInk ?? '#7ef7d4',
        secondaryAccentColor: snapshot?.secondaryAccentInk ?? snapshot?.accentInk ?? '#7bb8ff',
        secondaryColor: baseTheme.secondaryColor,
    }), [snapshot?.albumInk, snapshot?.accentInk, snapshot?.secondaryAccentInk]);

    const singleLine = snapshot?.lineCount === 1;
    const resolvedStyle: DesktopStyle = snapshot?.desktopStyle
        ?? (snapshot?.wordPop ? 'kinetic' : snapshot?.horizontal ? 'duet' : singleLine ? 'minimal' : 'stage3d');
    const intensity: AnimationIntensity = snapshot?.animationIntensity ?? 'normal';
    const particlesEnabled = snapshot?.particles !== false;
    const showTranslation = snapshot?.showTranslation !== false;
    const alignLeft = Boolean(snapshot?.alignLeft);

    const fonts = snapshot?.desktop && snapshot.fontFamily === 'noto-sans'
        ? '"Noto Sans SC", "PingFang SC", "Hiragino Sans GB", ' + defaultFonts
        : snapshot?.desktop && snapshot.fontFamily === 'noto-serif'
            ? '"Noto Serif SC", "Songti SC", "STSong", ' + defaultFonts
            : defaultFonts;

    const [viewport, setViewport] = useState(() => [window.innerWidth, window.innerHeight]);
    useEffect(() => {
        const resize = () => {
            if (window.innerWidth >= 40 && window.innerHeight >= 12) {
                setViewport(prev => (prev[0] === window.innerWidth && prev[1] === window.innerHeight ? prev : [window.innerWidth, window.innerHeight]));
            }
        };
        window.addEventListener('resize', resize);
        let observer: ResizeObserver | null = null;
        const root = document.getElementById('rail');
        if (root && typeof ResizeObserver !== 'undefined') {
            observer = new ResizeObserver(entries => {
                const rect = entries[0]?.contentRect;
                if (rect && rect.width >= 40 && rect.height >= 12) {
                    const w = Math.round(rect.width);
                    const h = Math.round(rect.height);
                    setViewport(prev => (prev[0] === w && prev[1] === h ? prev : [w, h]));
                }
            });
            observer.observe(root);
        }
        return () => {
            window.removeEventListener('resize', resize);
            observer?.disconnect();
        };
    }, []);

    // Desktop floating lyrics strictly lock the user-chosen font size across the entire song
    // (matching Folia / Apple Music AMLL / LyricsX / NetEase): never resize per lyric line.
    const desktopOnlyFont = useMemo(() => {
        if (!snapshot?.desktop) return 27;
        const requested = clamp(snapshot.desktopFont ?? 27, 12, 60);
        if (resolvedStyle === 'vertical') {
            return clamp(requested, 18, 40);
        }
        const heightFactor = resolvedStyle === 'minimal' ? 0.54
            : resolvedStyle === 'kinetic' ? 0.42
            : resolvedStyle === 'karaoke' ? 0.38
            : resolvedStyle === 'duet' ? 0.36
            : 0.28;
        const maxForH = Math.max(16, Math.floor(viewport[1] * heightFactor));
        return Math.min(requested, maxForH);
    }, [snapshot?.desktop, snapshot?.desktopFont, resolvedStyle, viewport[1]]);

    const compactNotchFont = useMemo(() => {
        if (!snapshot) return 16;
        if (snapshot.desktop) return 15;
        const canvas = document.createElement('canvas');
        const ctx = canvas.getContext('2d');
        // Notch compact rail font measurement (preserved intact)
        if (!ctx) return 15;
        if (viewport[0] < 40 || viewport[1] < 12) return singleLine ? 15 : 14;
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
    }, [snapshot?.desktop, snapshot?.horizontal, lines, current, singleLine, viewport, fonts]);

    const desktopFont = snapshot?.desktop ? desktopOnlyFont : compactNotchFont;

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
            const rail = document.querySelector('#rail .folia-desk-stage, #rail .folia-duet-grid, #rail .folia-vertical-root, #rail .lyrics-layout .relative, #rail .compact-overflow');
            const bounds = rail?.getBoundingClientRect();
            const isDirectStage = rail && (
                rail.classList.contains('folia-desk-stage')
                || rail.classList.contains('folia-duet-grid')
                || rail.classList.contains('folia-vertical-root')
            );
            const visible = bounds && (isDirectStage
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
    }, [lines, resolvedStyle, snapshot?.horizontal, snapshot?.lineCount]);

    const overflowRow = useRef<HTMLDivElement>(null);
    useEffect(() => {
        if (desktopFont !== 0 || current < 0) return;
        const move = (time: number) => {
            const row = overflowRow.current;
            if (!row) return;
            const line = lines[current];
            const duration = Math.max(0.1, line.endTime - line.startTime);
            const progress = clamp(((time - line.startTime) / duration - 0.10) / 0.80, 0, 1);
            row.scrollLeft = (row.scrollWidth - row.clientWidth) * progress;
        };
        move(clock.get());
        return clock.on('change', move);
    }, [desktopFont, current, lines, clock]);

    if (!snapshot || !lines.length) return null;
    const layoutClass = snapshot.strongContrast ? 'lyrics-layout bright-glass-lyrics' : 'lyrics-layout';
    const postSeek = (elapsed: number) => (window as any).webkit.messageHandlers.foliaSeek.postMessage(elapsed);

    if (snapshot.desktop) {
        return (
            <MotionConfig reducedMotion={snapshot.reduced ? 'always' : 'never'}>
                <div className={layoutClass}>
                    {resolvedStyle === 'stage3d' ? (
                        <FoliaMonetStage
                            lines={lines}
                            currentIndex={current}
                            clock={clock}
                            audioPower={audioPower}
                            fontPx={desktopFont}
                            fontStack={fonts}
                            litColor={theme.primaryColor}
                            accentColor={theme.accentColor}
                            secondaryColor={theme.secondaryAccentColor}
                            intensity={intensity}
                            particles={particlesEnabled}
                            showTranslation={showTranslation}
                            alignLeft={alignLeft}
                            reduced={snapshot.reduced}
                            onSeek={postSeek}
                        />
                    ) : resolvedStyle === 'kinetic' ? (
                        <FoliaKineticStage
                            lines={lines}
                            currentIndex={current}
                            clock={clock}
                            audioPower={audioPower}
                            fontPx={desktopFont}
                            fontStack={fonts}
                            litColor={theme.primaryColor}
                            accentColor={theme.accentColor}
                            secondaryColor={theme.secondaryAccentColor}
                            intensity={intensity}
                            particles={particlesEnabled}
                            showTranslation={showTranslation}
                            reduced={snapshot.reduced}
                            onSeek={postSeek}
                        />
                    ) : resolvedStyle === 'duet' ? (
                        <FoliaDuetStage
                            lines={lines}
                            currentIndex={current}
                            clock={clock}
                            audioPower={audioPower}
                            fontPx={desktopFont}
                            fontStack={fonts}
                            litColor={theme.primaryColor}
                            accentColor={theme.accentColor}
                            intensity={intensity}
                            showTranslation={showTranslation}
                            reduced={snapshot.reduced}
                            onSeek={postSeek}
                        />
                    ) : resolvedStyle === 'vertical' ? (
                        <FoliaVerticalStage
                            lines={lines}
                            currentIndex={current}
                            clock={clock}
                            audioPower={audioPower}
                            fontPx={desktopFont}
                            fontStack={fonts}
                            litColor={theme.primaryColor}
                            accentColor={theme.accentColor}
                            intensity={intensity}
                            showTranslation={showTranslation}
                            songTitle={snapshot.songTitle}
                            reduced={snapshot.reduced}
                            onSeek={postSeek}
                        />
                    ) : (
                        <FoliaFlowStage
                            lines={lines}
                            currentIndex={current}
                            clock={clock}
                            audioPower={audioPower}
                            fontPx={desktopFont}
                            fontStack={fonts}
                            litColor={theme.primaryColor}
                            accentColor={theme.accentColor}
                            secondaryColor={theme.secondaryAccentColor}
                            intensity={intensity}
                            particles={particlesEnabled}
                            showTranslation={showTranslation}
                            singleLine={resolvedStyle === 'minimal' || singleLine}
                            reduced={snapshot.reduced}
                            onSeek={postSeek}
                        />
                    )}
                </div>
            </MotionConfig>
        );
    }

    // Notch built-in compact lyrics (unchanged)
    if (!snapshot.desktop && desktopFont === 0) {
        const index = Math.max(current, 0);
        return <div className={layoutClass + ' compact-overflow'} style={{color: theme.primaryColor}}>
            {lines.slice(index, index + (singleLine ? 1 : 2)).map((line, slot) =>
                <div ref={slot === 0 ? overflowRow : undefined} key={line.startTime} role="button" tabIndex={0}
                    onClick={() => postSeek(line.startTime)}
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
                onLyricLineSeek={postSeek}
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
let cachedTrackKey: string | undefined;
(window as any).updateFolia = (data: Snapshot) => {
    if (data.lines) {
        cachedLines = data.lines;
        cachedTrackKey = data.trackKey;
    } else if (data.trackKey && cachedTrackKey && data.trackKey !== cachedTrackKey) {
        cachedLines = [];
        cachedTrackKey = data.trackKey;
    }
    update({...data, lines: cachedLines});
};
(window as any).setFoliaAudioPower = (level: number) => {
    pushAudioPower(level);
};
(window as any).kickFoliaLayout = () => {
    kickLayout();
};
createRoot(document.getElementById('rail')!).render(<Rail />);
