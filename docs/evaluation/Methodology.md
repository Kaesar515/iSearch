# How we evaluate a search

**Question.** Does a person see the right file and supporting page in the first three results?

Before running a comparison, freeze the file versions, permissions, query set, expected evidence and model settings. Record indexing coverage. A query with missing evidence is a user-visible miss. Flag it separately so it does not get mistaken for a ranking error.

1. Label acceptable files and pages before viewing results. Keep paraphrases of the same question together when splitting development and held-out examples.
2. Run the same queries with one change at a time. Compare distinct file ranks and the primary page shown for each file.
3. Count a strict success only if an accepted file appears at rank 1–3 with an accepted primary page. Report file-only hits separately. For example, the right book at rank two with the wrong page is a file hit and a strict miss.
4. Divide successes by all eligible questions. Show the fraction and list both gains and losses. Keep timeouts in the denominator.
5. Separate cold launches, warm distinct searches and repeats. Record first useful result and final response time. A fast first row may be irrelevant.

This is the comparison protocol for future runs. Historical panels used different criteria. Their counts cannot be combined. Private source documents and queries are excluded from this repository.
