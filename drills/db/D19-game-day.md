# D19: Game day

**Owner:** whoever the evidence says.

```bash
drills/db/gameday.sh            # "Something is wrong. Start the clock."
# investigate; fill in drills/db/gameday-worksheet.md
drills/db/gameday.sh --reveal
drills/db/gameday.sh --undo
```

The pool: D01, D03, D04, D06, D07, D09, D10, D13, D15 and T4, T6. The script saves the MySQL
globals and empties the slow log first, writes the answer to `/tmp/gameday.answer`, and starts any
traffic the drill needs in the background. Work in pairs: one drives, one writes the worksheet.
How to investigate: drills/README.md ("How to investigate").
