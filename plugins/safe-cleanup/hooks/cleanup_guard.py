"""Reads a PreToolUse hook's input for a Bash call and, when the command can lose git work, prints an "ask" decision
whose reason lists what would go:

  git worktree remove --force   its uncommitted files, and commits only its detached HEAD holds
  rm -r of a linked worktree    the same
  git branch -D                 commits on no other branch, remote branch or tag, with the SHA that restores it
  git push --delete, or :name   the same, from this clone's last fetch

The plain forms (git worktree remove, git branch -d) pass: git itself refuses those when they would lose work.

A worktree or branch that isn't there yet passes: the same command makes it, or git fails.

It reads the command's text as a shell would, near enough: quotes, comments, heredocs, cd, git -C, variables set to
plain words, loops over them, xargs. It is there for an honest mistake, not to stop a determined one: a script, bash -c, an alias, eval or a
command substitution isn't looked into. A name it can't work out (a variable, a pipe into xargs) is asked about too,
and the reason says so. Prints nothing when there is nothing to ask, and on any error."""

import json
import os
import re
import subprocess
import sys
import time

DEADLINE = time.monotonic() + 7  # inside the hook's 10 s timeout, after which the command would pass unasked
SHOWN = 8  # files or commits listed for one item
SEP = None  # ends a command in what words() returns

REDIRECT = re.compile(r"&?>>?[|&]?|<<<|<>|<&?")
HEREDOC = re.compile(r"<<(-?)[ \t]*(?:'([^'\n]+)'|\"([^\"\n]+)\"|\\?([^\s;&|<>()'\"]+))")
UNKNOWN = re.compile(r"[$`*?]")  # in a word: what it names is only known to the shell
KEYWORDS = {"do", "then", "else", "elif", "if", "while", "until", "!", "{", "time", "command", "sudo", "env", "nohup", "export", "local"}
ASSIGN = re.compile(r"([A-Za-z_]\w*)=(.*)", re.S)
VAR = re.compile(r"\$(?:(\w+)|\{(\w+)\})")


def words(text):
    """The command's words in order, with SEP between commands. Redirections, comments and heredoc bodies left out."""
    out, word, i, n, heredocs = [], None, 0, len(text), []
    skip = False  # the next word is a redirection's target

    def end():
        nonlocal word, skip
        if word is not None:
            if skip:
                skip = False
            else:
                out.append(word)
            word = None

    while i < n:
        c = text[i]
        if c == "\\":
            if text[i + 1:i + 2] != "\n":
                word = (word or "") + text[i + 1:i + 2]
            i += 2
        elif c == "'":
            j = text.index("'", i + 1)
            word = (word or "") + text[i + 1:j]
            i = j + 1
        elif c == '"':
            word, i = word or "", i + 1
            while text[i] != '"':
                if text[i] == "\\" and text[i + 1] in '"\\$`\n':
                    word, i = word + text[i + 1], i + 2
                elif text.startswith("$(", i) or text[i] == "`":
                    j = substitution(text, i)
                    word, i = word + text[i:j], j
                else:
                    word, i = word + text[i], i + 1
            i += 1
        elif text.startswith("$(", i) or c == "`":
            j = substitution(text, i)
            word, i = (word or "") + text[i:j], j
        elif c in " \t":
            end()
            i += 1
        elif c == "\n":
            end()
            out.append(SEP)
            i += 1
            for dash, tag in heredocs:
                while i < n:
                    j = text.find("\n", i)
                    j = n if j < 0 else j
                    line, i = text[i:j], j + 1
                    if (line.lstrip("\t") if dash else line) == tag:
                        break
            heredocs = []
        elif c == "#" and word is None:
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif HEREDOC.match(text, i) and not text.startswith("<<<", i):
            end()
            m = HEREDOC.match(text, i)
            heredocs.append((m.group(1), m.group(2) or m.group(3) or m.group(4)))
            i = m.end()
        elif REDIRECT.match(text, i):
            if word is not None and word.isdigit():
                word = None  # the 2 of 2>
            end()
            skip = True
            i = REDIRECT.match(text, i).end()
        elif c in ";&|()":
            end()
            out.append(SEP)
            i += 1
        else:
            word = (word or "") + c
            i += 1
    end()
    return out


def substitution(text, i):
    """The end of the $(…) or `…` that starts at i."""
    if text[i] == "`":
        return text.index("`", i + 1) + 1
    depth, quote, j = 0, "", i + 1
    while j < len(text):
        c = text[j]
        if c == "\\" and quote != "'":
            j += 1
        elif quote:
            quote = "" if c == quote else quote
        elif c in "'\"":
            quote = c
        elif text.startswith("<<<", j):
            j += 2
        elif HEREDOC.match(text, j):  # a message written as "$(cat <<'EOF' …)"
            m = HEREDOC.match(text, j)
            tag = re.escape(m.group(2) or m.group(3) or m.group(4))
            close = re.compile(r"\n%s%s(?=[\n)]|$)" % ("\t*" if m.group(1) else "", tag)).search(text, m.end())
            j = close.end() if close else len(text)
            continue
        elif c in "()":
            depth += 1 if c == "(" else -1
            if depth == 0:
                return j + 1
        j += 1
    raise ValueError("unclosed $(")


