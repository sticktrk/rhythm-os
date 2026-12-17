import { Agent, getAgentByName } from "agents";
import { DurableObject } from "cloudflare:workers";
import { z } from "zod";
import { previewDuration, scenePreview, temporaryOperation } from "./structured_reply.ts";
import { id, type Step } from "./planner.ts";
import type { Env } from "./index.ts";

export const week = 7 * 86400_000;
const reviewLife = 5 * 60_000;
const outcomes = z.enum([
  "acknowledged",
  "observed",
  "verified",
  "awaiting_owner",
  "uncertain",
  "rejected",
  "walk_started",
  "partial",
  "queued",
]);
export type Outcome = z.infer<typeof outcomes>;
export type Progress = Step & {
  status: "review" | "claimed" | "cancelled" | Outcome;
  nonce?: string;
  receipt?: string;
  digest?: string;
};
export interface Plan {
  id: string;
  expires: number;
  steps: Progress[];
}
type LastResult = "photo_advice" | "advice" | "review";
interface Snapshot {
  history?: Plan[];
  lastResult?: LastResult;
  session: string;
  revision: number;
  touched: number;
  plan: Plan | null;
  turns: { id: string; at: number }[];
  active: string | null;
}
type Data = {
  history?: Plan[];
  lastResult?: LastResult;
  session?: string;
  revision?: number;
  plan?: Plan | null;
  reason?: string;
  cleared?: boolean;
  claim?: string;
  claims?: string[];
};
type Result = { code: number; data: Data };
const result = (code: number, data: Data = {}): Result => ({ code, data });
const opaque = z.string().regex(/^[a-zA-Z0-9_-]{1,120}$/);

// Earlier phones accept a strict palette and build the draft's ID as
// "chat-<plan UUID>". A UUIDv8 carries d + five hex digits of seconds while
// retaining 98 random bits. This is only a timer hint. Session, digest and
// one-time claim checks still use the entire ID and apply to every room.
function phonePlan(steps: Step[], olderVoiceClient: boolean) {
  const id = crypto.randomUUID();
  if (!olderVoiceClient || !steps.some(s => s.operation === scenePreview))
    return { id, steps };
  const seconds = steps[0].arguments.duration_seconds;
  if (typeof seconds !== "number" || !Number.isInteger(seconds) ||
      seconds < previewDuration.minimum || seconds > previewDuration.maximum ||
      steps.some(s => s.operation !== scenePreview || s.arguments.duration_seconds !== seconds))
    throw new Error("Inconsistent voice scene duration");
  return {
    id: "d" + seconds.toString(16).padStart(5, "0") + id.slice(6, 14) + "8" + id.slice(15),
    steps: steps.map(({ arguments: { duration_seconds, ...palette }, ...step }) =>
      ({ ...step, arguments: palette })),
  };
}

