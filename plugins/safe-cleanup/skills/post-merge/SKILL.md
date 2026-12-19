---
name: post-merge
description: Tidies up after a merged pull request - checks which issues it closed, then removes its worktrees and branches without losing work
argument-hint: "[PR number]"
disable-model-invocation: true
---

Tidy up after a merged pull request: $ARGUMENTS (with none given, the current branch's). Delete only what belongs to this PR, and never anything that still holds work. The plugin's hook asks the user before each forced deletion; that question is theirs to answer, so never look for a way around it.

1. **Check that it merged.** `gh pr view <pr> --json number,title,state,mergedAt,mergeCommit,headRefName,headRefOid,baseRefName,isCrossRepository,body,closingIssuesReferences,commits`. If `state` isn't `MERGED`, say so and stop. Then `git fetch origin`, without `--prune`: this clone's copies of remote branches are evidence for step 3.

2. **Check the issues.** Read each issue the PR would close, and each one its title, body or commits name, with `gh issue view`. Compare what each asks for with what the PR did:
   - closed, but only partly done, or a parent with open sub-issues: propose reopening it;
   - done by this PR, but still open: propose closing it.

   Reopen or close one only after the user says yes.

3. **Find what belongs to this PR.** From `git worktree list --porcelain` and `git branch -vv`: its head branch, and each local branch whose last commit is in the PR (`git merge-base --is-ancestor <branch> <headRefOid>`) and that was made for this work, as its name, the PR's commits or this session show. The base branch, the default branch and the branch the main checkout is on never belong. If you aren't sure about one, it doesn't belong: list it in step 5.

4. **Check each for work that would be lost.** Keep it, and report why, if any of these holds:
   - `git status --short` in its worktree prints anything;
   - the branch has commits the PR doesn't: `git log --oneline <headRefOid>..<branch>` prints anything;
   - an agent, a background task or another session may still be working in the worktree. Let an agent this session started finish, or ask the user.

5. **Remove the rest.** Leave a worktree before you remove it. Take the plain commands first:
   - `git worktree remove <path>`, never with `--force`: if git refuses, keep the worktree and report what git said;
   - `git branch -d <branch>`. After a squash or rebase merge git refuses this, since the commits themselves aren't in the base branch. Only then, and only for a branch step 4 cleared, `git branch -D <branch>`;
   - `git push origin --delete <headRefName>`, if the remote branch is still there (`git ls-remote --heads origin <headRefName>`), its commit is still `headRefOid`, and the PR isn't from a fork.

   List any other branch or worktree that looks finished, with its last commit and its PR if it has one, and ask before touching it.

6. **Report**, briefly: what was removed; what was kept, and why; the issues that closed, and those left open; and any follow-up the PR or its reviews left undone. File a follow-up only if the user asks for it.
