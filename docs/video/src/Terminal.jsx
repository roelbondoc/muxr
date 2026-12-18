import { loadFont } from "@remotion/google-fonts/JetBrainsMono";

const { fontFamily } = loadFont("normal", { weights: ["400", "700"], subsets: ["latin"] });

export const FONT_SIZE = 20;
export const CELL_W = FONT_SIZE * 0.6;
export const CELL_H = FONT_SIZE * 1.3;

const BOLD = 1;
const UNDERLINE = 2;
const DIM = 8;

export const keyframeAt = (cast, castFrame) => {
  const frames = cast.keyframes;
  let lo = 0;
  let hi = frames.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (frames[mid].f <= castFrame) lo = mid;
    else hi = mid - 1;
  }
  return frames[lo];
};

export const rowRuns = (cast, keyframe, row) => cast.rowTable[keyframe.rows[row]];

const Run = ({ run }) => {
  const [col, span, text, fg, bg, flags] = run;
  return (
    <span
      style={{
        position: "absolute",
        left: col * CELL_W,
        width: span * CELL_W,
        overflow: "hidden",
        textAlign: [...text].length === 1 && span > 1 ? "center" : undefined,
        height: CELL_H,
        color: fg ?? undefined,
        background: bg ?? undefined,
        fontWeight: flags & BOLD ? 700 : 400,
        opacity: flags & DIM ? 0.6 : 1,
        textDecoration: flags & UNDERLINE ? "underline" : undefined,
      }}
    >
      {text}
    </span>
  );
};

export const Terminal = ({ cast, castFrame }) => {
  const keyframe = keyframeAt(cast, castFrame);
  const [cursorRow, cursorCol, cursorVisible] = keyframe.cursor;
  return (
    <div
      style={{
        position: "relative",
        width: cast.cols * CELL_W,
        height: cast.rows * CELL_H,
        background: cast.background,
        color: cast.foreground,
        fontFamily,
        fontSize: FONT_SIZE,
        lineHeight: `${CELL_H}px`,
        whiteSpace: "pre",
        fontVariantLigatures: "none",
      }}
    >
      {keyframe.rows.map((_, r) => (
        <div key={r} style={{ position: "absolute", top: r * CELL_H, left: 0, right: 0, height: CELL_H }}>
          {rowRuns(cast, keyframe, r).map((run, i) => <Run key={i} run={run} />)}
        </div>
      ))}
      {cursorVisible && (
        <div
          style={{
            position: "absolute",
            top: cursorRow * CELL_H,
            left: cursorCol * CELL_W,
            width: CELL_W,
            height: CELL_H,
            background: cast.foreground,
            opacity: 0.85,
          }}
        />
      )}
    </div>
  );
};

export { fontFamily as monoFamily };