export class LightingConversation extends Agent<Env, Snapshot | null> {
  initialState = null;
  private snapshot(s: Snapshot) {
    const visible = (p: Plan) => ({
      ...p,
      steps: p.steps.map(({ nonce, ...rest }) => rest),
    });
    return {
      session: s.session,
      revision: s.revision,
      lastResult: s.lastResult,
      history: (s.history ?? []).map(visible),
      plan: s.plan && visible(s.plan),
    };
  }
  private commit(s: Snapshot) {
    this.setState({ ...s, touched: Date.now(), revision: s.revision + 1 });
    return result(200, this.snapshot(this.state!));
  }
  async open(): Promise<Result> {
    if (!this.state || this.state.touched + week <= Date.now()) {
      await this.schedule(week / 1000, "expire", undefined, { idempotent: true });
      if (!this.state || this.state.touched + week <= Date.now())
        this.setState({
          session: crypto.randomUUID(),
          touched: Date.now(),
          revision: 0,
          plan: null,
          active: null,
          turns: [],
        });
    }
    return result(200, this.snapshot(this.state!));
  }
  erase() {
    // Inline destruction can abort the RPC before its acknowledgement reaches the Worker.
    // Erase the snapshot now. The existing expiry alarm reclaims the empty object.
    this.setState(null);
  }
  async expire() {
    const remaining = (this.state?.touched ?? 0) + week - Date.now();
    if (remaining <= 0) await this.destroy();
    else
      await this.schedule(Math.max(1, Math.ceil(remaining / 1000)), "expire");
  }
  async control(
    session: string,
    action: string,
    body: Record<string, unknown>,
  ): Promise<Result> {
    const current = this.state;
    if (
      !current ||
      current.session !== session ||
      current.touched + week <= Date.now()
    )
      return result(410);
    const s = structuredClone(current);
    if (action === "status") return result(200, this.snapshot(s));
    if (action === "clear") {
      this.erase();
      return result(200, { cleared: true });
    }
    if (action === "begin") {
      if (!id.safeParse(body.turn).success) return result(400);
      if (s.turns.some((t) => t.id === body.turn))
        return result(409, {
          ...this.snapshot(s),
          reason: "turn_already_received",
        });
      const now = Date.now();
      if (s.active && s.touched + 60_000 > now)
        return result(409, { reason: "turn_in_progress" });
      if (
        s.plan &&
        s.plan.expires > now &&
        s.plan.steps.some((step) => step.status === "review")
      )
        return result(409, { reason: "review_pending" });
      s.turns = s.turns.filter((t) => t.at + week > now);
      if (s.turns.length >= 480) return result(429);
      s.active = body.turn as string;
      s.turns.push({ id: s.active, at: now });
      return this.commit(s);
    }
    if (action === "abort") {
      if (s.active === body.turn) {
        s.active = null;
        return this.commit(s);
      }
      return result(409);
    }
    const plan =
      action === "receipt"
        ? [s.plan, ...(s.history ?? [])].find((p) => p?.id === body.plan)
        : s.plan;
    if (!plan || plan.id !== body.plan)
      return result(409, { reason: "plan_changed" });
    if (action === "cancel") {
      for (const step of plan.steps)
        if (step.status === "review") step.status = "cancelled";
      return this.commit(s);
    }
    // A voice adjustment can cover more rooms than fit in Siri's deadline
    // with three cloud round trips per room. Stage the entire batch in this
    // clone and commit once, using the same digest and nonce rules per room.
    if (body.batch !== undefined) {
      const batch = z.array(z.record(z.string(), z.unknown())).length(plan.steps.length)
        .safeParse(body.batch);
      if (!batch.success || !plan.steps.length ||
          !plan.steps.every((step) => temporaryOperation(step.operation)))
        return result(400);
      let changed = false;
      for (const [i, entry] of batch.data.entries()) {
        const outcome = this.advance(plan.steps[i], plan.expires, action, entry);
        if (outcome === "unchanged") continue;
        if (outcome) return outcome;
        changed = true;
      }
      if (!changed) return result(200, this.snapshot(current));
      const applied = this.commit(s);
      if (action === "claim")
        applied.data.claims = plan.steps.map((step) => step.nonce!);
      return applied;
    }
    const i = body.index;
    if (
      typeof i !== "number" ||
      !Number.isInteger(i) ||
      i < 0 ||
      i >= plan.steps.length
    )
      return result(400);
    const step = plan.steps[i];
    const failure = this.advance(step, plan.expires, action, body);
    if (failure === "unchanged") return result(200, this.snapshot(current));
    if (failure) return action === "claim"
      ? result(409, this.snapshot(current)) : failure;
    const applied = this.commit(s);
    if (action === "claim") applied.data.claim = step.nonce;
    return applied;
  }
  private advance(
    step: Progress, expires: number, action: string, body: Record<string, unknown>,
  ): Result | "unchanged" | undefined {
    if (action === "prepare") {
      if (
        step.status !== "review" ||
        expires <= Date.now() ||
        typeof body.digest !== "string" ||
        !/^[a-f0-9]{64}$/.test(body.digest)
      )
        return result(409);
      if (step.digest && step.digest !== body.digest)
        return result(409, { reason: "review_changed" });
      step.digest = body.digest;
      return;
    }
    if (action === "claim") {
      if (
        !step.digest ||
        step.digest !== body.digest ||
        expires <= Date.now() ||
        step.status !== "review"
      )
        return result(409);
      step.status = "claimed";
      step.nonce = crypto.randomUUID();
      return;
    }
    if (action === "receipt") {
      const parsed = outcomes.safeParse(body.outcome);
      if (!parsed.success) return result(409);
      if (body.claim === undefined) {
        // A phone can read the hub owner's decision after the original claim.
        if (typeof step.receipt !== "string" || body.receipt !== step.receipt)
          return result(409);
        const allowed =
          step.operation === "plan_home_scene_edit"
            ? ["verified", "rejected", "queued", "partial"]
            : step.operation.startsWith("plan_")
              ? ["verified", "rejected"]
              : [];
        if (!allowed.includes(parsed.data)) return result(409);
        if (step.status === parsed.data) return "unchanged";
        if (step.status !== "awaiting_owner") return result(409);
        step.status = parsed.data;
        return;
      }
      if (typeof body.claim !== "string" || step.nonce !== body.claim)
        return result(409);
      if (step.status !== "claimed") return "unchanged";
      if (body.receipt !== undefined && !opaque.safeParse(body.receipt).success)
        return result(400);
      step.status = parsed.data;
      if (typeof body.receipt === "string") step.receipt = body.receipt;
      return;
    }
    return result(404);
  }
  finish(session: string, turn: string, steps: Step[], photo: boolean, olderVoiceClient = false): Result {
    const current = this.state;
    if (!current || session !== current.session || current.active !== turn)
      return result(409);
    const s = structuredClone(current);
    s.active = null;
    s.lastResult = steps.length ? "review" : photo ? "photo_advice" : "advice";
    if (steps.length) {
      const retained = [
        ...(s.history ?? []),
        ...(s.plan ? [s.plan] : []),
      ].filter((p) => p.expires + week > Date.now());
      // Late receipts and active walks stay addressable after a different request.
      if (retained.length > 24) {
        const disposable = retained.findIndex((p) =>
          p.steps.every(
            (st) =>
              ![
                "claimed",
                "awaiting_owner",
                "uncertain",
                "walk_started",
              ].includes(st.status),
          ),
        );
        if (disposable < 0) {
          this.commit(s);
          return result(409, { reason: "review_previous_outcomes" });
        }
        retained.splice(disposable, 1);
      }
      s.history = retained;
      const plan = phonePlan(steps, olderVoiceClient);
      s.plan = {
        id: plan.id,
        expires: Date.now() + reviewLife,
        steps: plan.steps.map((step) => ({ ...step, status: "review" })),
      };
    }
    return this.commit(s);
  }
}

