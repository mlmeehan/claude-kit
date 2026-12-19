# safe-cleanup

Keeps Claude from losing work when it tidies up git branches and worktrees. It has two parts: a hook that asks you first, and a skill for after a merge.

```
/plugin install safe-cleanup@claude-kit
```

## The hook

Before Claude runs one of these, you get a permission prompt that lists what would go:

| Command | What the prompt lists |
|---|---|
| `git worktree remove --force` | uncommitted files, and commits only a detached `HEAD` holds |
| `rm -r` on a linked worktree | the same |
| `git branch -D` (or `-d -f`) | commits on no other branch or tag, and the SHA that restores the branch |
| `git push --delete`, or `git push <remote> :<branch>` | the same, as of your last fetch |

It asks even when nothing would be lost, and says so. After a squash merge, it says that the branch's changes are already in the default branch. The plain `git worktree remove` and `git branch -d` pass without a question, because git itself refuses them when they would lose work. So does a scratch worktree or branch that the same command makes.

When no one can answer a prompt, as in a `claude -p` run, Claude Code refuses the command instead.

**What it doesn't catch.** It reads the command's text, so it is there for honest mistakes, not for a determined agent. It doesn't look inside scripts, `bash -c`, aliases or command substitutions. It doesn't know about a branch deleted through `gh`, or files that git ignores. When it can't tell which branches a command names, as with `xargs`, it asks and says so.

## The skill

`/safe-cleanup:post-merge [PR number]` tidies up after a merged PR. Only you can start it. It:

1. checks that the PR merged, and that the right issues closed;
2. finds the worktrees and branches that belong to the PR, and keeps any that still hold uncommitted files or unmerged commits;
3. removes the rest, and lists any others that look finished for you to decide;
4. reports what it removed, what it kept and why, and what is left to do.

It reopens or closes an issue only when you say yes.

## Needs

- The hook: `python3` (3.9 or later) and `git`. Without `python3`, or on any error of its own, it lets the command go through your usual permissions. Spotting a squash merge needs git 2.38 or later.
- The skill: the [`gh`](https://cli.github.com) CLI, signed in.

There are no settings.
