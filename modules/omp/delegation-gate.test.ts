import { describe, expect, test } from "bun:test";
import { DelegationGate } from "./extensions/delegation-policy";

function branch(status: string, id = "todo-1") {
  return [{
    id,
    type: "message",
    message: {
      role: "toolResult",
      toolName: "todo",
      details: { op: "init", phases: [{ name: "Work", tasks: [{ content: "Implement independent component", status }] }] },
    },
  }];
}

describe("delegation stop gate", () => {
  test("reassesses actionable work at session stop", () => {
    const gate = new DelegationGate();
    expect(gate.shouldReconsider(branch("pending"))).toBe(true);
  });

  test("does not nag indefinitely for unchanged work", () => {
    const gate = new DelegationGate();
    expect(gate.shouldReconsider(branch("pending"))).toBe(true);
    expect(gate.shouldReconsider(branch("pending"))).toBe(false);
    expect(gate.shouldReconsider(branch("pending", "todo-2"))).toBe(true);
  });

  test("rechecks the same todo after a synchronous subagent finishes", () => {
    const gate = new DelegationGate();
    const entries = branch("pending");
    expect(gate.shouldReconsider(entries)).toBe(true);
    expect(gate.shouldReconsider(entries)).toBe(false);
    expect(gate.shouldReconsider([...entries, {
      id: "task-result-1",
      type: "message",
      message: { role: "toolResult", toolName: "task", isError: false },
    }])).toBe(true);
  });

  test("rechecks after an async subagent settles without changing todo", () => {
    const gate = new DelegationGate();
    const entries = branch("pending");
    expect(gate.shouldReconsider(entries, ["job-1"])).toBe(true);
    expect(gate.shouldReconsider(entries, ["job-1"])).toBe(false);
    expect(gate.shouldReconsider(entries, ["job-1", "job-2"])).toBe(true);
    expect(gate.shouldReconsider(entries, ["job-2"])).toBe(false);
  });

  test("does not gate completed or blocked work", () => {
    const gate = new DelegationGate();
    expect(gate.shouldReconsider(branch("completed"))).toBe(false);
    expect(gate.shouldReconsider(branch("blocked"))).toBe(false);
  });

  test("ignores read-only todo views and failed updates", () => {
    const entries = [
      ...branch("pending"),
      { ...branch("completed", "todo-2")[0], message: { ...branch("completed", "todo-2")[0].message, details: { op: "view", phases: [{ name: "Work", tasks: [{ content: "Implement independent component", status: "completed" }] }] } } },
      { ...branch("completed", "todo-3")[0], message: { ...branch("completed", "todo-3")[0].message, isError: true } },
    ];
    expect(new DelegationGate().shouldReconsider(entries)).toBe(true);
  });

  test("no todo means no delegation demand", () => {
    expect(new DelegationGate().shouldReconsider([])).toBe(false);
  });
});