// Account deletion can durably enqueue erasure independently of individual phones.
export class ConversationIndex extends DurableObject<Env> {
  async register(name: string) {
    if (await this.ctx.storage.get("forget")) return false;
    const db = this.ctx.storage.sql;
    db.exec(
      "CREATE TABLE IF NOT EXISTS threads(name TEXT PRIMARY KEY, touched INTEGER NOT NULL)",
    );
    db.exec("DELETE FROM threads WHERE name NOT LIKE 'v3:%' AND touched < ?", Date.now() - week);
    db.exec("INSERT OR REPLACE INTO threads VALUES (?,?)", name, Date.now());
    if (!name.startsWith("v3:") && (await this.ctx.storage.getAlarm()) === null)
      await this.ctx.storage.setAlarm(Date.now() + week);
    return true;
  }
  async forget() {
    await this.ctx.storage.put("forget", Date.now() + week);
    await this.ctx.storage.setAlarm(Date.now() + 1);
  }
  async alarm() {
    const db = this.ctx.storage.sql;
    const purgeUntil = await this.ctx.storage.get<number>("forget");
    if (!purgeUntil) {
      db.exec(
        "CREATE TABLE IF NOT EXISTS threads(name TEXT PRIMARY KEY, touched INTEGER NOT NULL)",
      );
      db.exec("DELETE FROM threads WHERE name NOT LIKE 'v3:%' AND touched < ?", Date.now() - week);
      if (db.exec("SELECT name FROM threads WHERE name NOT LIKE 'v3:%' LIMIT 1").toArray().length)
        await this.ctx.storage.setAlarm(Date.now() + week);
      else if (!db.exec("SELECT name FROM threads LIMIT 1").toArray().length)
        await this.ctx.storage.deleteAll();
      return;
    }
    db.exec(
      "CREATE TABLE IF NOT EXISTS threads(name TEXT PRIMARY KEY, touched INTEGER NOT NULL)",
    );
    for (const { name } of db
      .exec<{ name: string }>("SELECT name FROM threads")
      .toArray()) {
      if (name.startsWith("v3:")) {
        if (this.env.REMOTE_CONVERSATIONS) {
          const agent = await getAgentByName(this.env.REMOTE_CONVERSATIONS, name.slice(3));
          await agent.eraseAccount();
        }
      } else {
        await this.env.CONVERSATIONS.getByName(name).erase();
      }
      db.exec("DELETE FROM threads WHERE name=?", name);
    }
    // Keep the account closed while deletion and any in-flight requests settle.
    if (purgeUntil > Date.now()) await this.ctx.storage.setAlarm(purgeUntil);
    else await this.ctx.storage.deleteAll();
  }
}
