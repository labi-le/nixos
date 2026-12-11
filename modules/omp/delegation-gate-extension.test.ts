import { expect, test } from "bun:test";
import registerGate from "./extensions/delegation-gate";

function context(kind = "main", recent: { id: string; type: string }[] = []) {
  return {
    agent: { kind },
    getAsyncJobSnapshot: () => ({ running: [{ id: "agent-1" }], recent }),
    sessionManager: { getBranch: () => [{
      id: "todo-1",
      type: "message",
      message: { role: "toolResult", toolName: "todo", details: {
        op: "init", phases: [{ name: "Work", tasks: [{ content: "Implement component", status: "pending" }] }],
      } },
    }] },
  };
}

function setup() {
  let onStop: ((event: unknown, context: unknown) => unknown) | undefined;
  registerGate({
    on: (_event: string, callback: typeof onStop) => { onStop = callback; },
  } as never);
  return onStop!;
}

test("blocks main session stop while todo remains actionable", () => {
  const onStop = setup();
  expect(onStop({}, context())).toMatchObject({ decision: "block" });
});

test("ignores subagent session stops", () => {
  const onStop = setup();
  expect(onStop({}, context("task"))).toBeUndefined();
});

test("rechecks only after task or eval jobs settle", () => {
  const onStop = setup();
  expect(onStop({}, context())).toMatchObject({ decision: "block" });
  expect(onStop({}, context())).toBeUndefined();
  expect(onStop({}, context("main", [{ id: "job-1", type: "command" }]))).toBeUndefined();
  expect(onStop({}, context("main", [{ id: "job-1", type: "task" }]))).toMatchObject({ decision: "block" });
});
