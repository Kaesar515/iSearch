# What the experiments showed

These are historical development measurements. They do not predict success for every user or establish a speed advantage over another app.

| Experiment | Observation | What we learned |
|---|---|---|
| Generated examples and real-folder questions | 114/120 generated, 14/30 real-folder successes | Controlled examples missed important difficulties |
| Aligning text and visual matches | Primary page in the first three improved from 12/27 to 15/27 in mixed replay | The supporting page matters even when the file is correct |
| Splitting queries | One recovery and one loss | No net gain |
| Extra ranking model | 18/27 mixed, with an earlier success displaced and added delay | Kept experimental |
| Best text match per file | 16/27 mixed and 13/30 on a separate book panel | Long documents remain difficult |

**Coverage.** A generated 1,001-page PDF returned a known marker on the last page through words and meaning. The preview rendered that page. This tests reach, not whether an unfamiliar paraphrase will rank first.

**Speed.** A Windows filename benchmark on 100,000 synthetic records with three hits measured 6.9 ms to leading results and 60.4 ms to completion at the 95th percentile over 30 warm samples per path. These measure backend lookup. They exclude UI rendering and model startup.

**Open questions.** The 90% strict target is unproven. Photo, sound and video quality need separately labeled tests. The next comparison should distinguish missing evidence from evidence that was found but placed too low. See [method](Methodology.md).
