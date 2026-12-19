# claude-kit

The language of claude-kit's plugins. So far it covers the batch workflow: agents that take a project's issues from triage to merge, and the owner who answers what they can't.

## Language

### The work

**Run**:
The whole loop over the issues the owner named, over a **Milestone**, or over the **Queue**, from the first **Round** until nothing is left to build.
_Avoid_: session, job

**Scope**:
The issues a **Run** may build: the ones it was given, and what they reach.
_Avoid_: goal, backlog

**Queue**:
The open issues labeled ready for an agent or waiting for triage, which a **Run** takes when it is given nothing else.
_Avoid_: backlog

**Milestone**:
A GitHub milestone the **Owner** gives a **Run** in place of named issues. Its issues are whatever it holds as each **Round** starts, not what it held when the **Run** began.
_Avoid_: epic, release, phase

**Round**:
One batch: a set of issues triaged, built, reviewed together and shipped in one pull request.
_Avoid_: run, iteration, wave

**Triage wave**:
One helping of issues triaged together while a **Round** is being filled.
_Avoid_: wave on its own, round

**Review pass**:
One reading of a **Round**'s whole change, with the fixes for what it confirmed.
_Avoid_: round, review round

### The owner

**Owner**:
The person whose project it is, who alone answers **Escalations** and merges what the workflow may not.
_Avoid_: user, maintainer

**Escalation**:
Anything that stops for the **Owner**: a question, a task only they can do, an issue with nothing to build, an issue stuck twice, a pull request touching their paths, or a **Round** that stopped with a problem.
_Avoid_: blocker, alert

**Settled decision**:
An open choice in an issue that the workflow answered without the **Owner**.
_Avoid_: auto-decision, default

### Measuring it

**Round time**:
The time from a **Round**'s start to its end, whatever the **Owner** does after.
_Avoid_: duration, cycle time

**Lead time**:
The time from an issue's first triage to its merge, across every **Round** it was in.
_Avoid_: cycle time, round time

**Merge time**:
The time from a **Round**'s change being reviewed clean to its merge.
_Avoid_: merge speed, ship time

**Owner wait**:
Time in which work could not go on until the **Owner** acted. It is always told apart from the time the machine took.
_Avoid_: idle time, latency

**Build parallelism**:
How many issues of a **Round** were building at once.
_Avoid_: issues per wave, throughput

**Escaped defect**:
A merged issue that within 14 days is reopened, reverted, or named in a new bug issue as the cause or as a fix that didn't work.
_Avoid_: regression, missed finding

**Baseline**:
The first five **Rounds** of one workflow version that merged something, which later **Rounds** are compared with.
_Avoid_: target, benchmark

**Retro**:
A reading of past **Rounds** that names what cost the most and proposes changes for the **Owner** to approve.
_Avoid_: report, postmortem
