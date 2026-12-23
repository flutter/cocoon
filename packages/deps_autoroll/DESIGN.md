# Flutter DEPS Autoroller Design

The DEPS autoroller (`packages/deps_autoroll`) keeps the external dependencies
of `flutter/flutter` up to date. It rolls six of the dependencies pinned in the
`DEPS` file: Skia, the Dart SDK, ICU, and three Fuchsia packages.

The autoroller automates the whole life of a roll. It finds newer upstream
revisions in Gitiles or CIPD, edits `DEPS` in a local checkout, and opens a pull
request (PR) from the bot account, `engine-flutter-autoroll`. It then reruns
flaky presubmit checks through Cocoon and hands green PRs to Cocoon's
`auto_submit` bot and the merge queue. When a roll of several dependencies
fails, the autoroller rolls each one alone, so that one failing dependency
cannot block the others.

In production, the autoroller runs as a single Cloud Run instance with an
ephemeral disk that holds the `flutter/flutter` checkout. Operators watch and
control it from the Cocoon dashboard at `/#/deps-autoroll`.

## High-Level Architecture

The autoroller is a stateless reconciliation loop, similar to a Kubernetes
controller. One pass of the loop is called a tick, and the loop sleeps 2
minutes between ticks. On each tick, the loop reads the current state of every
roll stream, decides what each stream needs next, and does it. A roll stream is
a series of roll PRs on one branch, with at most one active PR at a time.

The loop splits each tick between a Planner that only reads and an Actor that
does all the writes. Every action that the Actor takes must leave enough of a
side effect on GitHub or Cocoon for the Planner to observe it and choose the
next step on the next tick. A separate watcher sideline reports status to the
dashboard and to Cloud Run health probes, and the loop never reads anything
back from it.

![High-level architecture](doc/architecture.svg)

### Architecture Overview

The system has three layers:

1.  **Core control loop**

    *   **The loop** (`depsAutorollLoop` in `lib/loop.dart`) drives each tick.
        It asks the Planner for a plan, publishes the plan, and then passes the
        planned actions to the Actor.
    *   **The Planner** (`planDepsRollActions` in `lib/planner.dart`) is a
        read-only function. It inspects the external systems and returns a
        plan with one action for each roll stream that has work to do.
    *   **The Actor** (`DepsRollActor` in `lib/actor.dart`) carries out the
        planned actions. It is the only part that changes GitHub, Cocoon, or
        the local checkout where each roll commit is built.

2.  **Watcher sideline**

    *   **The timeline** (`DepsRollTimeline`) is an in-memory record of what
        the loop is doing, which the loop writes to and never reads from.
    *   **Updaters** receive every timeline change. The Firestore updater
        publishes status for the Cocoon dashboard, and the watchdog detects a
        stalled loop.

3.  **External systems**

    *   GitHub holds the roll PRs, their trailers, and the `master` commit
        history.
    *   Gitiles serves the `DEPS` file and upstream Git revisions, and CIPD
        serves upstream package versions.
    *   Cocoon reports presubmit results and green commits, and it reruns
        failed checks on request.
    *   Cloud Firestore stores the operator config, the published status, and
        recent events.

### Core Design Principles

1.  **Stateless Reconciliation**: The autoroller stores no roll state between
    ticks, in memory or in a database. Instead, every tick rebuilds the full
    picture from GitHub PRs, the `DEPS` file, upstream revisions, and Cocoon.
    This choice matters for two reasons:

    *   **Resilience**: A crash, a restart, or an action that stops halfway
        cannot leave stale state behind, because there is no saved state. The
        next tick reads what really happened and continues from there.
    *   **Easy human intervention**: People fix problems with the tools they
        already use. An operator can close or merge a roll PR, land a `DEPS`
        change by hand, or pause the autoroller from the dashboard. The next
        tick sees the change and plans around it, so there is no hidden state
        to reset or sync.

2.  **Planner Reads, Actor Writes**: Because the Planner has no side effects,
    every decision can be unit-tested with fakes and no network. Every write
    happens in one place, which makes the side effects easy to review.
3.  **Visible Progress**: If a stream needs action, the Actor changes GitHub or
    Cocoon in a way that the Planner can see. The next tick reads that change
    and picks a different action, so a stream never gets stuck on one step.
4.  **One-Way Reporting**: Status flows out of the loop and never back in. If
    Firestore writes fail or the dashboard breaks, rolls continue and only the
    status goes stale.
