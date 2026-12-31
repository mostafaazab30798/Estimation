// Phase 1 W1.1 + Phase 2 Latency Optimization — Trusted game action authority.
// Cached Auth verification → loadAuthorityState → TS reducer → apply_game_action RPC
// → Immediate HTTP response + background HTTP REST Realtime Broadcast & bot runner.

import {
  createClient,
  type SupabaseClient,
} from "https://esm.sh/@supabase/supabase-js@2.49.1";
import {
  authorityContext,
  loadAuthorityState,
  reclaimActingHumanSeat,
} from "./authority_state.ts";
import { reduceGameAction } from "./reducer/index.ts";
import { runServerBotTurns } from "./bot_runner.ts";
import { sanitizePublicState } from "./reducer/sanitize.ts";

declare const EdgeRuntime:
  | { waitUntil(promise: Promise<unknown>): void }
  | undefined;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-action-id",
};

interface GameActionRequest {
  roomId: string;
  action: string;
  payload?: Record<string, unknown>;
  actionId?: string;
  expectedSeq?: number;
}

// Isolate-local short-lived auth cache (60s TTL, max 512 tokens) to avoid
// redundant GoTrue network round-trips across rapid in-match card plays.
const verifiedTokenCache = new Map<string, { uid: string; expiresAt: number }>();
const AUTH_CACHE_TTL_MS = 60_000;

// Isolate-local sliding-window rate limiter for ephemeral actions (reactions/earthquake).
const ephemeralBuckets = new Map<string, number[]>();
const EPHEMERAL_WINDOW_MS = 5_000;
const EPHEMERAL_MAX_PER_WINDOW = 5;

let cachedServiceClient: SupabaseClient | null = null;

function getServiceClient(supabaseUrl: string, serviceRoleKey: string): SupabaseClient {
  if (!cachedServiceClient) {
    cachedServiceClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
  }
  return cachedServiceClient;
}

async function resolveAuthenticatedUid(
  supabaseUrl: string,
  supabaseAnonKey: string,
  authHeader: string,
): Promise<string | null> {
  const token = authHeader.slice(7).trim();
  if (!token) return null;

  const now = Date.now();
  const cached = verifiedTokenCache.get(token);
  if (cached && cached.expiresAt > now) {
    return cached.uid;
  }

  const userClient = createClient(supabaseUrl, supabaseAnonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: authHeader } },
  });
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData.user) {
    verifiedTokenCache.delete(token);
    return null;
  }

  let jwtExpMs = now + AUTH_CACHE_TTL_MS;
  try {
    const parts = token.split(".");
    if (parts.length === 3) {
      const claims = JSON.parse(
        atob(parts[1].replace(/-/g, "+").replace(/_/g, "/")),
      ) as { exp?: number };
      if (typeof claims.exp === "number") {
        jwtExpMs = Math.min(jwtExpMs, claims.exp * 1000 - 2_000);
      }
    }
  } catch {
    // Ignore malformed base64 payload; GoTrue already validated the token.
  }

  if (jwtExpMs > now) {
    if (verifiedTokenCache.size >= 512) {
      const oldest = verifiedTokenCache.keys().next().value;
      if (oldest) verifiedTokenCache.delete(oldest);
    }
    verifiedTokenCache.set(token, { uid: userData.user.id, expiresAt: jwtExpMs });
  }

  return userData.user.id;
}

