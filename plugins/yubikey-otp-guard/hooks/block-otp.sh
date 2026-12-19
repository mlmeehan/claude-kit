#!/usr/bin/env bash
# UserPromptSubmit: refuse a prompt holding a YubiKey OTP (44 modhex characters, what a key touch types), so a stray
# touch, or a password typed into the wrong window just before one, never reaches the model. Claude Code can still keep
# the refused prompt in local files (the README); suppressOriginalPrompt keeps it out of the message on screen.
# It searches the hook's raw JSON input with sed and grep alone, so there is no jq to be missing and let a code
# through. JSON escapes go first: the n of a \n is itself a modhex character.
# Any project; never fails the prompt on its own errors.
export LC_ALL=C
if sed -E 's/\\(u[0-9a-fA-F]{4}|.)/ /g' 2>/dev/null | grep -qE '[cbdefghijklnrtuv]{44}' 2>/dev/null; then
  printf '%s\n' '{"decision": "block", "reason": "Not sent: that prompt held a YubiKey one-time code (a key touch). If a password was typed before it, change that password.", "hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "suppressOriginalPrompt": true}}'
fi
exit 0