5.  **Automatic Failure Isolation**: An error on one roll stream never stops
    the others. When a roll of several dependencies fails, the autoroller
    rolls each dependency alone, so one failing dependency cannot block the
    rest.

## The Planner and the Actor

Splitting decisions from side effects keeps both halves simple. The Planner
decides what each roll stream should do next, and the Actor makes it happen.

### The Planner's Contract

The Planner follows three rules:

*   **Read-only**: The Planner never edits a PR, never starts a rerun, and
    never touches the local checkout, because every write is the Actor's job.
*   **Stateless and deterministic**: The Planner keeps nothing between ticks
    and uses no clock or randomness, so the same inputs always produce the
    same plan. All roll history comes from trailers that the autoroller writes
    at the bottom of its own PR descriptions.
*   **Fail closed**: If any read fails, the Planner throws and produces no
    plan. The loop then skips the Actor for that tick, so that the Actor never
    acts on a partial picture.

When GitHub is in an odd but valid state, the Planner logs a warning and keeps
going. For example, an open combined PR may hold a dependency that has since
turned unhealthy. The Planner still manages that PR until it merges or closes,
so one surprise cannot stall every stream.

The resulting plan holds one action for each roll stream that has work to do.
It also carries standing alerts for blocked dependencies and the facts behind
each decision, which the dashboard shows.

### The Actor's Contract

The Actor carries out the plan under one key rule. On every tick where a
stream needs action, the Actor must leave a side effect on GitHub or Cocoon
that the Planner can observe. On the next tick, the Planner reads the new
state and chooses a different action. Without this rule, a Planner with no
memory would plan the same action again and again.

| Action                 | Side effect that the Actor leaves                      | Next tick usually plans                   |
| :--------------------- | :----------------------------------------------------- | :---------------------------------------- |
| `createRollPr`         | An open roll PR with its trailers                      | `waitForPresubmit`                        |
| `rerunFailedChecks`    | A new Cocoon attempt of each failed check              | `waitForPresubmit`                        |
| `addAutosubmit`        | The `autosubmit` label and `AUTOSUBMIT_REQUESTED=true` | `waitForMerge`                            |
| `splitCombinedRoll`    | PR closed with `ABANDON_REASON=PRESUBMIT_FAILURE`      | `createRollPr` for each dependency alone  |
| `markFailedAndAbandon` | PR closed with `ABANDON_REASON=PRESUBMIT_FAILURE`      | Nothing until upstream has a new revision |
| `abandonRoll`          | PR closed with `ABANDON_REASON=CONFLICT`               | A fresh roll, or the newer open PR        |

The side effect must also say enough. The `autosubmit` label alone is not
enough, because Cocoon or the merge queue can remove it later. The Actor
therefore also writes `AUTOSUBMIT_REQUESTED=true`, which lets the Planner tell
a removed label from a label that was never added. It adds the label first and
the trailer second, so a failed label call never leaves a trailer that looks
like a removed label.

The rerun limit works the same way. The Planner counts reruns from the attempt
numbers that Cocoon reports, so each rerun moves the PR one step closer to the
limit.

The wait actions (`waitForGreenBaseCommit`, `waitForPresubmit`, and
`waitForMerge`) are the only ones that write nothing. While a stream waits,
presubmit, the merge queue, or a human changes the state instead.

To create a roll PR, the Actor resets the checkout to the base commit that the
Planner picked. It then pins the new revisions in `DEPS`, commits, pushes the
branch, and opens the PR with its trailers.

## The Watcher Sideline

The sideline lets operators and Cloud Run see what the loop is doing. Data
flows one way: the loop pushes plans, progress, and errors into the timeline,
and the timeline notifies each updater. Since the Planner and the Actor never
read the timeline, a sideline bug cannot change a roll decision.

Two updaters receive every timeline change:

*   **`FirestoreUpdater`** writes a status snapshot and a bounded log of state
    changes and alerts to Firestore. It merges bursts of updates into one
    write at a time, so that a slow Firestore never blocks a tick. Cocoon
    reads both to render its dashboard.
*   **`WatchdogUpdater`** treats every timeline change as a heartbeat. It
    reports a stall when no change arrives within its timeout, or when the
    action on one stream runs past that timeout. Waiting on presubmit, the
    merge queue, a green commit, or an operator pause never counts as a stall.
    When the watchdog reports a stall, the health probe fails, and Cloud Run
    replaces the instance.

### Operator Controls

Operator controls take a separate path into the loop. Operators change them on
the Cocoon dashboard, which saves them in Firestore. A change takes effect on
the next tick.

