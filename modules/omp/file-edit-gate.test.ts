import { describe, expect, test } from "bun:test";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import fileEditGate from "./extensions/file-edit-gate.ts";

type Verdict = { block: boolean; reason: string } | undefined;
type Handler = (event: { toolName: string; input: Record<string, unknown> }) => Promise<Verdict> | Verdict;

let handler: Handler;
fileEditGate({
  on(name: string, callback: Handler) {
    if (name === "tool_call") handler = callback;
  },
} as unknown as ExtensionAPI);

async function blocks(toolName: string, input: Record<string, unknown>): Promise<boolean> {
  const verdict = await handler({ toolName, input });
  return verdict?.block === true;
}

async function reasonOf(toolName: string, input: Record<string, unknown>): Promise<string | undefined> {
  return (await handler({ toolName, input }))?.reason;
}

const bash: [string, string, boolean][] = [
  ["heredoc rewrite", "python3 - <<'EOF'\np='src/lib.rs'\ns=open(p).read()\nopen(p,'w').write(s)\nEOF", true],
  ["one-liner", "python3 -c \"print(1)\"", true],
  ["leading space", "  python3 -c 'print(1)'", true],
  ["tab indent", "\tpython3 -c 'print(1)'", true],
  ["one-liner after cd", "cd crate && python3 -c \"print(1)\"", true],
  ["interpreter flags", "python3 -u -c 'print(1)'", true],
  ["attached code", "python3 -c'print(1)'", true],
  ["absolute path", "/usr/bin/python3 -c 'print(1)'", true],
  ["env wrapper", "env python3 -c 'print(1)'", true],
  ["command substitution", "echo $(python3 -c 'print(1)')", true],
  ["uv run", "uv run python -c \"print(1)\"", true],
  ["value option", "python3 -W ignore -c 'print(1)'", true],
  ["module invocation", "python3 -m pytest -q", false],
  ["module with own -c", "python3 -m pytest -c setup.cfg", false],
  ["script invocation", "python3 scripts/check.py", false],
  ["sed range read", "sed -n 50,60p maksut-macros/src/lib.rs", true],
  ["sed leading space", "  sed -n 1,5p src/lib.rs", true],
  ["sed absolute path", "/bin/sed -n 1,5p src/lib.rs", true],
  ["sed range read after chain", "true && sed -n '148,160p' maksut-macros/src/lib.rs", true],
  ["sed logical or", "false || sed -n '1,5p' src/lib.rs", true],
  ["sed range read in pipe", "cat src/lib.rs | sed -n '1,5p'", false],
  ["sed on cargo output", "cargo tree 2>&1 | sed -n '1,5p'", false],
  ["sed on stderr pipe", "cargo tree 2>&1 |& sed -n '1,5p'", false],
  ["sed substitution", "sed 's/a/b/' src/lib.rs", false],
  ["sed in place", "sed -i 's/a/b/' src/lib.rs", true],
  ["sed in place after quiet", "sed -n -i 's/a/b/p' src/lib.rs", true],
  ["sed combined in place", "sed -in 's/a/b/' src/lib.rs", true],
  ["quoted python text", "git log --grep 'python3 -c'", false],
  ["quoted sed text", "git log --grep 'sed -n'", false],
  ["quoted separator python", 'git log --grep "setup && python3 -c"', false],
  ["quoted separator sed", 'git commit -m "x; sed -n y"', false],
  ["bash rg", "rg open\\( src", true],
  ["piped grep", "cargo tree 2>&1 | grep maksut", false],
];

