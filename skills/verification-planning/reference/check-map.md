# Check map

A project's **check map** is `docs/check-map.md`: the one place that says which check can fail on
which change, what it costs, and how to read its failure. Briefs, integration runs and release
gates select from it, so the same evidence is gathered once.

## Format

The first Markdown table whose header has `id` and `command` columns is the map. Prose around it
is free. Escape a pipe inside a cell as `\|`.

| id | command | kind | minutes | triggers | tier | load |
|---|---|---|---|---|---|---|
| unit | `npm test` | functional | 3 | `*` | slice | |
| api-contract | `npm run test:contract` | functional | 4 | `api/**`, `schema/**` | slice | |
| e2e-checkout | `npx playwright test e2e/checkout.spec.ts` | mixed | 12 | `web/src/checkout/**`, `api/orders/**` | integration | 8 |
| latency | `k6 run load/api.js` | timing | 20 | `api/**`, `db/migrations/**` | integration | 4 |
| device-smoke | `./scripts/device-smoke.sh` | functional | 30 | `*` | gate | |

- **id**: short unique name, used by `--only` and in reports.
- **command**: run from the repository root through the shell. Values that differ per run (a
  server URL, a port) come from environment variables the caller passes with `--env`.
- **kind**:
  - `functional`: passes or fails on behaviour.
  - `timing`: passes or fails on a time, rate or frame budget.
  - `mixed`: has both kinds of assertion. Exits `75` when every failed assertion is a timing one,
    and any other non-zero code for a functional failure. When a mixed check cannot tell the two
    apart yet, make it do so: that is the verification affordance this map needs.
- **minutes**: typical wall time on a quiet machine, for budgeting.
- **triggers**: comma-separated path globs relative to the repository root (`*` any segment,
  `**` any depth, a trailing `/` a whole folder, a bare `*` any change). Name the paths whose change
  can make the check fail, including its own test files and fixtures.
- **tier**: the earliest level allowed to run the row.
- **load**: the highest 1-minute load average at which a timing result counts. Blank means no
  limit.

## Tiers

| Row tier | In a slice | At integration | At a gate |
|---|---|---|---|
| `slice` | when triggered | when triggered | always |
| `integration` | never | when triggered | always |
| `gate` | never | never | always |

- **Slice**: a delegated or parallel unit of work. Its acceptance checks are the `slice` rows its
  changed paths trigger, plus the build. The orchestrator owns the other tiers.
- **Integration**: the merged branch of one wave, checked once after every slice is in. The base
  is the commit the wave started from.
- **Gate**: a release, milestone or acceptance review. Every row runs, whatever changed.

Put a check in `slice` when it is cheap and deterministic, in `integration` when it is slow, needs
the whole system, or measures time, and in `gate` when it needs people, devices or hours.

## Failure kinds

`checkmap.py run` gives each result a verdict from the row's kind and exit code:

| Verdict | Meaning | Next step |
|---|---|---|
| `pass` | Exit 0. | None. |
| `functional` | A functional row failed, or a mixed row failed with a code other than 75. | A defect in the product or in the check. Find the cause. |
| `timing` | A timing row failed, or a mixed row exited 75, with the load within the limit. | A real budget miss. Profile it. |
| `invalid-load` | Same as `timing`, but the load was over the limit at start or end. The runner reruns it once when the load drops. | Report the row as unmeasured, with both loads. |

Load explains a `timing` result only: a functional failure on a busy host still has a cause in
the product or in the check. A worker report gives the verdict and the load for every failure.

## Scripts

`scripts/checkmap.py` in this skill works in any git repository. It reads `docs/check-map.md`
unless `--map` names another file.

```bash
# What a slice must run, given what it changed since its base
python3 <skill>/scripts/checkmap.py plan --tier slice --base origin/main

# Run the integration selection once on the merged branch
python3 <skill>/scripts/checkmap.py run --tier integration --base <wave-base> \
  --env BASE_URL=http://127.0.0.1:4100 --out .scratch/checks
```

- `plan` prints the selected rows with the changed path that triggered each, and the skipped rows
  with the reason. `--format ids` prints a comma-separated list for a brief, and `--format json`
  prints the full selection.
- `run` runs the selected rows one after another. Before a row with a `load` limit, it waits up to
  `--max-wait` minutes (default 30) for the load to drop. It writes one log per row plus
  `summary.md` and `summary.json`. It exits `0` when everything passed, `1` on any functional
  failure, and `75` when the only failures are timing or invalid-load.
- The changed paths are `git diff <base>...HEAD` plus uncommitted and untracked files. Pass
  `--paths` to give them directly.
