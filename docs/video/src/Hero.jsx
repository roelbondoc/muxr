import {
  AbsoluteFill,
  Audio,
  Easing,
  Sequence,
  interpolate,
  spring,
  staticFile,
  useCurrentFrame,
  useVideoConfig,
} from "remotion";
import { loadFont } from "@remotion/google-fonts/Archivo";
import { CELL_H, CELL_W, Terminal, keyframeAt, monoFamily, rowRuns } from "./Terminal";

const { fontFamily: displayFamily } = loadFont("normal", { weights: ["500", "800"], subsets: ["latin"] });

const ACCENT = "#5fd4ea";
const INK = "#e5e7f2";
const MUTED = "#8d93aa";
const CHIP_BG = "#d0d0d0";
const OVERLAP = 14;
const VIEW_W = 1180;
const WINDOW_TOP = 176;
const TITLEBAR = 34;

const CENTER = { col: 63, row: 20.5 };

const SCENES = [
  {
    cast: "tour",
    from: 0.0,
    to: 4.7,
    duration: 150,
    caption: ["Say how many panes.", "muxr does the geometry."],
    camera: [{ at: 0, zoom: 1, ...CENTER }, { at: 1, zoom: 1.04, ...CENTER }],
  },
  {
    cast: "tour",
    from: 35.2,
    to: 45.0,
    duration: 250,
    caption: ["Ten layouts.", "One key each."],
    camera: [{ at: 0, zoom: 1.04, ...CENTER }, { at: 1, zoom: 1, ...CENTER }],
  },
  {
    cast: "switcher",
    from: 8.8,
    to: 10.2,
    duration: 150,
    caption: ["Every pane, every session.", "Summarised by a local model."],
    camera: [{ at: 0, zoom: 1, ...CENTER }, { at: 0.45, zoom: 1.5, col: 63, row: 8.9 }, { at: 1, zoom: 1.55, col: 63, row: 8.9 }],
    spotlight: { x: 3, y: 5.6, w: 120, h: 6.6, at: [0.35, 0.55] },
  },
];

const TITLE_FRAMES = 80;
const END_FRAMES = 110;
const DURATIONS = [TITLE_FRAMES, ...SCENES.map((s) => s.duration), END_FRAMES];
const STARTS = DURATIONS.reduce((starts, d, i) => (i === 0 ? [0] : [...starts, starts[i - 1] + DURATIONS[i - 1] - OVERLAP]), []);
export const HERO_FRAMES = STARTS[STARTS.length - 1] + END_FRAMES;

const clamp = { extrapolateLeft: "clamp", extrapolateRight: "clamp" };
const easeOut = Easing.out(Easing.cubic);
const easeInOut = Easing.inOut(Easing.cubic);

const fadeIn = (frame) => interpolate(frame, [0, OVERLAP], [0, 1], { ...clamp, easing: easeOut });

const Backdrop = () => {
  const frame = useCurrentFrame();
  const drift = Math.sin(frame / 90) * 6;
  return (
    <AbsoluteFill
      style={{
        background: `radial-gradient(120% 90% at ${30 + drift}% ${18 + drift / 2}%, #1d2233 0%, #12131a 55%, #0b0c11 100%)`,
      }}
    />
  );
};

const Vignette = () => (
  <AbsoluteFill style={{ background: "radial-gradient(ellipse at center, transparent 55%, rgba(0,0,0,0.45) 100%)", pointerEvents: "none" }} />
);

const CaptionScrim = () => (
  <div
    style={{
      position: "absolute",
      top: 0,
      left: 0,
      right: 0,
      height: 230,
      background: "linear-gradient(to bottom, rgba(11,12,17,0.85) 0%, rgba(11,12,17,0.55) 60%, transparent 100%)",
    }}
  />
);

const Glow = ({ width, height }) => (
  <div
    style={{
      position: "absolute",
      width: width * 1.1,
      height: height * 0.9,
      left: -width * 0.05,
      top: height * 0.1,
      background: "radial-gradient(ellipse at center, rgba(95,212,234,0.16) 0%, transparent 65%)",
      filter: "blur(40px)",
    }}
  />
);