def expand(word, known, limit=50):
    """The words it stands for, with the variables this command set put in; one it didn't set stays as written."""
    for m in VAR.finditer(word):
        values = known.get(m.group(1) or m.group(2))
        if values is not None:
            tails = expand(word[m.end():], known, limit)
            return [word[:m.start()] + v + t for v in values for t in tails][:limit]
    return [word]


def commands(text):
    """Each command as a list of words, split at SEP."""
    cur = []
    for w in words(text) + [SEP]:
        if w is SEP:
            if cur:
                yield cur
            cur = []
        else:
            cur.append(w)


def git(cwd, *args):
    """The output of a git command that only reads, or None when it fails or the time is up."""
    left = DEADLINE - time.monotonic()
    if left <= 0:
        return None
    try:
        r = subprocess.run(("git", "--no-optional-locks", "-C", cwd) + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=left)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.decode("utf-8", "replace").rstrip("\n") if r.returncode == 0 else None


def some(lines):
    more = len(lines) - SHOWN
    return "".join("\n    " + line for line in lines[:SHOWN]) + ("\n    and %d more" % more if more > 0 else "")


def count(n, what):
    return "%d %s%s" % (n, what, "" if n == 1 else "s")


class Deletions:
    """What one Bash call would delete. Collected first and judged together: a branch deleted here and on the remote in
    one call is held by neither."""

    def __init__(self):
        self.worktrees, self.branches, self.unknown = [], [], []

    def scan(self, text, cwd):
        known = {"HOME": [os.path.expanduser("~")]}
        for cmd in commands(text):
            if cmd[0] == "for" and cmd[2:3] == ["in"]:
                known[cmd[1]] = [v for w in cmd[3:] for v in expand(w, known)]
                continue
            while cmd and (cmd[0] in KEYWORDS or ASSIGN.match(cmd[0])):
                var = ASSIGN.match(cmd[0])
                if var:
                    known[var.group(1)] = expand(var.group(2), known)
                cmd = cmd[1:]
            if cmd and cmd[0] == "read":
                for w in cmd[1:]:
                    known.pop(w, None)
            piped = bool(cmd) and os.path.basename(cmd[0]) == "xargs"
            if piped:
                at = [i for i, w in enumerate(cmd) if w in ("git", "rm")]
                cmd = cmd[at[0]:] if at else []
            args = [v for w in cmd for v in expand(w, known)]
            if not args:
                continue
            name = os.path.basename(args[0])
            if name == "cd" and len(args) > 1:
                cwd = self.path(cwd, args[-1])
            elif name == "git":
                self.git(cwd, args[1:], piped)
            elif name == "rm":
                self.rm(cwd, args[1:])

    @staticmethod
    def path(cwd, p):
        return os.path.normpath(os.path.join(cwd, os.path.expanduser(p)))

    def git(self, cwd, args, piped):
        while args and args[0].startswith("-"):
            if args[0] == "-C" and len(args) > 1:
                cwd = self.path(cwd, args[1])
            args = args[2 if args[0] in ("-C", "-c", "--git-dir", "--work-tree", "--namespace") else 1:]
        if not args:
            return
        sub, args = args[0], args[1:]
        if sub == "worktree" and args[:1] == ["remove"]:
            flags, names = self.split(args[1:])
            if "f" in flags or "--force" in flags:
                self.take(names, piped, "git worktree remove --force", lambda n: self.worktrees.append((cwd, self.worktree(cwd, n))))
        elif sub == "branch":
            flags, names = self.split(args)
            force = "D" in flags or (flags & {"d", "--delete"} and flags & {"f", "--force"})
            if force and not flags & {"r", "--remotes"}:  # -r drops this clone's copy of a remote branch, no more
                self.take(names, piped, "git branch -D", lambda n: self.branches.append((cwd, None, n)))
        elif sub == "push":
            flags, names = self.split(args, values=("-o", "--push-option", "--repo", "--receive-pack", "--exec"))
            if flags & {"n", "--dry-run"}:
                return
            remote, refs = (names[0] if names else "origin"), names[1:]
            if not flags & {"d", "--delete"}:
                refs = [r.lstrip("+")[1:] for r in refs if re.match(r"\+?:.", r)]
                if not refs:
                    return
            self.take(refs, piped, "git push --delete",
                      lambda n: self.branches.append((cwd, remote, re.sub(r"^refs/heads/", "", n))))

    @staticmethod
    def split(args, values=()):
        """The flags (short ones by letter) and the operands."""
        flags, names, rest = set(), [], iter(args)
        for a in rest:
            if a in values:
                next(rest, None)
            elif a == "--":
                names += list(rest)
            elif a.startswith("--"):
                flags.add(a.split("=")[0])
            elif a.startswith("-") and len(a) > 1:
                flags |= set(a[1] if a[1] in "uo" else a[1:])  # -u and -o take a value
            else:
                names.append(a)
        return flags, names

    def take(self, names, piped, what, add):
        known = [n for n in names if not UNKNOWN.search(n)]
        if piped or len(known) < len(names):
            self.unknown.append(what)
        for n in known:
            add(n)

    @staticmethod
    def worktree(cwd, name):
        """Its folder: git also takes the last part of a worktree's path."""
        path = Deletions.path(cwd, name)
        if not os.path.isdir(path):
            for line in (git(cwd, "worktree", "list", "--porcelain") or "").splitlines():
                if line.startswith("worktree ") and line.endswith("/" + name.strip("/")):
                    return line[len("worktree "):]
        return path

    def rm(self, cwd, args):
        flags, names = self.split(args)
        if not flags & {"r", "R", "--recursive"}:
            return
        for n in names:
            path = self.path(cwd, n)
            # A linked worktree has a .git file that points into its repository's worktrees/; a submodule's doesn't.
            try:
                with open(os.path.join(path, ".git"), encoding="utf-8") as f:
                    linked = "/worktrees/" in f.read(4096)
            except (OSError, ValueError):
                continue
            if linked:
                self.worktrees.append((path, path))

    def report(self):
        lines = []
        for cwd, path in self.worktrees:
            if not os.path.isdir(path) and git(cwd, "rev-parse", "--git-dir") is not None:
                continue  # not there, or not yet
            lines.append("worktree %s: %s" % (path, self.in_worktree(path)))
        for cwd, remote, name in self.branches:
            if remote is None and git(cwd, "rev-parse", "--git-dir") is not None and git(cwd, "rev-parse", "--verify", "-q", "refs/heads/" + name) is None:
                continue
            label = "branch %s" % name if remote is None else "branch %s on %s" % (name, remote)
            lines.append("%s: %s" % (label, self.on_branch(cwd, remote, name)))
        for what in self.unknown:
            lines.append("%s: couldn't tell which from the command. Check before you allow it." % what)
        return list(dict.fromkeys(lines))

    def in_worktree(self, path):
        status = git(path, "status", "--porcelain", "--untracked-files=normal")
        if status is None:
            return "couldn't read it. Check it before you allow this."
        lost = []
        files = status.splitlines()
        if files:
            lost.append(count(len(files), "uncommitted file") + ", which can't be recovered:" + some(files))
        if git(path, "symbolic-ref", "-q", "HEAD") is None:
            commits = git(path, "log", "--format=%h %s", "HEAD", "--not", "--branches", "--remotes", "--tags")
            if commits:
                commits = commits.splitlines()
                lost.append(count(len(commits), "commit") + " on no branch:" + some(commits))
        return "\n  and ".join(lost) if lost else "nothing uncommitted."

    def on_branch(self, cwd, remote, name):
        ref = "refs/heads/" + name if remote is None else "refs/remotes/%s/%s" % (remote, name)
        sha = git(cwd, "rev-parse", "--short", "--verify", "-q", ref + "^{commit}")
        if sha is None:
            return "this clone has no copy of it, so what it holds is unknown." if remote else "couldn't read it."
        # Every other ref, less the ones this same call deletes.
        local = ["--exclude=" + n for c, r, n in self.branches if r is None]
        remotes = ["--exclude=%s/%s" % (r, n) for c, r, n in self.branches if r is not None]
        commits = git(cwd, "log", "--format=%h %s", ref, "--not", *(local + ["--branches"] + remotes + ["--remotes", "--tags"]))
        if commits is None:
            return "couldn't compare it with the other branches. Its last commit is %s." % sha
        if not commits:
            return "its commits are all on another branch or tag."
        commits = commits.splitlines()
        if self.merged(cwd, ref):
            return "its changes are already in the default branch (squashed or rebased). Its last commit is %s." % sha
        return "%s on no other branch; its last is %s, which restores it:%s" % (count(len(commits), "commit"), sha, some(commits))

    @staticmethod
    def merged(cwd, ref):
        """Merging it into the default branch would change nothing, as after a squash merge. Needs git 2.38."""
        for base in ("refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"):
            tree = git(cwd, "rev-parse", "--verify", "-q", base + "^{tree}")
            if tree and base != ref:
                return git(cwd, "merge-tree", "--write-tree", base, ref) == tree
        return False


def main():
    data = json.load(sys.stdin)
    if data.get("tool_name") != "Bash":
        return
    found = Deletions()
    found.scan(data["tool_input"]["command"], data.get("cwd") or os.getcwd())
    lines = found.report()
    if lines:
        reason = "safe-cleanup: this deletes\n" + "\n".join("- " + line for line in lines)
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "ask",
                                                 "permissionDecisionReason": reason}}))


if __name__ == "__main__":
    try:
        main()
    except Exception:  # its own errors never stop a command (CLAUDE.md: hooks never break a session)
        pass
