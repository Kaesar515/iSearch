# Why we made these choices

| Question | Decision | Tradeoff |
|---|---|---|
| Must the user wait for every model? | Build names separately from content | A name may appear before its contents are ready |
| How can changes appear quickly? | Use NTFS metadata and journal updates | Requires a Windows service and recovery when the journal has gaps |
| What if the user knows an exact word? | Keep word lookup alongside meaning search | The two sources may prefer different files |
| Should the app show every matching passage as a separate result? | Group by file and show evidence | Choosing the wrong first page can hide a useful match |
| Should a new ranking model become the default? | Keep it experimental | A higher average did not justify displaced successes and additional delay |
| Should the interface claim a completion percentage? | Indicate ongoing search while more results may arrive | The user sees activity without a prediction of remaining time |

See the [comparison](../evaluation/Results.md) for what changed our decisions.
