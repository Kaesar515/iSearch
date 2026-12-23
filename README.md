<img src="assets/layers.svg" width="88" alt="iSearch layers icon">

# iSearch

Find a file on your Windows PC even when you forget its name.

Try **database normalization**. A filename can appear first, followed by passages from a lecture PDF. Select a result to inspect the page before opening the file. If you remember a picture instead, try **a castle beside a river** in Images.

| Choose | When you remember |
|---|---|
| Filename | Part of a name, even with words in a different order |
| Words | A name or words inside an indexed document |
| Smart search | The idea, scene or sound, when local models are available |

**Windows x64 preview · 1.3.0-rc.4** · [Windows installer](https://github.com/Kaesar515/iSearch/releases/tag/v1.3.0-rc.4) · [Build on Windows](docs/engineering/BuildGuide.md) · [See the results](docs/evaluation/Results.md)

## Where iSearch helps

- **You remember pieces of a filename.** Try `river castle` to find `castle_river.jpg`. The app looks up names in a local index instead of walking every folder each time.
- **You remember an idea.** Smart search uses local AI (EmbeddingGemma 2) to compare your description with prepared content. Try `reducing duplicate data` for a lesson on normalization. The app returns files and evidence you can inspect.
- **You remember the topic in another language.** We tested English, German and Arabic, including queries in a different language from the document. See the [language tests and misses](docs/evaluation/Results.md#searching-across-languages).

## iSearch vs. Windows Search

Both engines found the correct file **60 out of 60 times** in the same folder of 1,000 generated text files. Each search targeted a different name or word. Lower times are better.

| Search task | iSearch median | Windows Search median | iSearch speedup | Correct per engine |
|---|---:|---:|---:|---:|
| Find a file by its full name | **1.99 ms** | 7.98 ms | **4.0×** | 30/30 |
| Find a unique word inside a file | **0.59 ms** | 7.98 ms | **13.6×** | 30/30 |

We timed warm lookups after indexing. iSearch queried a local SQLite index directly. Windows Search used its system catalog through the Windows Search API. These figures exclude screen rendering and AI search. Ratios use unrounded timings. [Test setup and 95th percentile results](docs/evaluation/Results.md#indexed-lookup-on-windows)

## Finding the right page

In a historical test with 30 book questions, the correct book appeared in the first three results 24 times. The correct book with the right page appeared only 13 times. [Why the page can be wrong](docs/evaluation/Results.md#why-the-page-can-be-wrong)

## Getting started

**RC-04 Windows preview.** To update a standard installation, close iSearch and run the new installer directly. Your indexes and settings stay in place. Uninstalling first will erase prepared data once RC-04 is installed.

**Removing RC-04.** Windows will ask before removing the program, its indexing service and recognized search data across standard local profiles. The cleanup helper never uses your indexed locations as deletion targets. It leaves unfamiliar files, links and busy databases alone. If a folder cannot be cleaned safely, setup reports it. Custom development profiles stay separate.

**Before installing.** Setup requires administrator permission. This preview is unsigned. Upgrade and removal tests used simulated services. Live Windows service checks remain open.

Choose **Full** for local AI with CPU support and Vulkan acceleration for text embeddings on compatible GPUs. Settings → Performance shows which processor handled the work. **Compact** installs filename search only. CUDA is available separately for developer builds. [Hardware details](docs/engineering/BuildGuide.md#processing-devices)

1. Choose drives or folders. Exclude anything you want to keep out of search.
2. Start with names. Preparing document and media contents takes longer. You can choose a smaller set for this step.
3. Switch between List, Table and Grid. Use the preview to check the match, open its folder or copy its path.

Files are processed locally. The optional assistant bridge can share results outside the app when you enable it. [What can leave the PC?](docs/architecture/SecurityDesign.md)

## How it works

```mermaid
flowchart LR
  Q[One search box] --> N[File names]
  Q --> W[Document words]
  Q --> M[Meaning]
  N --> R[Results]
  W --> R
  M --> R
  R --> P[Inspect a page or frame]
```

The engineering question was simple. Can we put the right file **and the right page** in the first three results? Real documents proved harder than generated examples. We publish the [test method](docs/evaluation/Methodology.md) and [measured limits](docs/evaluation/Results.md) so you can judge the tradeoffs.

- **Product** · [Use cases](docs/analysis/UseCases.md) · [Requirements](docs/analysis/Requirements.md) · [Domain model](docs/analysis/DomainModel.md)
- **Design** · [Architecture](docs/architecture/SystemArchitecture.md) · [UML](docs/architecture/UmlDiagrams.md) · [Database](docs/architecture/DatabaseDesign.md)
- **Engineering** · [Search algorithms](docs/architecture/SearchAlgorithms.md) · [Design decisions](docs/architecture/DecisionRegister.md)

## License

Original project code and documentation are available under [PolyForm Noncommercial 1.0.0](LICENSE). Personal study, hobbies and noncommercial research are welcome. Commercial use outside the license requires separate permission. Contact the repository owner to discuss paid terms. The license grants specific institutions broader permissions. Dependencies and model weights have their own terms.
