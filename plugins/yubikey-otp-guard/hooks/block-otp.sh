#!/usr/bin/env bash
# UserPromptSubmit: refuse a prompt holding a YubiKey OTP (44
# modhex characters, what a key touch types), so a stray touch, or a password
# typed into the wrong window just before one, never reaches the model or the
# transcript. Any project; never fails the prompt on its own errors.
command -v jq >/dev/null || exit 0
prompt=$(jq -r '.prompt // empty' 2>/dev/null) || exit 0
if grep -qE '[cbdefghijklnrtuv]{44}' <<<"$prompt"; then
  jq -n '{decision: "block", reason: "Not sent: that prompt held a YubiKey one-time code (a key touch). If a password was typed before it, change that password."}'
fi
exit 0
