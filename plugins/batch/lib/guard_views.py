"""The views of a Bash command that hooks/batch-guard.sh matches its rules against, in one linear pass (a character
loop in bash is quadratic: a long heredoc would run the guard past its hook timeout, and a timed-out hook lets the
command through). Reads the command on stdin; prints three NUL-terminated fields:

  text   the command with what is only text taken out, in a git, gh or batch-gh command alone (a commit's message,
         a PR's title, body or comment): a heredoc's body, and the quoted text after -m, --message, --title, --body,
         --notes or --subject, unless it holds a command substitution other than $(cat <<EOF), whose heredoc is gone
         already. So a PR body that names .claude or batch-land is no command, and the rules read what runs. Any other
         command's text stays: issue text reaches the plugin's scripts as base64, never as words.
  norm   text as the shell reads its words: a backslash-newline joined, $'...' and $"..." as plain quotes, quotes and
         backslashes out, runs of spaces and tabs one space.
  shell  text as the shell splits it into commands: a single-quoted span goes; a double-quoted one keeps its words but
         its ; & | ( and ) are text, so they become spaces.
"""
import re
import sys

TEXT_TAKERS = {"git", "gh", "batch-gh"}
HEREDOC = re.compile(r"(?<!<)<<(?!<)(-?)[ \t]*(['\"]?)\\?([A-Za-z_][A-Za-z0-9_]*)\2")
MESSAGE = re.compile(r"((?:^|[\s;&|(])(?:-m|--message|--title|--body|--notes|--subject)(?:[ \t]+|=))(\"(?:[^\"\\]|\\.)*\"|'[^']*')")
ONLY_HEREDOC = re.compile(r"^\"\$\(\s*cat\s+<<-?\s*['\"]?[A-Za-z_][A-Za-z0-9_]*['\"]?\s*\)\"$")
WRAPPERS = {"sudo", "env", "nohup", "time", "command", "exec", "nice", "timeout", "xargs", "then", "do", "else", "!", "{"}


def owner(before):
    """The program of the command a position on its line is in: the first word of the last command started before it,
    a $( ) inside that command's arguments counted as part of it (git commit -m "$(cat <<EOF)" is git's)."""
    seg = re.split(r"[;&|]|^\(|[;&|]\s*\(", before)[-1].split()
    for w in seg:
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", w) or w.startswith("-") or w in WRAPPERS or re.match(r"^[0-9]+$", w):
            continue
        return w.strip("'\"").rsplit("/", 1)[-1]
    return ""


def cut_heredocs(cmd):
    out, lines, i = [], cmd.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        pending = []
        for m in HEREDOC.finditer(line):
            pending.append((m.group(1) == "-", m.group(3), owner(line[: m.start()]) not in TEXT_TAKERS))
        for dash, word, keep in pending:
            while i < len(lines):
                body = lines[i]
                i += 1
                end = (body.lstrip("\t") if dash else body).rstrip() == word
                if keep or end:
                    out.append(body)
                if end:
                    break
    return "\n".join(out)


def cut_messages(text):
    def one(m):
        q = m.group(2)
        line = text[: m.start(2)].rsplit("\n", 1)[-1]
        if owner(line) not in TEXT_TAKERS or (("$(" in q or "`" in q) and not ONLY_HEREDOC.match(q)):
            return m.group(0)
        return m.group(1) + q[0] * 2

    return MESSAGE.sub(one, text)


def normalise(text):
    t = text.replace("\\\n", " ").replace("$'", "'").replace('$"', '"')
    t = re.sub(r"['\"\\]", "", t)
    return re.sub(r"[ \t]+", " ", t)


def shell_view(text):
    out, q = [], ""
    for c in text:
        if q == "'":
            if c == "'":
                q = ""
            continue
        if q == '"':
            if c == '"':
                q = ""
            else:
                out.append(" " if c in ";&|()" else c)
            continue
        if c in "'\"":
            q = c
        else:
            out.append(c)
    return "".join(out)


def main():
    cmd = sys.stdin.read()
    if cmd.endswith("\n"):
        cmd = cmd[:-1]
    text = cut_messages(cut_heredocs(cmd))
    sys.stdout.write("\0".join([text, normalise(text), shell_view(text)]) + "\0")


if __name__ == "__main__":
    main()
