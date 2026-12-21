# How a query becomes a result

Take the query **reduce repeated data**. The filename may say *normalization.pdf* without containing any of those words.

1. **Names.** Look for fragments in the name index. A different word order or a small spelling change can still match. This path does not need a model.
2. **Words.** Look for indexed text in passages. SQLite FTS5 makes it possible to look up words without reading every document again. A scanned page can lack usable text.
3. **Meaning.** A model converts the query and previously prepared material into vectors. For unit-length vectors, the dot product measures cosine similarity. For example, a query [1, 0] scores 0.8 against [0.8, 0.6] and 0 against [0, 1]. This illustration uses two numbers for clarity. A high score signals similarity, not proof.
4. **Display.** The app combines results by path. A file can have several supporting passages. A strong result buried behind filename matches can still be hard to find.

## What decides the order?

In relevance order the app starts with filename results, then adds content hits by path. Finding the right passage in the content worker does not guarantee the same position in the combined list. A different sort, such as date, changes the display again.

The content worker combines numerical similarity with clues from the query and filename. For example, the title overlap bonus is 0.018 times the fraction of distinctive query terms present in the title. Matching two of four adds 0.009. Other rules consider acronyms and likely photo requests. These scores order candidates. They are not probabilities of correctness.

The optional Decision Maker reranker is a [lab feature](../../desktop/lib/decision_router.dart) gated by a build flag. The standard preview uses embeddings without that extra model. Language test results describe retrieval quality, not a separate rating system.

For long PDFs we evaluate the page shown first. Repeated headings, similar pages and incomplete extraction can all affect it. Sampled video frames and audio segments can miss short events.

Read [query relevance](../../desktop/lib/query_relevance.dart), [content lookup](../../desktop/lib/content_index.dart) and [result updates](../../desktop/lib/content_result_updates.dart).
