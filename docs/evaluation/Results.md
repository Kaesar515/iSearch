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

## Indexed lookup on Windows

How quickly can an already open index return one known file? Both engines found the single expected result in every measured trial. Lower times are better.

| Task | Engine | Correct | Median | 95th percentile |
|---|---|---:|---:|---:|
| Full filename | iSearch | 30/30 | 1.99 ms | 2.73 ms |
| Full filename | Windows Search | 30/30 | 7.98 ms | 8.89 ms |
| Unique word | iSearch | 30/30 | 0.59 ms | 0.99 ms |
| Unique word | Windows Search | 30/30 | 7.98 ms | 9.77 ms |

We generated 1,000 local text files numbered 0001 through 1000. Each file such as `sample0001.txt` held one line such as `benchmark marker0001`. Both indexes covered the folder. For each task we queried IDs 1 + 31 × i for i from 0 to 31, discarded two warmups and took sorted readings 15 and 29. Each query used a different target.

Windows ran first. PowerShell timed ADO Execute through GetRows on SYSTEMINDEX scoped to the folder, using System.FileName equality or CONTAINS on System.Search.Contents. Dart timed MetadataSession.search or ContentIndex.search with no query vector, through the single returned path. We seeded one passage per file directly with a placeholder vector and accepted all synthetic files as current. This bypasses extraction, live file validation and embedding. Windows used its system catalog and provider. iSearch used isolated SQLite indexes in process. Provider overhead and catalog size can affect this difference.

These timings cover warm lookup only. They cannot establish how fast File Explorer or PyCharm displays results. A separate comparison would need visible timings, alternating order and both first and repeat searches. We tested meaning search independently because these literal queries do not measure it.

## Searching across languages

A historical CPU test used a generated library of 24 documents and the local assistant interface. Each question needed both the correct file and the designated page or text range. The same 23 questions succeeded at rank one and within three.

| Group | Correct first result |
|---|---:|
| English queries | 8/8 |
| German queries | 8/8 |
| Arabic queries | 7/8 |
| All meaning queries | 23/24 |

Of these same questions, 12/12 cross-language and 11/12 same-language cases succeeded. Six filename and six phrase controls also returned the intended result first. These small groups cannot establish general language accuracy. The first meaning request took 3,882 ms. The median for the next 23 distinct queries was 341 ms. Startup is a possible contributor, but the queries also changed.

## Why the page can be wrong

In a separate offline text replay, 24/30 questions placed the expected book in the first three files. Only 13/30 also showed the designated page. That leaves **11 page-selection misses and 6 file misses**. A file-only score hides the larger problem.

In one measured book case, the wrong page scored 0.80652 on similarity alone. The best accepted page reached only 0.76848 even with the maximum tested bonus. That rule could not close the gap. This does not explain every miss.

| Symptom | What to check | Possible next experiment |
|---|---|---|
| A passage is missing | Compare the original page with extracted text and page boundaries | Measure extraction coverage before changing ranking |
| A related page wins | Inspect nearby headings and repeated vocabulary | Compare passage-only vectors against passages with section titles on unseen books |
| A good hit moves down | Compare the worker rank with the visible rank after merging filenames | Test merging by rank while protecting exact filename hits |
| A brief video moment is missed | Check whether any sampled frame covers it | Test denser sampling around scene changes and measure extra indexing time |

These are proposed tests. The 90% strict target remains unproven. Photo, sound and video quality need separately labeled tests.