function checkEphemeralRateLimit(roomId: string, uid: string): boolean {
  const key = `${roomId}:${uid}`;
  const now = Date.now();
  const recent = (ephemeralBuckets.get(key) ?? []).filter(
    (ts) => now - ts < EPHEMERAL_WINDOW_MS,
  );
  if (recent.length >= EPHEMERAL_MAX_PER_WINDOW) {
    ephemeralBuckets.set(key, recent);
    return false;
  }
  recent.push(now);
  if (ephemeralBuckets.size >= 1024) {
    const firstKey = ephemeralBuckets.keys().next().value;
    if (firstKey && firstKey !== key) ephemeralBuckets.delete(firstKey);
  }
  ephemeralBuckets.set(key, recent);
  return true;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return json({ error: "METHOD_NOT_ALLOWED" }, 405);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

  if (!supabaseUrl || !supabaseAnonKey || !serviceRoleKey) {
    return json({ error: "SERVER_MISCONFIGURED" }, 500);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) {
    return json({ error: "NOT_AUTHENTICATED" }, 401);
  }

  let body: GameActionRequest;
  try {
    body = await req.json();
  } catch {
    return json({ error: "INVALID_JSON" }, 400);
  }

  const { roomId, action, payload = {}, actionId, expectedSeq } = body;
  if (!roomId || !action) {
    return json({ error: "MISSING_FIELDS" }, 400);
  }

  if (action.length > 64) {
    return json({ error: "ACTION_TOO_LONG" }, 400);
  }

  const payloadBytes = new TextEncoder().encode(JSON.stringify(payload));
  if (payloadBytes.length > 8192) {
    return json({ error: "PAYLOAD_TOO_LARGE" }, 413);
  }

  const serviceClient = getServiceClient(supabaseUrl, serviceRoleKey);

  // Run Auth verification and authority state load concurrently.
  const [uid, authority] = await Promise.all([
    resolveAuthenticatedUid(supabaseUrl, supabaseAnonKey, authHeader),
    loadAuthorityState(serviceClient, roomId),
  ]);

  if (!uid) {
    return json({ error: "NOT_AUTHENTICATED" }, 401);
  }
  if (!authority) {
    return json({ error: "ROOM_NOT_FOUND" }, 404);
  }

  const playersList = Array.isArray(authority.state.players)
    ? (authority.state.players as Array<Record<string, unknown>>)
    : [];
  const inLoadedRoster = authority.hostId === uid ||
    playersList.some((p) => String(p?.id ?? "") === uid);

  // Ephemeral actions don't go through apply_game_action, so verify membership explicitly.
  if (!inLoadedRoster) {
    const { data: isMember, error: memberError } = await serviceClient.rpc(
      "is_room_member_for_uid",
      { p_room_id: roomId, p_user_id: uid },
    );
    if (memberError || !isMember) {
      return json({ error: "NOT_ROOM_MEMBER" }, 403);
    }
  }

  // Humans cannot submit moves for bot seats.
  const clientPayload = { ...payload };
  delete clientPayload.playerId;

  reclaimActingHumanSeat(authority, uid);

  let reduceResult;
  try {
    reduceResult = reduceGameAction({
      ctx: authorityContext(authority),
      actorUid: uid,
      action,
      payload: clientPayload,
    });
  } catch (error) {
    console.error("[game-action] reducer threw:", error);
    return json(
      { error: "REDUCER_THROW", detail: String(error) },
      422,
    );
  }

  if (!reduceResult.ok) {
    return json({ error: reduceResult.error ?? "REDUCE_FAILED" }, 422);
  }

  // Ephemeral-only actions (reactions, earthquakes, sync requests) — rate-limited & stateless broadcast.
  if (reduceResult.ephemeral && !reduceResult.nextPublicState) {
    const ephemeral = reduceResult.ephemeral;
    if (
      ephemeral.type === "sendReaction" ||
      ephemeral.type === "triggerEarthquake"
    ) {
      if (!checkEphemeralRateLimit(roomId, uid)) {
        return json({ error: "RATE_LIMIT_EXCEEDED" }, 429);
      }
      const event = ephemeral.type === "sendReaction" ? "reaction" : "earthquake";
      runInBackground(
        broadcastToRoomHttp(supabaseUrl, serviceRoleKey, roomId, event, ephemeral),
      );
    }
    return json({
      status: "ephemeral",
      seq: authority.actionSeq,
      ephemeral,
    });
  }

  if (!reduceResult.nextPublicState) {
    return json({ error: "NO_STATE" }, 500);
  }

  const resolvedActionId = actionId ?? crypto.randomUUID();
  const isCommutativeAction = action === "confirmNoVoid" ||
    action === "unready" ||
    action === "approveRedeal" ||
    action === "rejectRedeal" ||
    action === "processBots";

  const { data: commit, error: commitError } = await serviceClient.rpc(
    "apply_game_action",
    {
      p_room_id: roomId,
      p_actor_uid: uid,
      p_action: action,
      p_payload: clientPayload,
      p_action_id: resolvedActionId,
      p_expected_seq: isCommutativeAction
        ? authority.actionSeq
        : (expectedSeq ?? authority.actionSeq),
      p_next_public_state: reduceResult.nextPublicState,
      p_hand_updates: reduceResult.handUpdates ?? {},
    },
  );

  if (commitError) {
    const code = mapRpcError(commitError.message);
    return json(
      { error: code, detail: commitError.message },
      mapRpcStatus(code),
    );
  }

  const commitRow = commit as Record<string, unknown>;
  const committedSeq = Number(commitRow.seq ?? authority.actionSeq + 1);
  const rawPublicState = (commitRow.publicState ?? reduceResult.nextPublicState) as Record<
    string,
    unknown
  >;
  const sanitizedForClients = {
    ...sanitizePublicState(rawPublicState),
    actionSeq: committedSeq,
  };
  const privateHand = Array.isArray(commitRow.privateHand)
    ? commitRow.privateHand
    : (reduceResult.handUpdates?.[uid] ?? []);

  const nextUnmaskedState = reduceResult.nextPublicState as unknown as Record<
    string,
    unknown
  >;

  const backgroundWork = (async () => {
    await broadcastToRoomHttp(
      supabaseUrl,
      serviceRoleKey,
      roomId,
      "state",
      sanitizedForClients,
    );
    await runServerBotTurns(
      serviceClient,
      {
        roomId,
        gameType: authority.gameType,
        hostId: authority.hostId,
        actionSeq: committedSeq,
        maxPlayers: authority.maxPlayers,
        state: nextUnmaskedState,
      },
      (rid, stateWithSeq) =>
        broadcastToRoomHttp(supabaseUrl, serviceRoleKey, rid, "state", stateWithSeq),
    );
  })();

  if (typeof EdgeRuntime !== "undefined" && EdgeRuntime?.waitUntil) {
    EdgeRuntime.waitUntil(backgroundWork);
  } else {
    await backgroundWork;
  }

  return json({
    status: "applied",
    ...commitRow,
    seq: committedSeq,
    publicState: sanitizedForClients,
    privateHand,
    serverEpochMs: Date.now(),
    ephemeral: reduceResult.ephemeral ?? null,
  });
});

