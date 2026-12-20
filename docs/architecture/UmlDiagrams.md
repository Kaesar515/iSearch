# Search design

These views omit platform callbacks and error handling to make the main decisions visible.

## Class relationships

```mermaid
classDiagram
 class SearchSpec
 class SearchResults
 class IndexWorker
 class MetadataSession
 class ContentIndex
 class SearchWindow
 SearchWindow ..> SearchSpec : creates
 SearchWindow ..> IndexWorker : requests names
 IndexWorker ..> MetadataSession : manages via worker
 MetadataSession ..> SearchResults : returns
 ContentIndex ..> SearchSpec : applies filters
```

## Building the index

```mermaid
sequenceDiagram
 actor User
 User->>Desktop: Choose locations
 Desktop->>Worker: Save scope
 Worker->>Service: Request NTFS records
 Service-->>Worker: Metadata batches
 Worker->>Catalog: Save eligible names and checkpoint
 opt Content enabled
 Desktop->>Content: Prepare eligible files
 Content->>Content: Extract, encode and save evidence
 end
 Worker->>Service: Request changes since checkpoint
```

## Searching

```mermaid
sequenceDiagram
 actor User
 User->>Desktop: Type a query
 par Names
 Desktop->>Catalog: Search names
 Catalog-->>Desktop: Early matches
 and Eligible contents
 Desktop->>Content: Look up words
 Content-->>Desktop: Matching passages
 opt Smart search
 Desktop->>Content: Compare meaning
 Content-->>Desktop: More evidence
 end
 end
 Desktop-->>User: Show final results or partial status
 User->>Desktop: Select a file
 Desktop->>Desktop: Recheck access before preview
```

## Index lifecycle

```mermaid
stateDiagram-v2
 [*] --> Setup
 Setup --> Preparing: Save locations
 Preparing --> Watching: Snapshot complete
 Watching --> Updating: Changes arrive
 Updating --> Watching: Checkpoint saved
 Watching --> Paused: Pause
 Paused --> Updating: Resume
 Updating --> Recovering: Journal gap
 Recovering --> Preparing: Refresh affected scope
```