*   **`pause_all`**: The loop marks the timeline as paused and skips both the
    Planner and the Actor for that tick.
*   **`enabled_dependencies`**: A disabled dependency starts no new rolls, but
    the Planner still manages its open PRs until they merge or close.
*   **`skip_autosubmit`**: Green PRs stay open without the `autosubmit` label,
    so that a human can merge them.

Operators can also act on GitHub directly, because GitHub is where the roll
state lives. Merging a roll PR by hand completes the roll, and landing a
`DEPS` change by hand clears any failure recorded against the old pin. To
cancel a roll without marking its dependencies as failing, an operator adds
`ABANDON_REASON=MANUAL` to the PR description and then closes the PR.

## Core Logic of the Planner

The Planner runs three steps on every unpaused tick. It fetches its inputs,
judges each dependency and each open PR, and then plans one action per roll
stream. Two ideas come first, because every step depends on them: roll streams
and PR trailers.

### Roll Streams and PR Trailers

The Planner organizes rolls into streams, and each stream works on one PR at a
time:

*   **Combined stream** (branch `deps-roll/combined`): One PR rolls every
    healthy dependency that has an update. These updates share one presubmit
    run and one pass through the merge queue.
*   **Split streams** (branch `deps-roll/split-<dep>`): One PR rolls a single
    dependency that failed in a recent roll. Rolling it alone keeps it from
    holding back the healthy ones.

A split roll isolates a failing dependency, not a failing commit. It rolls that
one dependency to its newest upstream revision and never searches the commit
range in between.

All roll history lives on GitHub. Every roll PR description ends with a few
`KEY=VALUE` trailer lines, and these trailers are the only history that the
Planner reads:

| Trailer                | What it records                                                 |
| :--------------------- | :-------------------------------------------------------------- |
| `ROLL_TYPE`            | `COMBINED` or `SPLIT`, which names the stream                   |
| `ROLLED_DEPS`          | Each rolled dependency with its old and new revision            |
| `AUTOSUBMIT_REQUESTED` | The Actor already added the `autosubmit` label                  |
| `ABANDON_REASON`       | Why the PR closed: `PRESUBMIT_FAILURE`, `CONFLICT`, or `MANUAL` |

The autoroller writes every trailer except `ABANDON_REASON=MANUAL`. An operator
adds that one by hand before closing a PR for a reason that has nothing to do
with the roll itself.

### Step 1: Fetch and Validate

The Planner fetches the recent PRs from the bot account, open and closed, and
keeps only the ones with valid trailers. It also reads the revisions that
`DEPS` pins on `master`. If an enabled dependency is missing from the
dependency registry or from `DEPS`, the Planner throws and the tick fails.

### Step 2: Judge Health and Sort Open PRs

The Planner reads two independent facts about every dependency. Health comes
only from closed PRs and the `DEPS` file (`determineDependencyHealth`), while
rolling status comes only from open PRs. Keeping the two apart means that a
dependency's health never changes just because a PR happens to be open.

To judge health, the Planner walks the closed PRs that rolled a dependency,
newest first, until it finds the deciding PR. A PR closed with `CONFLICT` or
`MANUAL` says nothing about whether the roll works, so the walk skips it. A PR
closed by hand without `ABANDON_REASON=MANUAL` counts as a failure.

| Health                     | Deciding PR                                   | Effect                                       |
| :------------------------- | :-------------------------------------------- | :------------------------------------------- |
| `healthy`                  | None, or it merged, or `DEPS` moved past it   | Joins the next combined roll                 |
| `unhealthyNeedsIsolation`  | Failed while rolling two or more dependencies | Rolls alone in a split stream                |
| `unhealthyIsolatedFailure` | Failed while rolling only this dependency     | Rolls alone once upstream has a new revision |

For an unhealthy dependency, the same closed PRs also show which upstream
revisions already failed alone from the current pin. The Planner never retries
those revisions.

The Planner then groups open PRs by stream, using each PR's own trailers. On
each stream, the highest-numbered open PR is active, and any older one is
inactive because a newer PR has taken over its work.

### Step 3: Plan the Actions

This step works in a fixed order:

1.  **Close older PRs first**: If any stream has older open PRs, the plan
    closes all of them with `CONFLICT` and does nothing else on this tick.
    Each closed PR gets a comment that names the newer PR, and dependency
    health stays the same.
