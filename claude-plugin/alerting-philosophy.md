# Alerting philosophy

| Condition | Treatment | Reason |
|---|---|---|
| Transport PASS, CLI/front door ready | Silent health; identity only | Dark cockpit |
| Transport FAIL, process error or timeout | Warning `down`; toast on transition | Briefing is unavailable |
| Malformed doctor JSON | Warning `invalid`; toast on transition | Health cannot be established |
| Missing transport, non-PASS transport, required readiness failure | Warning `unready`; toast on transition | Briefing cannot be trusted |
| Identity unregistered; optional artifacts absent | Silent | Neither prevents reading |
| Coin absent or invalid | Caution: one dim identity-unavailable line | No unvalidated identity displayed |
| Recovery | Clear warning; one dim recovery line | Acknowledge restored path |
| Continued outage | Silent after transition | No repeated noise |
| Repeated transitions within ten minutes | Warning updates, no additional toast | Rate cap |
| Previous doctor call still pending | Silent skip | Never stack subprocesses |

The warning describes the expected effect on briefing; the lens does not disable hooks.
