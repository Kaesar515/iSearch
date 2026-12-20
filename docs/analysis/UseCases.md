# Who uses iSearch?

```mermaid
flowchart LR
 U[PC user] --> A([Choose locations])
 U --> B([Find by name or meaning])
 U --> C([Check a page or frame])
 U --> D([Grant or revoke access])
 E[External assistant] --> F([Search shared locations])
 F -. requires permission .-> D
```

**Find a lecture.** A student types a concept, narrows results to documents and checks the highlighted passage. If the PDF has no usable text, word search can miss it. Visual search may still provide evidence.

**Find a photo.** A user describes a scene and switches to Grid. If the folder has only been indexed by name, they can enable content preparation for that folder.

**Ask an assistant.** A user chooses a scope and whether excerpts may be shared. When the share ends, further fetches should fail. Previously shared text may still exist in the assistant's history.
