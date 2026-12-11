import { DelegationGate } from "./delegation-policy";

import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  const gate = new DelegationGate();

  pi.on("session_stop", (_event, ctx) => {
    if (ctx.agent.kind !== "main") return;
    const settled = ctx.getAsyncJobSnapshot()?.recent.filter(job => job.type === "task" || job.type === "eval").map(job => job.id) ?? [];
    if (!gate.shouldReconsider(ctx.sessionManager.getBranch(), settled)) return;

    return {
      decision: "block",
      reason: "Todo still has actionable work. Handle quick remaining work directly; delegate a concrete independent task only if that saves net effort. Respect blocked tasks. Update todo as work progresses, and do not finish with actionable work outstanding.",
    };
  });
}
