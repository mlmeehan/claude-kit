# Round records live in files, not in the telemetry store

Tuning the batch workflow needs each round's full record for months, including the wording of the questions it put to the owner. Claude Code deletes its own transcripts and run files after 30 days by default, and a log store such as Loki is a poor source of truth for this: it can refuse records more than a few days old (so past rounds can't be imported), may not be able to correct or delete one, and limits how far back one query reads. So each round's record is a file in the project's state folder, copied to an S3 bucket when one is set, and the telemetry collector gets a copy of the numbers only.

## Consequences

- The wording of questions, findings and decisions stays in the state folder and the project's own bucket. It never goes to the collector or to GitHub.
- The collector can lose or lack a round without the record being wrong. Imported rounds are never sent to it.
- Claude Code's run files are undocumented, so a compressed copy of the files each record was worked out from is kept beside it. A measure thought of later can then be worked out for past rounds too. Those copies hold whole agent transcripts, code and command output included, so they stay on the computer that ran the round: the bucket gets only the record and its escalations.
- A record holds raw token counts, never a price. Claude Code's own telemetry carries each request's cost under its agent id.
