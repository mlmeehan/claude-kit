# yubikey-otp-guard

A `UserPromptSubmit` hook that refuses a prompt holding a YubiKey one-time code: the 44 modhex characters a key touch types. A stray touch, or a password typed into the wrong window just before one, never reaches the model.

The prompt is blocked with a note to change any password typed before the code, and the note doesn't repeat the prompt. The hook needs only `sed` and `grep`. On an error of its own, it lets the prompt through.

**It doesn't keep the prompt off your disk.** Claude Code can still save a refused prompt in local files, such as the session transcript and your prompt history. See [Plaintext storage](https://code.claude.com/docs/en/claude-directory.md#plaintext-storage) and [Clear local data](https://code.claude.com/docs/en/claude-directory.md#clear-local-data) to limit or remove them.

```
/plugin install yubikey-otp-guard@claude-kit
```
