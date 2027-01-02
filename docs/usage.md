# Using synth

## Keys

| key | what it does |
| --- | --- |
| `enter` | send, steer the turn already running, or run the highlighted `/` command |
| `tab` | cycle mode: build, plan, review; in the `/` menu, complete the command |
| `esc` | cancel the turn, reject a pending call, or close what is open |
| `ctrl+o` / `ctrl+p` / `ctrl+s` | model / provider / session |
| `ctrl+r` | rename this session |
| `ctrl+t` | collapse or expand the plan |
| `ctrl+e` | compose the draft in `$EDITOR` |
| `ctrl+v` | paste an image |
| `ctrl+c` | clear the draft, interrupt a turn, then quit |
| `ctrl+z` | suspend to the shell |

In the `/` menu, Enter completes a skill, a command missing a required argument,
or a partial `/clear`, `/compact`, `/prune`, or `/logout`. Tab always completes.

`/help` lists the slash commands. `@path` pulls a file into the prompt - an
image comes along as a picture, and a name with spaces is written
`@"Pasted image.png"`.

`ctrl+e` hands the draft to `$VISUAL`, or `$EDITOR`, and takes back what was
saved. The value is run through a shell, so `EDITOR="code -w"` works as long as
it waits.

## Running commands

A running Bash card shows up to 12 recent lines each from stdout and stderr.
Lines appear once the command flushes them to the pipe. Buffered output and
progress bars that rewrite the same line may not show up until the command
finishes. After it exits, click the card to see the normal command result.

## Copying

Drag with the mouse to select, and let go to copy: the text goes to the
clipboard over OSC 52, which works over ssh too. A selection stays in the part
of the screen it started in, so dragging from the transcript never picks up the
sidebar or the composer, and the bars, rules and hints drawn around the text are
left out of what is copied.

In the transcript a selection can reach past the screen: scroll with the wheel
while dragging, or hold the pointer at the top or bottom edge and the view
scrolls by itself. What is copied is what the transcript draws. Expand a
finished tool card to copy its output instead of its summary.

Most terminals select on their own while a modifier is held, usually `shift`,
and that selection is the terminal's, not synth's.

## Searching

`synth session search <text>`, or `/search <text>` inside the TUI, looks through
every transcript in the project. What was said comes first and tool output
after, since a search is usually after the conversation rather than a file a
tool printed.

The match is plain text, not a query language, so `100%` searches for `100%`.

## Modes

`tab` cycles three. **Build** can read, write and run. **Plan** is read
only and answers with a plan rather than changes. **Review** can read and run
commands - tests, `git diff`, a build - but cannot edit.

Anything that changes the project or runs a command asks first, and a preset of
read-only shell commands skips the prompt.

"Allow always" remembers the answer for the project, as narrowly as it can: a
shell command is allowed by its subcommand (`git commit *` does not cover
`git push`), and a program without one by the exact command. `↑`/`↓` on the
prompt widens or narrows that before it is saved. `/permissions` lists what is
allowed; `enter` edits a pattern, `del` removes it, and typing a command that is
not there offers to add it. A change holds in every session on the project at
once.

### Auto approvals

Use `/approvals auto` to send actions that would prompt for approval to a
model reviewer. It sees your requests, answers, and relevant actions. Broad
shell allowances such as `npm run *` still go to review. Preset read-only
shell commands skip review by default, including commands that read outside the
project. Set `auto_approve_safe_commands` to `false` to review those commands.

The session model reviews calls by default, at its lowest reasoning effort.
Use `/review-model` to pick another model from the same provider, such as a
smaller one; the choice is remembered for that provider. Use
[models by request purpose](configuration.md#models-by-request-purpose)
to configure a separate reviewer, deadline, or fallback. With the default
fallback, three refusals in a row or twenty in a session return decisions to
you. With `reviewer_fallback: "deny"`, repeated refusals stop the turn.
Use `/approvals ask` to return to interactive approval.

### Rewind

`/rewind` takes this session back to before a saved prompt. Choose **Files only**,
**Conversation only**, or **Files and conversation**. If the selected turn changed
checkpointed files, both is the default. Use ← and → to change modes when there
are files to restore, then press Enter to confirm.

A conversation rewind removes that prompt and everything after it from the
transcript and model context. The prompt returns to the input, where you can
edit and resend it. Subagent sessions from removed turns are dropped. Todos and
handoff are restored when a pre-turn snapshot exists; older prompts warn when
that state can't be restored. Standing checkout approvals stay in place.

File rewind restores changes checkpointed by `write` and `edit`. The preview
flags files changed since then, because restoring those files overwrites the
later edits. Uncheckpointed edits, shell side effects, and background work are
not undone. Conversation-only never changes files.

### Project memory

In Build mode, synth can save durable repository facts, such as a verified
build or test command. The conversation shows each save with **Undo**. Use
`/memory` to list notes and their sources, `/memory edit <id> <note>` to edit a
note, and `/memory forget <id>` to remove it. `/remember <note>` adds one by
hand. `/memory undo <id>` also works without a mouse.

Linked worktrees share notes, not session handoffs. New sessions receive a
small selection of notes automatically. If a note's source files changed or
can't be checked, synth marks it **possibly stale**. Notes are context, not
instructions: the current checkout and `AGENTS.md` take precedence.

## Hooks and workspace

`/hooks review` shows configured hooks. Use `/hooks trust <id>` to approve a
reviewed declaration, or `/hooks disable <id>` to continue without it. See
[Hooks](hooks.md) for configuration and controls.

`/cd <path>` changes the session working directory; `/cd` shows it. File
access follows the project root and any roots explicitly permitted with
`/add-dir <path>`. Both commands require an idle session and accept paths
containing spaces.