const Window = ({ children, width, height }) => (
  <div
    style={{
      position: "relative",
      width,
      height: height + TITLEBAR,
      borderRadius: 14,
      overflow: "hidden",
      background: "#1e1e2e",
      boxShadow: "0 50px 140px rgba(0,0,0,0.6), 0 0 0 1px rgba(255,255,255,0.07)",
    }}
  >
    <div style={{ height: TITLEBAR, display: "flex", alignItems: "center", gap: 8, paddingLeft: 14, background: "#181825" }}>
      {["#f38ba8", "#f9e2af", "#a6e3a1"].map((c) => (
        <div key={c} style={{ width: 12, height: 12, borderRadius: 6, background: c, opacity: 0.85 }} />
      ))}
    </div>
    <div style={{ position: "relative", width, height, overflow: "hidden" }}>{children}</div>
  </div>
);

const cameraAt = (stops, progress) => {
  const next = stops.findIndex((s) => s.at >= progress);
  if (next <= 0) return stops[Math.max(next, 0)];
  const a = stops[next - 1];
  const b = stops[next];
  const t = easeInOut((progress - a.at) / (b.at - a.at || 1));
  const mix = (key) => a[key] + (b[key] - a[key]) * t;
  return { zoom: mix("zoom"), col: mix("col"), row: mix("row") };
};

const chipKeys = (cast, keyframe) => {
  const chip = rowRuns(cast, keyframe, cast.rows - 1).find((run) => run[4] === CHIP_BG);
  return chip ? chip[2].trim().split(/\s{2,}/) : [];
};

const isPress = (before, after) => {
  if (after.length === 0) return false;
  const a = after.join(" ");
  const b = before.join(" ");
  return a !== b && !b.endsWith(a);
};

const pressFrames = (cast) => {
  if (cast.pressFrames) return cast.pressFrames;
  let previous = [];
  cast.pressFrames = cast.keyframes.flatMap((k) => {
    const keys = chipKeys(cast, k);
    const pressed = isPress(previous, keys);
    previous = keys;
    return pressed ? [k.f] : [];
  });
  return cast.pressFrames;
};

const lastPressBefore = (cast, castFrame) => {
  const presses = pressFrames(cast).filter((f) => f <= castFrame);
  return presses.length ? presses[presses.length - 1] : null;
};

const castFrameFor = (scene, cast, frame) => {
  const progress = Math.min(frame / (scene.duration - 1), 1);
  return Math.round((scene.from + (scene.to - scene.from) * progress) * cast.fps);
};

const sceneFrameFor = (scene, cast, castFrame) =>
  Math.round(((castFrame / cast.fps - scene.from) / (scene.to - scene.from)) * (scene.duration - 1));

const Keycaps = ({ cast, castFrame, visible }) => {
  const { fps } = useVideoConfig();
  const keys = chipKeys(cast, keyframeAt(cast, castFrame)).slice(-4);
  const pressed = lastPressBefore(cast, castFrame);
  if (keys.length === 0 || pressed === null) return null;
  const pop = spring({ frame: castFrame - pressed, fps, config: { damping: 13, stiffness: 200 } });
  return (
    <div
      style={{
        position: "absolute",
        bottom: 84,
        left: 0,
        right: 0,
        display: "flex",
        justifyContent: "center",
        gap: 14,
        opacity: visible,
      }}
    >
      {keys.map((key, i) => {
        const last = i === keys.length - 1;
        return (
          <div
            key={`${pressed}-${i}`}
            style={{
              fontFamily: monoFamily,
              fontSize: 34,
              fontWeight: 700,
              color: last ? "#0d1017" : INK,
              background: last ? ACCENT : "rgba(30,33,48,0.92)",
              border: `1px solid ${last ? ACCENT : "rgba(255,255,255,0.14)"}`,
              borderBottomWidth: 4,
              borderRadius: 10,
              padding: "10px 20px",
              minWidth: 64,
              textAlign: "center",
              opacity: last ? 1 : 0.4 + 0.2 * (i - (keys.length - 4)),
              transform: last ? `translateY(${(1 - pop) * 10}px) scale(${0.88 + 0.12 * pop})` : undefined,
              boxShadow: last ? `0 0 ${24 * pop}px rgba(95,212,234,0.45), 0 12px 30px rgba(0,0,0,0.4)` : "0 12px 30px rgba(0,0,0,0.4)",
            }}
          >
            {key}
          </div>
        );
      })}
    </div>
  );
};