2.  **Manage every active PR**: Each active PR gets its next action from the
    table below until it merges or closes. This holds even after an operator
    disables its dependencies, and a newer upstream revision never replaces an
    open PR.
3.  **Start new rolls**: Only enabled dependencies that are in no open PR can
    start a roll. Healthy ones with an update share one new combined PR, if no
    combined PR is open. Each unhealthy one gets its own split PR when upstream
    has a revision that has not failed alone.

For an active PR, the Planner checks these cases in order, and the first match
wins:

| PR state                                         | What the autoroller does                  | Action                                        |
| :----------------------------------------------- | :---------------------------------------- | :-------------------------------------------- |
| GitHub reports a merge conflict                  | Closes with `CONFLICT`, rolls fresh later | `abandonRoll`                                 |
| Presubmit still running                          | Waits                                     | `waitForPresubmit`                            |
| Failed, reruns left                              | Reruns the failed checks through Cocoon   | `rerunFailedChecks`                           |
| Failed, no reruns left, two or more dependencies | Closes with `PRESUBMIT_FAILURE`, splits   | `splitCombinedRoll`                           |
| Failed, no reruns left, one dependency           | Closes with `PRESUBMIT_FAILURE`, alerts   | `markFailedAndAbandon`                        |
| Passed, `autosubmit` label present               | Waits for the merge queue                 | `waitForMerge`                                |
| Passed, `skip_autosubmit` on                     | Waits for a human to merge                | `waitForMerge`                                |
| Passed, label never requested                    | Adds the label, then writes the trailer   | `addAutosubmit`                               |
| Passed, label requested but now gone             | Closes as failed and alerts               | `splitCombinedRoll` or `markFailedAndAbandon` |

A PR gets at most two reruns of its failed checks, so a check must fail three
times before the Planner gives up. When the reruns run out on a PR of two or
more dependencies, the autoroller closes it without an alert. No human needs to
act yet, since the next tick rolls each of those dependencies alone. A failed
single-dependency PR closes with an alert, because that dependency is now known
to fail.

The last row covers a label that went missing after the Actor added it, for
example because Cocoon or the merge queue removed it. The Planner closes that
PR as failed, because adding the label again and again could loop forever.

Every new roll starts from a green base commit: the newest `master` commit that
passed all its postsubmit checks in Cocoon, at or after the last `DEPS` change.
Starting there keeps a red tree from looking like a broken roll, and the roll
always edits the current `DEPS` file. If no such commit is green yet, the
stream waits (`waitForGreenBaseCommit`).

A dependency that failed alone stays blocked, with a standing alert, while
upstream has nothing new to try. The alert clears once upstream offers a
revision that has not failed alone, or once `DEPS` moves.

### Life of a Roll

Across ticks, one roll stream normally moves through the Planner actions below
until its PR merges or closes. Each arrow is a change that the next tick
observes, and a stream can stay in a wait action for many ticks.

![Life of a roll](doc/roll_lifecycle.svg)

A merge conflict can close a PR from any open state, not only from
`waitForPresubmit`. After any close or merge, the stream has no open PR, and a
later tick starts a fresh roll when there is something new to roll.

Here is how the streams isolate a failing dependency. Suppose that a combined
PR rolls Skia and the Dart SDK, and its presubmit still fails after two reruns:

1.  The autoroller closes the PR with `PRESUBMIT_FAILURE` and raises no
    alert, because nobody needs to act yet.
2.  On the next tick, both dependencies read as `unhealthyNeedsIsolation`, and
    each one gets its own split PR.
3.  The Skia PR merges, so Skia reads as healthy again and returns to the
    combined stream.
4.  The Dart SDK PR fails alone. The Dart SDK now reads as
    `unhealthyIsolatedFailure`, the operator gets an alert, and the autoroller
    waits for a newer Dart SDK revision.

## Failure Handling

The autoroller is built to run without attention. Each failure below is handled
by the smallest part of the system that can handle it.

| Failure                     | What happens                                                    |
| :-------------------------- | :-------------------------------------------------------------- |
| A read fails while planning | No plan this tick, and the next tick retries                    |
| One stream's action throws  | The error is recorded on that stream, and others continue       |
| An action fails halfway     | The next tick plans from whatever state the action left         |
| Three ticks fail in a row   | The dashboard shows an alert until a tick succeeds              |
| A subprocess hangs          | Its timeout stops it, or the watchdog fails the health probe    |
| The instance restarts       | The checkout is cloned again, and the first tick rebuilds state |
| Firestore writes fail       | Rolls continue, and dashboard status goes stale                 |
