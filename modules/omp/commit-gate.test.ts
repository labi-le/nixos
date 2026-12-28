import { describe, expect, test } from "bun:test";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import commitGate from "./extensions/commit-gate.ts";

type Handler = (event: { toolName: string; input: Record<string, unknown> }, ctx: { cwd: string }) => Promise<{ block: boolean; reason: string } | undefined>;
let handler: Handler;
commitGate({
  on(name: string, callback: Handler) {
    if (name === "tool_call") handler = callback;
  },
  exec() {
    throw new Error("MR text checks must not execute commands");
  },
} as unknown as ExtensionAPI);

const push = "git push -u origin KID-4637 -o merge_request.create";
const cases: [string, string, boolean][] = [
  ["nonempty push description", `${push} -o merge_request.title=KID-4637 -o 'merge_request.description=Long prose about the implementation'`, false],
  ["explicit empty push description", `${push} -o merge_request.title=KID-4637 -o merge_request.description=`, false],
  ["create without explicit description", `${push} -o merge_request.title=Short`, false],
  ["create cannot inherit commit title", `${push} -o merge_request.description=`, true],
  ["ordinary push", "git push -u origin feature/topic", false],
  ["ordinary dynamic branch", 'git push origin "$BRANCH"', false],
  ["push title only update", "git push -o merge_request.title=Short", false],
  ["push description only update", "git push -o merge_request.description=prose", false],
  ["long push option", "git push --push-option merge_request.title=Short --push-option merge_request.description=prose", false],
  ["equals push option long title", `git push --push-option=merge_request.title=${"x".repeat(71)}`, true],
  ["attached push option long title", `git push -omerge_request.title=${"x".repeat(71)}`, true],
  ["inline config push description", "git -c push.pushOption=merge_request.description=prose push", false],
  ["inline config push long title", `git -c push.pushOption=merge_request.title=${"x".repeat(71)} push`, true],
  ["attached inline config push long title", `git -cpush.pushOption=merge_request.title=${"x".repeat(71)} push`, true],
  ["inline config valid MR", "git -c push.pushOption=merge_request.create -c push.pushOption=merge_request.title=Short push", false],
  ["unsafe configured push option title", `git config --add push.pushOption merge_request.title=${"x".repeat(71)}`, true],
  ["safe configured push option description", "git config --add push.pushOption merge_request.description=prose", false],
  ["short equals push option long title", `git push -o=merge_request.title=${"x".repeat(71)}`, true],
  ["repeated description allowed", "git push -o merge_request.description=prose -o merge_request.description=", false],
  ["repeated title cannot hide long title", `git push -o merge_request.title=${"x".repeat(71)} -o merge_request.title=Short`, true],
  ["dynamic push description", 'git push -o "merge_request.description=$DESC"', false],
  ["dynamic push title", 'git push -o "merge_request.title=$TITLE"', true],
  ["dynamic push option", 'git push -o "$MR_OPTION"', true],
  ["valid gh create", "gh pr create --title 'Fix this.' --body ''", false],
  ["gh new alias", "gh pr new -t Short -b ''", false],
  ["valid glab create", "glab mr create --title Short --description ''", false],
  ["glab new alias", "glab mr new -t Short -d ''", false],
  ["gh missing title", "gh pr create --body ''", true],
  ["gh create without body", "gh pr create --title Short", false],
  ["glab missing title", "glab mr create --description ''", true],
  ["glab create without description", "glab mr create --title Short", false],
  ["gh nonempty body", "gh pr create -t Short -b prose", false],
  ["glab nonempty description", "glab mr create -t Short -d prose", false],
  ["unicode title at boundary", `gh pr create -t '${"😀".repeat(70)}' -b ''`, false],
  ["unicode title above boundary", `gh pr create -t '${"😀".repeat(71)}' -b ''`, true],
  ["newline title", "gh pr create -t 'First\nSecond' -b ''", true],
  ["carriage return title", "gh pr create -t 'First\rSecond' -b ''", true],
  ["gh global repo selector body", "gh -R team/project pr create -t Short -b prose", false],
  ["gh global repo selector bad title", "gh -R team/project pr create -t '' -b prose", true],
  ["gh draft metadata", "gh pr create -d -t Short -b ''", false],
  ["glab global repo selector description", "glab --repo team/project mr update 1 -d prose", false],
  ["glab global repo selector bad title", "glab --repo team/project mr update 1 -t ''", true],
  ["CLI Unicode line separator", "gh pr create -t 'First\u2028Second' -b ''", true],
  ["empty title", "gh pr create -t '' -b ''", true],
  ["blank title", "gh pr create -t ' ' -b ''", true],
  ["literal dollar title", "gh pr create -t '$TITLE costs $5' -b ''", false],
  ["expanded title", 'gh pr create -t "$TITLE" -b ""', true],
  ["positional expansion title", 'gh pr create -t "$1" -b ""', true],
  ["generated title", 'gh pr create -t "$(cat title.txt)" -b ""', true],
  ["backtick title", 'gh pr create -t "`cat title.txt`" -b ""', true],
  ["ANSI quoted title", "gh pr create -t $'First\\nSecond' -b ''", true],
  ["body from file", "gh pr create -t Short --body-file body.txt", false],
  ["short body from file", "gh pr create -t Short -F body.txt", false],
  ["body from stdin", "gh pr edit 1 --body-file -", false],
  ["glab description from file", "glab mr create -t Short --description @body.txt", false],
  ["gh body value looking like flag", "gh pr create -t Short -b -f", false],
  ["gh attached body containing f", "gh pr create -t Short -bfoo", false],
  ["gh title from file", "gh pr create --title-file title.txt", true],
  ["gh short fill with explicit text", "gh pr create -f -t Short -b ''", true],
  ["glab short fill with explicit text", "glab mr create -f -t Short -d ''", true],
  ["gh short editor", "gh pr create -e -t Short -b ''", true],
  ["glab short editor", "glab mr create -e -t Short -d ''", true],
  ["glab fill commit body", "glab mr create --fill-commit-body -t Short -d ''", false],
  ["gh auto fill", "gh pr create --fill -t Short -b ''", true],
  ["gh fill verbose", "gh pr create --fill-verbose -t Short -b ''", true],
  ["gh template", "gh pr create -T template.md -t Short -b ''", false],
  ["gh editor", "gh pr create --editor -t Short -b ''", true],
  ["gh recovery", "gh pr create --recover state -t Short -b ''", true],
  ["glab fill", "glab mr create --fill -t Short -d ''", true],
  ["glab attachment", "glab mr create --attach file -t Short -d ''", false],
  ["glab signoff", "glab mr create --signoff -t Short -d ''", false],
  ["gh metadata edit", "gh pr edit 1 --add-label reviewed", false],
  ["glab metadata update", "glab mr update 1 --label reviewed", false],
  ["gh title edit", "gh pr edit 1 --title Short", false],
  ["gh body clear", "gh pr edit 1 --body=", false],
  ["gh body edit", "gh pr edit 1 --body=prose", false],
  ["glab description edit", "glab mr update 1 --description=prose", false],
  ["attached title and body", "gh pr create -tShort -b=prose", false],
  ["attached title containing f", "gh pr create -tfix", false],
  ["repeated CLI body", "gh pr edit 1 -b prose -b ''", false],
  ["dynamic metadata remains allowed", 'gh pr create -t Short -b "" --head "$BRANCH"', false],
  ["env wrapper", "env GH_HOST=github.com gh pr create -t '' -b prose", true],
  ["shell wrapper", `bash -lc "gh pr create -t '' -b prose"`, true],
  ["nested command wrapper", `command env bash -lc "glab mr create -t '' -d prose"`, true],
  ["ssh wrapper", `ssh host "git push -o merge_request.title=${"x".repeat(71)}"`, true],
  ["multiple commands", "gh pr edit 1 --add-label reviewed; gh pr edit 1 -t ''", true],
  ["valid commit preserved", "git commit -m 'omp: fix gate'", false],
  ["invalid commit preserved", "git commit -m wip", true],
  ["omp commit generates the message", "omp commit", true],
  ["omp commit dry run", "omp commit --dry-run", false],
  ["omp commit dry run true", "omp commit --dry-run=true", false],
  ["omp commit dry run disabled", "omp commit --dry-run=false", true],
  ["omp global profile commit", "omp --profile work commit", true],
  ["omp continue commit", "omp -c commit", true],
  ["nested omp commit", `bash -lc "omp commit"`, true],
  ["omp commit as prose", "echo omp commit", false],
  ["env prefixed omp commit", "env FOO=1 omp commit", true],
  ["assignment prefixed omp commit", "FOO=1 omp commit", true],
];