const KeyClicks = ({ scene, cast }) =>
  pressFrames(cast)
    .filter((f) => f > scene.from * cast.fps && f <= scene.to * cast.fps)
    .map((f) => (
      <Sequence key={f} from={sceneFrameFor(scene, cast, f)} durationInFrames={6}>
        <Audio src={staticFile("click.wav")} volume={0.55} />
      </Sequence>
    ));

const Caption = ({ lines, frame, duration }) => {
  const enter = (delay) => interpolate(frame, [delay, delay + 18], [0, 1], { ...clamp, easing: easeOut });
  const exit = interpolate(frame, [duration - OVERLAP - 10, duration - OVERLAP], [1, 0], clamp);
  return (
    <div style={{ position: "absolute", top: 40, left: 0, right: 0, textAlign: "center", fontFamily: displayFamily, opacity: exit }}>
      {lines.map((line, i) => (
        <div
          key={line}
          style={{
            fontSize: i === 0 ? 60 : 34,
            fontWeight: i === 0 ? 800 : 500,
            letterSpacing: i === 0 ? "-0.03em" : "-0.01em",
            color: i === 0 ? INK : MUTED,
            opacity: enter(4 + i * 8),
            transform: `translateY(${(1 - enter(4 + i * 8)) * 24}px)`,
            textShadow: "0 4px 30px rgba(0,0,0,0.6)",
          }}
        >
          {line}
        </div>
      ))}
    </div>
  );
};

const Spotlight = ({ spot, progress }) => {
  const strength = interpolate(progress, spot.at, [0, 1], { ...clamp, easing: easeInOut });
  return (
    <div
      style={{
        position: "absolute",
        left: spot.x * CELL_W,
        top: spot.y * CELL_H,
        width: spot.w * CELL_W,
        height: spot.h * CELL_H,
        borderRadius: 6,
        boxShadow: `0 0 0 4000px rgba(8,9,14,${0.55 * strength}), 0 0 0 2px rgba(95,212,234,${0.6 * strength})`,
      }}
    />
  );
};

const CastScene = ({ scene, cast, first }) => {
  const frame = useCurrentFrame();
  const progress = Math.min(frame / (scene.duration - 1), 1);
  const castFrame = castFrameFor(scene, cast, frame);
  const termW = cast.cols * CELL_W;
  const termH = cast.rows * CELL_H;
  const viewH = VIEW_W * (termH / termW);
  const base = VIEW_W / termW;
  const camera = cameraAt(scene.camera, progress);
  const settle = interpolate(frame, [0, OVERLAP * 2], [first ? 0.94 : 0.985, 1], { ...clamp, easing: easeOut });
  const zoom = camera.zoom * settle;
  const left = (1920 - VIEW_W) / 2;
  const contentTop = WINDOW_TOP + TITLEBAR;
  const focusX = left + camera.col * CELL_W * base;
  const focusY = contentTop + camera.row * CELL_H * base;
  const anchorX = left + VIEW_W / 2;
  const anchorY = contentTop + viewH / 2;
  const keycapsVisible = interpolate(frame, [scene.duration - OVERLAP - 8, scene.duration - OVERLAP], [1, 0], clamp);

  return (
    <AbsoluteFill style={{ opacity: fadeIn(frame) }}>
      <Backdrop />
      <AbsoluteFill style={{ transformOrigin: "0 0", transform: `translate(${anchorX - focusX * zoom}px, ${anchorY - focusY * zoom}px) scale(${zoom})` }}>
        <div style={{ position: "absolute", left, top: WINDOW_TOP }}>
          <Glow width={VIEW_W} height={viewH} />
          <Window width={VIEW_W} height={viewH}>
            <div style={{ position: "absolute", transformOrigin: "0 0", transform: `scale(${base})` }}>
              <Terminal cast={cast} castFrame={castFrame} />
              {scene.spotlight && <Spotlight spot={scene.spotlight} progress={progress} />}
            </div>
          </Window>
        </div>
      </AbsoluteFill>
      <CaptionScrim />
      <Caption lines={scene.caption} frame={frame} duration={scene.duration} />
      <Keycaps cast={cast} castFrame={castFrame} visible={keycapsVisible} />
      <KeyClicks scene={scene} cast={cast} />
      <Vignette />
    </AbsoluteFill>
  );
};

