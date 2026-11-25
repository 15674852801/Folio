import React from "react";
import { AbsoluteFill, Audio, Sequence, staticFile } from "remotion";
import { StageBackdrop } from "./components/StageBackdrop";
import { Scene01Hero } from "./scenes/Scene01Hero";
import { Scene02TreeInspector } from "./scenes/Scene02TreeInspector";
import { Scene03ViewsDualPane } from "./scenes/Scene03ViewsDualPane";
import { Scene04CutTransfer } from "./scenes/Scene04CutTransfer";
import { Scene05ContextRename } from "./scenes/Scene05ContextRename";
import { Scene06CmdKTerminal } from "./scenes/Scene06CmdKTerminal";
import { Scene07VfsThemeMorph } from "./scenes/Scene07VfsThemeMorph";
import { Scene08Finale } from "./scenes/Scene08Finale";
import { SCENES } from "./theme/designSystem";

export const FolioPromo: React.FC = () => {
  return (
    <AbsoluteFill style={{ backgroundColor: "#03050a" }}>
      {/* Continuous atmospheric studio lighting across all 52 seconds */}
      <StageBackdrop />

      {/* Synchronized Studio Electronic Soundtrack + Tactile UI SFX */}
      <Audio src={staticFile("soundtrack.wav")} volume={1} />

      <Sequence from={SCENES.hero.start} durationInFrames={SCENES.hero.duration}>
        <Scene01Hero />
      </Sequence>

      <Sequence
        from={SCENES.treeInspector.start}
        durationInFrames={SCENES.treeInspector.duration}
      >
        <Scene02TreeInspector />
      </Sequence>

      <Sequence
        from={SCENES.viewsDualPane.start}
        durationInFrames={SCENES.viewsDualPane.duration}
      >
        <Scene03ViewsDualPane />
      </Sequence>

      <Sequence
        from={SCENES.cutTransfer.start}
        durationInFrames={SCENES.cutTransfer.duration}
      >
        <Scene04CutTransfer />
      </Sequence>

      <Sequence
        from={SCENES.contextRename.start}
        durationInFrames={SCENES.contextRename.duration}
      >
        <Scene05ContextRename />
      </Sequence>

      <Sequence
        from={SCENES.cmdKTerminal.start}
        durationInFrames={SCENES.cmdKTerminal.duration}
      >
        <Scene06CmdKTerminal />
      </Sequence>

      <Sequence
        from={SCENES.vfsThemeMorph.start}
        durationInFrames={SCENES.vfsThemeMorph.duration}
      >
        <Scene07VfsThemeMorph />
      </Sequence>

      <Sequence
        from={SCENES.finale.start}
        durationInFrames={SCENES.finale.duration}
      >
        <Scene08Finale />
      </Sequence>
    </AbsoluteFill>
  );
};
