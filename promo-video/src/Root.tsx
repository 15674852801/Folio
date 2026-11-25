import React from "react";
import { Composition } from "remotion";
import { FolioPromo } from "./FolioPromo";
import { FPS, HEIGHT, TOTAL_FRAMES, WIDTH } from "./theme/designSystem";

export const RemotionRoot: React.FC = () => {
  return (
    <Composition
      id="FolioPromo"
      component={FolioPromo}
      durationInFrames={TOTAL_FRAMES}
      fps={FPS}
      width={WIDTH}
      height={HEIGHT}
    />
  );
};
