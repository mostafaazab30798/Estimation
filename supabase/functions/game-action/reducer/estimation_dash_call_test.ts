import { reduceEstimation } from "./estimation.ts";
import { GameState, Player } from "./types.ts";

function player(id: string, seatIndex: number): Player {
  return {
    id,
    name: id,
    seatIndex,
    hand: [],
    takenTricks: [],
    declared: null,
    actual: 0,
    hasPassed: false,
    isDashCall: false,
    isRisk: false,
    totalScore: 0,
  };
}

function dashState(): GameState {
  return {
    players: [
      player("p0", 0),
      player("p1", 1),
      player("p2", 2),
      player("p3", 3),
    ],
    phase: "dashCall",
    roundNumber: 1,
    totalRounds: 18,
    dealerSeatIndex: 0,
    isDoubleRound: false,
    dashCallPassed: [],
    auctionTurnSeatIndex: 1,
    currentTrick: [],
    trickLeaderSeatIndex: 1,
    tricksPlayedThisRound: 0,
    currentPlayerSeatIndex: 1,
    lastRoundScoreDeltas: {},
    roundHistory: [],
    voidCheckPassed: [],
    voidRedealRejections: [],
    turnDurationSeconds: 60,
    cardTheme: "theme_1",
  };
}

function reduce(state: GameState, actorUid: string, wantsDashCall: boolean) {
  return reduceEstimation({
    ctx: {
      roomId: "room",
      gameType: "kotchina",
      hostId: "p0",
      actionSeq: 1,
      maxPlayers: 4,
      state,
    },
    actorUid,
    action: "submitDashCall",
    payload: { wantsDashCall },
  });
}

Deno.test("Dash Call advances the authoritative turn", () => {
  const result = reduce(dashState(), "p1", true);
  if (!result.ok || !result.nextPublicState) throw new Error(result.error);
  if (result.nextPublicState.currentPlayerSeatIndex !== 2) {
    throw new Error("Dash Call did not advance to the next seat");
  }
  if (!result.nextPublicState.players[1].isDashCall) {
    throw new Error("Dash Call choice was not persisted");
  }
});

Deno.test("all four Dash Call responders advance without freezing", () => {
  let state = dashState();
  const firstThree: Array<[string, number]> = [
    ["p1", 2],
    ["p2", 3],
    ["p3", 0],
  ];

  for (const [actor, expectedSeat] of firstThree) {
    const result = reduce(state, actor, false);
    if (!result.ok || !result.nextPublicState) {
      throw new Error(result.error);
    }
    state = result.nextPublicState;
    if (state.currentPlayerSeatIndex !== expectedSeat) {
      throw new Error(
        "expected seat " + expectedSeat +
          ", got " + state.currentPlayerSeatIndex,
      );
    }
  }

  const final = reduce(state, "p0", false);
  if (!final.ok || !final.nextPublicState) throw new Error(final.error);
  if (final.nextPublicState.phase !== "auction") {
    throw new Error("Dash Call did not advance to auction after all responses");
  }
  if (final.nextPublicState.dashCallPassed.length !== 4) {
    throw new Error("not every Dash Call response was committed");
  }
});

Deno.test("Dash Call preserves the Mini ten-round configuration", () => {
  const state = dashState();
  state.totalRounds = 10;
  const result = reduce(state, "p1", false);
  if (!result.ok || !result.nextPublicState) throw new Error(result.error);
  if (result.nextPublicState.totalRounds !== 10) {
    throw new Error("Mini mode changed away from ten rounds");
  }
});

Deno.test("out-of-turn Dash Call is rejected instead of committing a no-op", () => {
  const result = reduce(dashState(), "p2", false);
  if (result.ok || result.error !== "NOT_YOUR_TURN") {
    throw new Error(`expected NOT_YOUR_TURN, got ${JSON.stringify(result)}`);
  }
});
