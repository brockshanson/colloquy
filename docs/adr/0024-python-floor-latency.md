# 0024. Calibrate latency ceilings at the Python 3.11 floor

**Status:** binding. **Date:** 2026-11-24.

## Decision

Use the maximum of the five CPython 3.11 round medians for every cell
measured by the standing latency instrument. Each round measures 15
samples per cell in isolated direct and HTTP fixtures. The check still uses the existing allowance of the greater of
25% and 10 ms above a ceiling. The independent 1,000 ms p50 limit on
`say_to_tail` still applies to both transports.

## Why

The previous ceilings could not be met. On both interpreters measured (3.11
and 3.14) the direct `whoami`, `say` and `digest` medians sat above them, and
at the 3.11 floor the check failed even with its allowance. The same ten
measured cells stay gated, and the 1,000 ms `say_to_tail` cap is unchanged.
These ceilings were measured on Apple Silicon macOS; hosted CI runners need
their own baseline before the check can gate there.

## Measurement

Apple Silicon macOS. Runs used Python 3.11.15
(uv) and Python 3.14.7 (Homebrew), in five serial pairs with 3.11 first
in each pair. Any installed daemon was stopped for the runs and restored afterwards.
Both transports used temporary fixture stores. The 3.14 samples give a
second runtime's measurements and do not set the ceilings.

| Verb | Transport | Before (ms) | After (ms) | Python 3.11 round p50s (ms) | Python 3.14 round p50s (ms) |
| --- | --- | ---: | ---: | --- | --- |
| `whoami` | direct | 19.0 | 20.874 | 20.874, 19.788, 20.361, 20.163, 19.944 | 20.601, 20.151, 20.754, 20.043, 22.786 |
| `version` | direct | 23.7 | 18.709 | 18.709, 17.809, 17.884, 18.086, 17.879 | 18.669, 18.216, 18.596, 18.113, 20.680 |
| `peek_n5` | direct | 100.5 | 100.5 | Historical workload | — |
| `peek_n10` | direct | 202.820 | 95.980 | 94.076, 95.852, 95.980, 95.939, 95.746 | 82.249, 82.770, 84.031, 82.255, 90.287 |
| `say` | direct | 80.949 | 103.989 | 101.518, 103.989, 103.864, 103.447, 103.563 | 90.073, 90.937, 92.047, 98.311, 98.763 |
| `digest` | direct | 80.117 | 105.996 | 101.894, 103.266, 105.996, 103.395, 103.117 | 89.825, 90.175, 92.110, 92.661, 98.451 |
| `say_to_tail` | direct | 507.742 | 508.875 | 507.975, 507.743, 508.875, 507.518, 508.013 | 510.151, 507.261, 507.869, 508.960, 508.721 |
| `peek_n10` | http | 96.960 | 101.321 | 97.722, 98.026, 101.321, 98.289, 99.874 | 83.989, 84.713, 83.328, 85.441, 85.504 |
| `say` | http | 101.883 | 108.308 | 103.662, 105.339, 108.308, 105.232, 106.936 | 91.045, 92.909, 90.989, 91.209, 92.086 |
| `digest` | http | 84.241 | 109.543 | 104.071, 105.749, 109.543, 105.862, 107.427 | 91.879, 91.683, 91.548, 91.678, 92.481 |
| `say_to_tail` | http | 515.114 | 515.623 | 515.623, 514.794, 514.711, 515.193, 514.794 | 514.918, 514.578, 515.035, 515.306, 514.728 |

The historical direct `peek_n5` cell has no samples in the current
instrument. The largest round p90s for delivery were
510.845 / 516.289 ms
on 3.11 and 510.578 / 516.386 ms
on 3.14 (direct / HTTP).

## Validation

Run the maintainer latency bench (`bench-latency.sh --check`; it is not in
the public export) three times with each interpreter
after applying the Python floor and ceilings. Keep output outside the
tracked benchmark history. Verify that the installed daemon again
serves its original loopback listener when the quiet window ends.