describe("MR text gate", () => {
  for (const [name, command, blocked] of cases) {
    test(name, async () => {
      const result = await handler({ toolName: "bash", input: { command } }, { cwd: process.cwd() });
      expect(result?.block ?? false).toBe(blocked);
    });
  }
  for (const code of [
    'subprocess.run(["gh", "pr", "create", "--title", title, "--body", body])',
    'subprocess.run(["glab", "mr", "update", "1", "--description", body])',
    'subprocess.run(["git", "push", "-o", "merge_request.create", "-o", option])',
    'command = "gh pr create " + options; subprocess.run(command, shell=True)',
    'subprocess.run(["omp", "commit"])',
    'subprocess.run("omp commit", shell=True)',
    'subprocess.run(["git", "commit", "-m", "omp: fix gate"])',
    'globalThis.__omp_prelude__("commit", { action: "commit", subject: "omp: fix gate" })',
  ]) {
    test(`opaque eval blocks: ${code}`, async () => {
      const result = await handler({ toolName: "eval", input: { code } }, { cwd: process.cwd() });
      expect(result?.block).toBe(true);
    });
  }
});

describe("eval commit namespace", () => {
  const commitCases: [string, string, boolean][] = [
    ["literal subject", 'd = await commit.draft()\nawait d.commit("omp: fix gate")', false],
    ["empty array body", 'd = await commit.draft()\nawait d.commit("omp: fix gate", [])', false],
    ["empty string body", 'd = await commit.draft()\nawait d.commit("omp: fix gate", "", { silent: true })', false],
    ["python empty body", 'd = await commit.draft()\nawait d.commit("omp: fix gate", None, silent=True)', false],
    ["python keyword subject", 'd = await commit.draft()\nawait d.commit(subject="omp: fix gate")', false],
    ["python keyword invalid subject", 'd = await commit.draft()\nawait d.commit(subject="wip")', true],
    ["chained draft", 'await (await commit.draft()).commit("omp: fix gate")', false],
    ["parenthesized draft", 'd = (await commit.draft())\nawait d.commit("omp: fix gate")', false],
    ["parenthesized invalid subject", 'd = (await commit.draft())\nawait d.commit("wip")', true],
    ["draft only", 'd = await commit.draft()', false],
    ["unrelated commit method", 'db.commit()', false],
    ["commit word in text", 'print("commit")', false],
    ["git log beside commit", 'subprocess.run(["git", "log"])\nd = await commit.draft()\nawait d.commit("commit: inspect")', false],
    ["cross-cell literal subject", 'await d.commit("omp: fix gate")', false],
    ["cross-cell invalid subject", 'await d.commit("wip")', true],
    ["cross-cell body", 'await d.commit("omp: fix gate", ["- body"])', true],
    ["gitpython literal subject", 'repo.index.commit("omp: fix gate")', false],
    ["gitpython invalid subject", 'repo.index.commit("wip")', true],
    ["sqlalchemy commit", 'session.commit(expire_on_commit=False)', false],
    ["database commit argument", 'conn.commit(True)', false],
    ["detached commit method", 'fn = d.commit\nawait fn("wip")', true],
    ["bracket commit method", 'await d["commit"]("wip")', true],
    ["literal no amend", 'd = await commit.draft()\nawait d.commit("omp: fix gate", { amend: false })', false],
    ["subject format", 'd = await commit.draft()\nawait d.commit("wip")', true],
    ["positional body", 'd = await commit.draft()\nawait d.commit("omp: fix gate", ["- body"])', true],
    ["object body", 'd = await commit.draft()\nawait d.commit("omp: fix gate", { body: "- body" })', true],
    ["shorthand body", 'd = await commit.draft()\nbody = ["- body"]\nawait d.commit("omp: fix gate", { body })', true],
    ["python body keyword", 'd = await commit.draft()\nawait d.commit("omp: fix gate", body=["- body"])', true],
    ["fixes option", 'd = await commit.draft()\nawait d.commit("omp: fix gate", { fixes: 12 })', true],
    ["python fixes keyword", 'd = await commit.draft()\nawait d.commit("omp: fix gate", fixes=12)', true],
    ["dynamic subject", 'd = await commit.draft()\nsubject = "omp: fix gate"\nawait d.commit(subject)', true],
    ["interpolated subject", "d = await commit.draft()\nawait d.commit(`omp: ${what}`)", true],
    ["python f-string subject", 'd = await commit.draft()\nawait d.commit(f"omp: {what}")', true],
    ["dynamic body", 'd = await commit.draft()\nawait d.commit("omp: fix gate", body)', true],
    ["dynamic fixes", 'd = await commit.draft()\nawait d.commit("omp: fix gate", { fixes: issue })', true],
    ["dynamic amend", 'd = await commit.draft()\nawait d.commit("omp: fix gate", { amend: flag })', true],
    ["unchecked amend", 'd = await commit.draft()\nawait d.commit("omp: fix gate", { amend: true })', true],
    ["empty subject", 'd = await commit.draft()\nawait d.commit("")', true],
    ["escaped newline subject", 'd = await commit.draft()\nawait d.commit("omp: fix\\ngate")', true],
    ["long subject", 'd = await commit.draft()\nawait d.commit("omp: ' + "x".repeat(80) + '")', true],
  ];
  for (const [name, code, blocked] of commitCases) {
    test(name, async () => {
      const result = await handler({ toolName: "eval", input: { code } }, { cwd: process.cwd() });
      expect(result?.block ?? false).toBe(blocked);
    });
  }
});
