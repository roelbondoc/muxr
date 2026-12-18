import { Composition, staticFile } from "remotion";
import { Hero, HERO_FRAMES } from "./Hero";

const loadCasts = async () => {
  const [tour, switcher] = await Promise.all(
    ["tour.json", "switcher.json"].map((name) => fetch(staticFile(name)).then((r) => r.json()))
  );
  return { props: { casts: { tour, switcher } } };
};

export const Root = () => (
  <Composition
    id="Hero"
    component={Hero}
    durationInFrames={HERO_FRAMES}
    fps={30}
    width={1920}
    height={1080}
    defaultProps={{ casts: null }}
    calculateMetadata={loadCasts}
  />
);
