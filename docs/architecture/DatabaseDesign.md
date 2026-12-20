# What is saved?

The app maintains separate SQLite data for names and prepared contents. This simplified relationship diagram shows the main records. It omits auxiliary tables and indexes.

```mermaid
erDiagram
 SCOPE ||--o{ SCOPE_ENTRY : includes
 FILE_ENTRY ||--o{ SCOPE_ENTRY : belongs
 DOCUMENT ||--o{ PASSAGE : contains
 PASSAGE ||--o| CUDA_VECTOR : accelerates
```

The mapping between scopes and file entries lets two locations cover the same path. A journal checkpoint tells the worker where to resume. Content records reference files by path and revision information. A deleted document removes its dependent passages.

Each passage stores a range and body. A full-text index supports word lookup. Numeric vectors support similarity search. An indexed filename alone says nothing about content coverage.

See [metadata schema](../../desktop/lib/metadata.dart) and [content schema](../../desktop/lib/content_index.dart).