function runInBackground(task: Promise<unknown>): void {
  if (typeof EdgeRuntime !== "undefined" && EdgeRuntime?.waitUntil) {
    EdgeRuntime.waitUntil(task);
  } else {
    task.catch((err) => console.error("[game-action] background task error:", err));
  }
}

function mapRpcError(message: string): string {
  if (message.includes("SEQ_MISMATCH")) return "SEQ_MISMATCH";
  if (message.includes("NOT_YOUR_TURN")) return "NOT_YOUR_TURN";
  if (message.includes("WRONG_PHASE")) return "WRONG_PHASE";
  if (message.includes("HOST_ONLY")) return "HOST_ONLY";
  if (message.includes("RATE_LIMIT")) return "RATE_LIMIT_EXCEEDED";
  if (message.includes("NOT_ROOM_MEMBER")) return "NOT_ROOM_MEMBER";
  if (message.includes("UNKNOWN_ACTION")) return "UNKNOWN_ACTION";
  if (message.includes("ACTOR_NOT_IN_GAME")) return "ACTOR_NOT_IN_GAME";
  if (message.includes("TURN_NOT_EXPIRED")) return "TURN_NOT_EXPIRED";
  return "COMMIT_FAILED";
}

function mapRpcStatus(code: string): number {
  switch (code) {
    case "SEQ_MISMATCH":
    case "NOT_YOUR_TURN":
    case "WRONG_PHASE":
    case "HOST_ONLY":
    case "ACTOR_NOT_IN_GAME":
    case "TURN_NOT_EXPIRED":
      return 409;
    case "RATE_LIMIT_EXCEEDED":
      return 429;
    default:
      return 500;
  }
}

/** Stateless HTTP REST Broadcast to Supabase Realtime (~15ms, zero WS handshake). */
async function broadcastToRoomHttp(
  supabaseUrl: string,
  serviceRoleKey: string,
  roomId: string,
  event: string,
  payload: Record<string, unknown>,
): Promise<void> {
  try {
    const res = await fetch(`${supabaseUrl}/realtime/v1/api/broadcast`, {
      method: "POST",
      headers: {
        apikey: serviceRoleKey,
        Authorization: `Bearer ${serviceRoleKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messages: [
          {
            topic: `room_${roomId}`,
            event,
            payload,
          },
        ],
      }),
    });
    if (!res.ok) {
      console.warn(
        `[game-action] REST broadcast non-200 (${res.status}) for room_${roomId}`,
      );
    }
  } catch (error) {
    console.warn("[game-action] REST broadcast failed:", error);
  }
}

function json(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}
