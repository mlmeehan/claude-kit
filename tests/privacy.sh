#!/usr/bin/env bash
# tests/privacy.sh [-C DIR] [--staged] [--untracked] [-- PATHSPEC...]: fail (exit 1) when a file git would publish holds
# personal data (CLAUDE.md: nothing personal or private), printing file:line and the kind of each hit, never the text.
#   - an absolute home-directory path (/Users/<name>/, /home/<name>/, C:\Users\<name>), placeholders such as "you",
#     "user" or "runner" aside; a Claude session's temp folder (/tmp/claude-<uid>/, but one naming a placeholder
#     project such as -Users-you-my-project); an encoded ~/.claude/projects name;
#   - on a developer's machine only (not when CI is set): this machine's host name and git user.email, read at run time,
#     so this file names nobody;
#   - secrets, by gitleaks with the repo's .gitleaks.toml, when gitleaks is installed; on GitHub Actions it must be.
# By default it checks the tracked files (working tree and index), so untracked files are skipped until staged.
# --staged checks only the index (.githooks/pre-commit); --untracked adds untracked files that aren't ignored. -C DIR scans
# the repository at DIR (default: this one), PATHSPECs relative to DIR; with none, all but the docs mirror,
# docs/claude-code/. Exit 0 clean, 1 hits, 2 usage, not a repo, or no hits but a failed scan.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$here/.. staged=0 untracked=0
while (($#)); do
  case $1 in
    -C) dir=${2:-}; shift 2 || exit 2 ;;
    --staged) staged=1; shift ;;
    --untracked) untracked=1; shift ;;
    --) shift; break ;;
    *) echo "usage: tests/privacy.sh [-C DIR] [--staged] [--untracked] [-- PATHSPEC...]" >&2; exit 2 ;;
  esac
done
if ! cd "$dir" 2>/dev/null || ! top=$(git rev-parse --show-toplevel 2>/dev/null); then
  echo "privacy: not a git repository: $dir" >&2; exit 2
fi
# docs/claude-code/ is a byte-for-byte mirror of Claude Code's public docs (.claude/skills/claude-code-docs), checked by
# its manifest: its example home paths and tokens are Anthropic's, and editing them would break the
# manifest, so it is left out here and in .gitleaks.toml. A PATHSPEC given names its own scope.
(($#)) || set -- ':/' ':(top,exclude)docs/claude-code/'
# Tools outside a non-login PATH (a hook's), found the same way on any machine.
PATH=/opt/homebrew/bin:/usr/local/bin:$PATH

# grepin ARGS...: git grep over the chosen scope, as path:line:text with repo-relative paths.
grepin() {
  if ((staged)); then git grep --cached --full-name -nI "$@"; return; fi
  if ((untracked)); then git grep --untracked --full-name -nI "$@"; else git grep --full-name -nI "$@"; fi
  git grep --cached --full-name -nI "$@"
}
# A wide net, then exact rules in perl (lookarounds, placeholders), which prints file:line: kind.
wide='/(Users|home)/[A-Za-z0-9._-]+/|[A-Za-z]:\\+Users\\+|/tmp/claude-[0-9]|\.claude/projects/-[A-Za-z0-9]'
hits=$({ grepin -E -e "$wide" -- "$@" 2>/dev/null || :; } | perl -ne '
  BEGIN { $ph = qr/(?:you|your-?name|user|username|runner|example|someone|me|name)/i }
  chomp; my ($f, $n, $t) = /^(.*?):(\d+):(.*)$/ or next;
  print "$f:$n: home directory path\n" if $t =~ m#(?<![\w.}\$-])/(?:Users|home)/(?!$ph/)[\w.-]+/#;
  print "$f:$n: Windows home directory path\n" if $t =~ m#(?<!\w)[A-Za-z]:\\+Users\\+(?!(?:$ph|public|default)\b)[\w.-]#i;
  # One followed by a placeholder project (-Users-you-my-project, as Claude Code'"'"'s own docs write it) is an example.
  print "$f:$n: Claude session temp folder\n" if $t =~ m#/tmp/claude-\d+/(?!-(?:Users|home)-$ph(?:-|\b))#;
  print "$f:$n: encoded ~/.claude/projects path\n" if $t =~ m#\.claude/projects/-(?!(?:Users|home)-$ph(?:-|\b))[A-Za-z0-9]#;
') || { echo "privacy: the path scan failed" >&2; exit 2; }
# This machine's host name and git email, as whole words, on a developer's machine only: on CI they are the runner's.
if [[ -z ${CI:-} ]]; then
  host=$(hostname -s 2>/dev/null) email=$(git config user.email 2>/dev/null)
  [[ ${#host} -ge 4 && $host != localhost ]] &&
    hits+=$'\n'$(grepin -iwF -e "$host" -- "$@" 2>/dev/null | sed -E 's/^([^:]*:[0-9]+):.*/\1: this machine'\''s host name/')
  [[ ${#email} -ge 4 ]] &&
    hits+=$'\n'$(grepin -iwF -e "$email" -- "$@" 2>/dev/null | sed -E 's/^([^:]*:[0-9]+):.*/\1: your git user.email/')
fi

failed=
# Secrets, by gitleaks: the staged diff, or a copy of the files in scope (so untracked, unstaged files aren't walked).
if command -v gitleaks >/dev/null 2>&1; then
  cfg=$top/.gitleaks.toml; [[ -f $cfg ]] || cfg=$here/../.gitleaks.toml
  work=$(mktemp -d) || exit 2
  trap 'rm -rf "$work"' EXIT
  if ((staged)); then
    (cd "$top" && gitleaks git --pre-commit --staged --redact --no-banner --log-level error -c "$cfg" -f json -r "$work/r.json" .) >/dev/null 2>&1
  else
    others=(); ((untracked)) && others=(--others --exclude-standard)
    mkdir "$work/tree"
    git ls-files -z --full-name --cached ${others[@]+"${others[@]}"} -- "$@" 2>/dev/null | while IFS= read -r -d '' f; do
      d=$work/tree/$f; [[ -f $top/$f ]] && mkdir -p "${d%/*}" && cp "$top/$f" "$d"
    done
    gitleaks dir --redact --no-banner --log-level error -c "$cfg" -f json -r "$work/r.json" "$work/tree" >/dev/null 2>&1
  fi
  # The path rules in .gitleaks.toml are for gitleaks run on its own; the scan above already reports those lines.
  # gitleaks writes its report even when it finds nothing: with none, it didn't scan.
  hits+=$'\n'$(jq -r --arg p "$work/tree/" \
    '.[] | select(.RuleID | startswith("claude-") or . == "home-directory-path" | not)
       | "\(.File | ltrimstr($p)):\(.StartLine): gitleaks \(.RuleID)"' "$work/r.json" 2>/dev/null) && [[ -s $work/r.json ]] || failed="gitleaks failed: no secret scan"
elif [[ ${GITHUB_ACTIONS:-} == true ]]; then
  failed="gitleaks not installed: no secret scan"
elif ((!staged)); then
  echo "privacy: gitleaks not installed: secret scan skipped" >&2
fi

hits=$(printf '%s\n' "$hits" | sed '/^$/d' | sort -t: -k1,1 -k2,2n -k3 -u)
[[ -n $failed ]] && echo "privacy: $failed" >&2
[[ -z $hits ]] && exit $((${#failed} ? 2 : 0))
printf 'Personal data in files that would be published (CLAUDE.md: nothing personal or private):\n%s\n' "$hits"
exit 1
