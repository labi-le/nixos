import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

const OPEN_WRITE =
  /\b(?:open|io\.open|codecs\.open)\s*\((?:(?:[^()]|\([^()]*\))*),\s*(?:mode\s*=\s*)?["'](?:[rbt]*[wax][rbt+]*|[rbt]*\+[rbt]*)["']/;
const OS_OPEN_WRITE = /\bos\.open\s*\([^\n]*O_(?:WRONLY|RDWR|CREAT|TRUNC|APPEND)/;
const PATHLIB_WRITE = /\.(?:write_text|write_bytes|unlink|symlink_to|hardlink_to|mkdir|rmdir|touch)\s*\(/;
const OS_MUTATION =
  /\bos\.(?:write|replace|rename|remove|unlink|makedirs|mkdir|rmdir|chmod|chown|lchown|symlink|link|truncate|system|popen)\s*\(/;
const SHUTIL_MUTATION = /\bshutil\.(?:copy\w*|move|copytree|rmtree)\s*\(/;
const FILEINPUT_INPLACE = /\bfileinput\.(?:input|FileInput)\s*\([^\n]*inplace\s*=\s*(?:True|1)/;
const SUBPROCESS_WRITE =
  /\bsubprocess\.(?:run|call|check_call|check_output|Popen)\s*\(\s*(?:\[\s*["'](?:sudo["']\s*,\s*["'])?(?:sed|perl|tee|cp|mv|rm|install|truncate|dd)["']|["']\s*(?:(?:sudo\s+)?(?:cp|mv|rm|install|truncate|dd)\b|[^"'\n]*(?:sed\b[^"'\n]*-i\b|perl\b[^"'\n]*-[A-Za-z]*i\b|tee\b|>\s*[^\s=])))/;
const WRITEFILE_MAGIC = /^\s*%%writefile\b/m;

const PYTHON_WRITES: Array<[RegExp, string]> = [
  [OPEN_WRITE, "open() with a writing mode"],
  [OS_OPEN_WRITE, "os.open() with a writing flag"],
  [PATHLIB_WRITE, "a pathlib mutation"],
  [OS_MUTATION, "an os mutation"],
  [SHUTIL_MUTATION, "a shutil mutation"],
  [FILEINPUT_INPLACE, "fileinput inplace"],
  [SUBPROCESS_WRITE, "a shell write through subprocess"],
  [WRITEFILE_MAGIC, "the %%writefile magic"],
];

const PYTHON = /^(?:python[0-9.]*|pypy[0-9.]*)$/;
const SED = /^sed$/;
const GREP: Record<string, true> = { grep: true, rg: true, ripgrep: true, ag: true, ack: true };
const WRAPPERS: Record<string, true> = { sudo: true, env: true, command: true, time: true, nohup: true, stdbuf: true };
const VALUE_OPTIONS: Record<string, true> = { W: true, X: true, Q: true };
const MUTATORS: Record<string, true> = {
  cp: true,
  mv: true,
  rm: true,
  install: true,
  truncate: true,
  dd: true,
  tee: true,
};
const SEPARATORS: Record<string, true> = {
  ";": true,
  "|": true,
  "&": true,
  "(": true,
  ")": true,
  "\n": true,
  "`": true,
};

const PYTHON_EDIT =
  "Python may compute, but file changes go through the write tool (whole file) or edit (targeted change): this cell would change a file via ";
const INLINE_PYTHON_EDIT =
  'Inline Python through bash sits outside the edit gate. Use eval with language "py" for computation, and read, edit or write for file work.';
const SED_READ_HINT =
  "`sed -n` is a file read. Use the read tool: it handles line ranges, folders and binary files.";
const SED_WRITE_HINT =
  "`sed` edits files in place here. Use the edit tool for a targeted change or write for a whole file.";
const SED_READ_CALL =
  /(?:^|[;&|\n])\s*(?:sudo\s+)?sed\s+(?:-[A-Za-z]*n|--quiet|--silent)\s+(?:"([^"\n]+)"|'([^'\n]+)'|(\d[\d,; p]*))\s+([^\s'"`;&|<>$]+)/;
const GREP_CALL =
  /(?:^|[;&|\n])\s*(?:sudo\s+)?(?:grep|rg|ripgrep|ag|ack)\s+(?:(?:-[A-Za-z-]+\d*(?:\s+\d+)?|--[a-z-]+(?:=\S+)?)\s+)*(?:"([^"\n]+)"|'([^'\n]+)')\s+(?:(?:-[A-Za-z-]+\d*(?:\s+\d+)?|--[a-z-]+(?:=\S+)?)\s+)*([^\s'"`;&|<>$-][^\s'"`;&|<>$]*)/;

const GREP_HINT =
  "`grep` in bash is blocked; use the grep tool instead, it respects .gitignore and returns structured matches.";

const refusals = new Map<string, number>();

function grepReplacement(command: string): string {
  const match = GREP_CALL.exec(command);
  if (!match) return "";
  const pattern = match[1] ?? match[2] ?? "";
  return ` Call grep {"path":${JSON.stringify(match[3])},"pattern":${JSON.stringify(pattern)}} instead of repeating this command.`;
}

function sedReadReplacement(command: string): string {
  const match = SED_READ_CALL.exec(command);
  if (!match) return "";
  const script = (match[1] ?? match[2] ?? match[3] ?? "").trim();
  if (!/^(?:\d+(?:,\d+)?p;?)+$/.test(script)) return "";
  const ranges = [...script.matchAll(/(\d+)(?:,(\d+))?p/g)].map(([, from, to]) => (to ? `${from}-${to}` : from));
  if (ranges.length === 0) return "";
  const calls = ranges
    .slice(0, 3)
    .map((range) => `read {"path":"${match[4]}:${range}"}`)
    .join(", ");
  return ` Call ${calls} instead of repeating this command.`;
}

function unquoted(command: string): string {
  let out = "";
  let quote = "";
  for (let i = 0; i < command.length; i++) {
    const ch = command[i];
    if (quote) {
      if (ch === "\\" && quote === '"') {
        out += "  ";
        i++;
        continue;
      }
      if (ch === quote) quote = "";
      out += " ";
      continue;
    }
    if (ch === "\\") {
      out += " ";
      i++;
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
      out += " ";
      continue;
    }
    out += ch;
  }
  return out;
}

type Segment = { tokens: string[]; piped: boolean };

function segments(probe: string): Segment[] {
  const out: Segment[] = [];
  let tokens: string[] = [];
  let token = "";
  let piped = false;
  let nextPiped = false;
  const endToken = () => {
    if (token) {
      tokens.push(token);
      token = "";
    }
  };
  const endSegment = () => {
    endToken();
    if (tokens.length) out.push({ tokens, piped });
    tokens = [];
    piped = nextPiped;
    nextPiped = false;
  };
  for (let i = 0; i < probe.length; i++) {
    const ch = probe[i];
    if (ch === "|") {
      const next = probe[i + 1];
      if (next === "|") {
        i++;
      } else {
        nextPiped = true;
        if (next === "&") i++;
      }
      endSegment();
      continue;
    }
    if (SEPARATORS[ch] === true) {
      endSegment();
      continue;
    }
    if (ch === " " || ch === "\t" || ch === "\r") endToken();
    else token += ch;
  }
  endSegment();
  return out;
}

function commandIndex(tokens: string[]): number {
  let i = 0;
  while (i < tokens.length) {
    const token = tokens[i];
    if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(token)) {
      i++;
      continue;
    }
    if (token === "uv" && tokens[i + 1] === "run") {
      i += 2;
      while (tokens[i]?.startsWith("-")) i++;
      continue;
    }
    if (WRAPPERS[token] === true) {
      i++;
      while (tokens[i]?.startsWith("-")) i++;
      continue;
    }
    break;
  }
  return i;
}

function commandName(token: string | undefined): string {
  return (token ?? "").replace(/^.*\//, "");
}

function pythonInline(tokens: string[], at: number): boolean {
  for (let i = at + 1; i < tokens.length; i++) {
    const arg = tokens[i];
    if (arg.startsWith("<<")) return true;
    if (arg === "-") return true;
    if (arg === "--") return false;
    if (!arg.startsWith("-")) return false;
    if (arg.startsWith("--")) continue;
    const short = arg.slice(1);
    const code = short.indexOf("c");
    const module = short.indexOf("m");
    if (module >= 0 && (code < 0 || module < code)) return false;
    if (code >= 0) return true;
    if (VALUE_OPTIONS[short] === true) i++;
  }
  return false;
}

function sedAction(tokens: string[], at: number): "write" | "read" | null {
  let quiet = false;
  for (let i = at + 1; i < tokens.length; i++) {
    const arg = tokens[i];
    if (arg === "--in-place" || arg.startsWith("--in-place=")) return "write";
    if (arg === "--quiet" || arg === "--silent") quiet = true;
    else if (arg.startsWith("--")) continue;
    else if (arg.startsWith("-") && arg.length > 1) {
      const short = arg.slice(1);
      if (short.includes("i")) return "write";
      if (short.includes("n")) quiet = true;
    }
  }
  return quiet ? "read" : null;
}

function shellMutation(command: string): string | null {
  const probe = unquoted(command);
  for (const { tokens } of segments(probe)) {
    const at = commandIndex(tokens);
    const name = commandName(tokens[at]);
    if (MUTATORS[name] === true) return `a shell mutation (\`${name}\`)`;
    if (SED.test(name) && sedAction(tokens, at) === "write") return "an in-place sed edit";
  }
  if (/(?:^|\s)\d?>(?!&)/.test(probe) && />(?!&)\s*(?!\/dev\/null\b)\S/.test(probe)) return "a shell redirect";
  return null;
}

export function pythonWrite(code: string): string | null {
  for (const [pattern, what] of PYTHON_WRITES) if (pattern.test(code)) return what;
  for (const line of code.split("\n")) {
    const trimmed = line.trimStart();
    if (!trimmed.startsWith("!")) continue;
    const what = shellMutation(trimmed.slice(1));
    if (what) return what;
  }
  return null;
}

export function bashEdit(command: string): string | null {
  const probe = unquoted(command);
  for (const { tokens, piped } of segments(probe)) {
    const at = commandIndex(tokens);
    const name = commandName(tokens[at]);
    if (PYTHON.test(name) && pythonInline(tokens, at)) return INLINE_PYTHON_EDIT;
    if (SED.test(name)) {
      const action = sedAction(tokens, at);
      if (action === "read" && !piped) return `${SED_READ_HINT}${sedReadReplacement(command)}`;
      if (action === "write") return SED_WRITE_HINT;
    }
    if (GREP[name] === true && !piped) return `${GREP_HINT}${grepReplacement(command)}`;
  }
  return null;
}

function escalate(reason: string, command: string): string {
  const key = reason.includes('"path":') ? reason : `${reason}\u0000${command}`;
  const count = (refusals.get(key) ?? 0) + 1;
  refusals.set(key, count);
  if (count === 1) return reason;
  const call = /(?:read|grep) \{[^\n]*\}/.exec(reason)?.[0];
  return call
    ? `Refused ${count} times; not transient. Next call: ${call}`
    : `Refused ${count} times; not transient. Change the tool or approach.`;
}

export default function fileEditGate(pi: ExtensionAPI): void {
  pi.on("tool_call", async (event) => {
    if (event.toolName === "eval" && event.input.language === "py") {
      const code = event.input.code;
      if (typeof code !== "string") return;
      const what = pythonWrite(code);
      if (what) return { block: true, reason: escalate(`${PYTHON_EDIT}${what}.`, code) };
      return;
    }
    if (event.toolName === "bash") {
      const command = event.input.command;
      if (typeof command !== "string") return;
      const reason = bashEdit(command);
      if (reason) return { block: true, reason: escalate(reason, command) };
    }
  });
}
