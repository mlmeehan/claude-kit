# yubikey-otp-guard

A `UserPromptSubmit` hook that refuses a prompt holding a YubiKey one-time code: the 44 modhex characters a key touch types. A stray touch, or a password typed into the wrong window just before one, never reaches the model or the transcript.

The prompt is blocked with a note to change any password typed before the code. The hook needs `jq`. Without it, or on any error of its own, it lets the prompt through.

```
/plugin install yubikey-otp-guard@claude-kit
```
