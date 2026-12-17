# Game day worksheet (D19)

One sheet per round. Fill it in **while** you investigate, not afterwards. Times in UTC.
This is also the input format for the RCA agent later in the course: keep the evidence concrete
(the exact query, panel, trace id, log line).

| Field | Your answer |
| --- | --- |
| Started (`gameday.sh` printed "Start the clock") | |
| First signal you noticed (what, where, when) | |
| Alert(s) that fired, channel, time | |
| Alerts that were inhibited (Alertmanager UI -> Inhibited) | |
| **Metric** evidence (dashboard -> panel, or PromQL) | |
| **Log** evidence (LogQL + the line) | |
| **Trace** evidence (trace id, the slow/failing span) | |
| **Exemplar** used? (which panel, which dot) | |
| Root cause (one sentence) | |
| Owner (app team / platform) and why | |
| Fix (command) and undo of the break | |
| Time to detect (start -> you knew something was wrong) | |
| Time to diagnose (start -> root cause) | |
| Time to resolve (start -> alerts resolved) | |
| `gameday.sh --reveal`: were you right? | |
| What would have made it faster (missing panel, alert, log field)? | |

How to investigate (drills/README.md): alert -> dashboard -> exemplar or Loki -> trace ->
slow log / error log -> `kubectl` / SQL.
