# How the pieces fit together

```mermaid
flowchart TB
 UI[Flutter desktop] --> I[Filename worker]
 I --> S[Windows NTFS service]
 S --> V[Volume metadata and change journal]
 I --> N[(Name index)]
 UI --> C[Content worker]
 C --> D[PDF and media decoders]
 C --> M[Local embedding runtimes]
 C --> T[(Content index)]
 A[Optional assistant] --> B[Scoped MCP bridge]
 B --> UI
```

The Windows service reads filesystem metadata. The user application maintains the searchable catalog. Content processing runs separately so names can be useful before expensive preparation finishes.

Start with [the desktop shell](../../desktop/lib/main.dart), [filename worker](../../desktop/lib/index_worker.dart) and [content worker](../../desktop/lib/content_worker.dart). The [native reader](../../desktop/windows/runner/ntfs_reader.cpp) handles NTFS access. The [assistant bridge](../../desktop/tool/isearch_mcp.dart) is optional.

If the service stops, saved names can become stale. If models are missing, name search remains the starting point. Neither state proves that a file does not exist.