const TitleCard = () => {
  const frame = useCurrentFrame();
  const rise = interpolate(frame, [4, 30], [0, 1], { ...clamp, easing: easeOut });
  const caretOn = Math.floor(frame / 16) % 2 === 0;
  return (
    <AbsoluteFill>
      <Backdrop />
      <AbsoluteFill style={{ alignItems: "center", justifyContent: "center", fontFamily: displayFamily }}>
        <div
          style={{
            position: "absolute",
            width: 900,
            height: 500,
            background: "radial-gradient(ellipse at center, rgba(95,212,234,0.14) 0%, transparent 65%)",
            filter: "blur(30px)",
            opacity: rise,
          }}
        />
        <div style={{ transform: `translateY(${(1 - rise) * 30}px)`, opacity: rise, textAlign: "center" }}>
          <div style={{ fontSize: 190, fontWeight: 800, letterSpacing: "-0.05em", color: INK, lineHeight: 1 }}>
            muxr
            <span style={{ fontFamily: monoFamily, fontWeight: 400, fontSize: 120, color: ACCENT, opacity: caretOn ? 1 : 0 }}>▊</span>
          </div>
          <div style={{ fontSize: 48, fontWeight: 500, color: MUTED, marginTop: 18 }}>Stop resizing panes. Pick a layout instead.</div>
        </div>
      </AbsoluteFill>
      <Vignette />
    </AbsoluteFill>
  );
};

const EndCard = () => {
  const frame = useCurrentFrame();
  const rise = (delay) => interpolate(frame, [delay, delay + 22], [0, 1], { ...clamp, easing: easeOut });
  return (
    <AbsoluteFill style={{ opacity: fadeIn(frame) }}>
      <Backdrop />
      <AbsoluteFill style={{ alignItems: "center", justifyContent: "center", gap: 36, fontFamily: displayFamily }}>
        <div style={{ fontSize: 72, fontWeight: 800, letterSpacing: "-0.03em", color: INK, opacity: rise(6), transform: `translateY(${(1 - rise(6)) * 20}px)` }}>
          A tiling terminal multiplexer in pure Ruby.
        </div>
        <div
          style={{
            fontFamily: monoFamily,
            fontSize: 44,
            color: INK,
            background: "#14151d",
            border: "1px solid #2b2f40",
            borderRadius: 10,
            padding: "18px 34px",
            opacity: rise(14),
            transform: `translateY(${(1 - rise(14)) * 20}px)`,
            boxShadow: "0 0 60px rgba(95,212,234,0.12)",
          }}
        >
          <span style={{ color: ACCENT }}>$</span> gem install muxr
        </div>
        <div style={{ fontFamily: monoFamily, fontSize: 26, color: MUTED, opacity: rise(22) }}>github.com/roelbondoc/muxr</div>
      </AbsoluteFill>
      <Vignette />
    </AbsoluteFill>
  );
};

export const Hero = ({ casts }) => {
  const frame = useCurrentFrame();
  if (!casts) return <Backdrop />;
  const fromBlack = interpolate(frame, [0, 12], [1, 0], clamp);
  const toBlack = interpolate(frame, [HERO_FRAMES - 16, HERO_FRAMES - 1], [0, 1], clamp);
  return (
    <AbsoluteFill style={{ background: "#0b0c11" }}>
      <Sequence durationInFrames={TITLE_FRAMES}>
        <TitleCard />
      </Sequence>
      {SCENES.map((scene, i) => (
        <Sequence key={i} from={STARTS[i + 1]} durationInFrames={scene.duration}>
          <CastScene scene={scene} cast={casts[scene.cast]} first={i === 0} />
        </Sequence>
      ))}
      <Sequence from={STARTS[STARTS.length - 1]} durationInFrames={END_FRAMES}>
        <EndCard />
      </Sequence>
      <AbsoluteFill style={{ background: "#000", opacity: Math.max(fromBlack, toBlack), pointerEvents: "none" }} />
    </AbsoluteFill>
  );
};