const evalCells: [string, string, boolean][] = [
  ["read and rewrite", "p='src/lib.rs'\ns=open(p).read()\nopen(p,'w').write(s)", true],
  ["append", "with open('log.txt', 'a') as f:\n    f.write('x')", true],
  ["read only", "print(open('src/lib.rs').read())", false],
  ["nested path component", "open(os.path.join(root, 'w'))", false],
  ["multiline write", "with open(\n    path,\n    mode=\"w\",\n) as f:\n    f.write(data)", true],
  ["pathlib write", "from pathlib import Path\nPath('src/lib.rs').write_text('x')", true],
  ["string replace", "s = s.replace('old', 'new')", false],
  ["pandas rename", "df.rename(columns={'a': 'b'})", false],
  ["writefile magic", "%%writefile src/lib.rs\nfn main() {}", true],
  ["shell magic sed", "!sed -i 's/a/b/' src/lib.rs", true],
  ["shell magic pip", "!pip install pandas", false],
  ["shell magic grep", "!rg install docs", false],
  ["shell magic rm", "!rm -rf build", true],
  ["shell magic redirect", "!echo hi > out.txt", true],
  ["shell magic quoted redirect", '!echo "a > b"', false],
  ["os system", "os.system('sed -i s/a/b/ src/lib.rs')", true],
  ["subprocess argv sed", "subprocess.run(['sed', '-i', 's/a/b/', 'src/lib.rs'])", true],
  ["subprocess string rm", 'subprocess.run("rm -rf build", shell=True)', true],
  ["subprocess argv read", "subprocess.run(['rg', 'install', 'docs'])", false],
  ["subprocess argv log search", "subprocess.run(['git', 'log', '-S', 'rm'])", false],
  ["computation", "print(sum(range(10)))", false],
];

describe("file edit gate", () => {
  test.each(bash)("bash: %s", async (_name, command, expected) => {
    expect(await blocks("bash", { command })).toBe(expected);
  });

  test.each(evalCells)("eval py: %s", async (_name, code, expected) => {
    expect(await blocks("eval", { language: "py", code })).toBe(expected);
  });

  test("eval js is left to the js runtime", async () => {
    expect(await blocks("eval", { language: "js", code: "await Bun.write('a', 'b')" })).toBe(false);
  });

  test("non-string inputs pass", async () => {
    expect(await blocks("bash", { command: 42 })).toBe(false);
    expect(await blocks("eval", { language: "py", code: null })).toBe(false);
  });

  test("sed refusal carries the exact read call", async () => {
    const reason = await reasonOf("bash", { command: "sed -n '343,345p' maksut-macros/src/lib.rs" });
    expect(reason).toContain('read {"path":"maksut-macros/src/lib.rs:343-345"}');
  });

  test("multi range sed carries every read call", async () => {
    const reason = await reasonOf("bash", { command: "sed -n '20,40p;225,240p' src/main.rs" });
    expect(reason).toContain('read {"path":"src/main.rs:20-40"}');
    expect(reason).toContain('read {"path":"src/main.rs:225-240"}');
  });

  test("dynamic path gets no fabricated call", async () => {
    const reason = await reasonOf("bash", { command: "sed -n '1,5p' \"$FILE\"" });
    expect(reason).not.toContain('read {"path"');
  });

  test("repeated refusal escalates despite interleaving", async () => {
    const command = "sed -n '7,9p' src/repeat-case.rs";
    const first = await reasonOf("bash", { command });
    await blocks("read", { path: "src/other.rs:1-3" });
    const second = await reasonOf("bash", { command });
    expect(first).not.toContain("Refused");
    expect(second).toContain("Refused 2 times");
    expect(second).toContain('read {"path":"src/repeat-case.rs:7-9"}');
  });

  test("quoting variants for the same target escalate", async () => {
    const first = await reasonOf("bash", { command: "sed -n '11,13p' src/ab-case.rs" });
    const second = await reasonOf("bash", { command: 'sed -n "11,13p" src/ab-case.rs' });
    expect(first).not.toContain("Refused");
    expect(second).toContain("Refused 2 times");
  });

  test("grep refusal carries the exact grep call", async () => {
    const reason = await reasonOf("bash", { command: 'grep -n "rejects_self" maksut-macros/src/expand_test.rs' });
    expect(reason).toContain('grep {"path":"maksut-macros/src/expand_test.rs","pattern":"rejects_self"}');
  });

  test("grep call survives trailing context flags", async () => {
    const reason = await reasonOf("bash", {
      command: 'grep -n "fn rejects_self" -A 6 maksut-macros/src/expand_test.rs',
    });
    expect(reason).toContain('grep {"path":"maksut-macros/src/expand_test.rs","pattern":"fn rejects_self"}');
    expect(reason).not.toContain('"path":"-A"');
  });

  test("grep repeats escalate across flag variants", async () => {
    const first = await reasonOf("bash", { command: 'grep -n "fn_of" src/grep-repeat.rs' });
    const second = await reasonOf("bash", { command: 'grep -i -n "fn_of" src/grep-repeat.rs' });
    expect(first).not.toContain("Refused");
    expect(second).toContain("Refused 2 times");
  });
});
