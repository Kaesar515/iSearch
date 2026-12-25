<img src="assets/layers.svg" width="88" alt="iSearch layers icon">

# iSearch

[Contact / Kontakt](https://aliajib.com/#contact) · [Impressum](https://aliajib.com/impressum) · [Privacy / Datenschutz](docs/legal/Privacy.txt) · [Security](SECURITY.md)

Find a file on your Windows PC even when you forget its name.

Try **database normalization**. A filename can appear first, followed by passages from a lecture PDF. Select a result to inspect the page before opening the file. If you remember a picture instead, try **a castle beside a river** in Images.

| Choose | When you remember |
|---|---|
| Filename | Part of a name, even with words in a different order |
| Words | A name or words inside an indexed document |
| Smart search | The idea, scene or sound, when local models are available |

**Windows x64 preview · 1.3.0-rc.7** · [Windows installer](https://github.com/Kaesar515/iSearch/releases/tag/v1.3.0-rc.7) · [Build on Windows](docs/engineering/BuildGuide.md) · [See the results](docs/evaluation/Results.md)

## Watch a real search

Press play for a **2:01 demo at normal speed**. The project author searched a folder containing about **30 GB** of material.

https://github.com/user-attachments/assets/bb4d5e11-90f0-4a3b-8f90-42edd28f2c92

[Download the original recording (MP4, 122 MiB)](https://github.com/Kaesar515/iSearch/releases/download/v1.3.0-rc.4/isearch-demo.mp4) for the clearest text. The preview keeps the original 1918 × 1026 frame size and uses extra compression. The recording shows the author's local build, which may differ from the Windows preview.

### What was searchable in that folder?

| Type | Detected | Searchable by words | Searchable by meaning |
|---|---:|---:|---:|
| Documents | 707 | 629 | 668 |
| Photos | 1,529 | — | 1,508 |
| Recordings | 3 | — | 3 |
| Videos | 91 | — | 91 |
| **Total** | **2,330** | **629 documents** | **2,270 (97.4%)** |

**Coverage measures how much was indexed.** It does not tell you how often a search returns the right answer. All 330,992 extracted passages were ready for meaning search, yet 60 detected items were still unavailable to meaning search. A scanned PDF can be searchable as a page image even when it has no searchable words.

<details>
<summary>See the indexing screen and preparation details</summary>

![Index status for the demo folder, showing 39 image-only PDFs, 2 empty documents and 37 documents with preparation errors](assets/index-coverage.png)

The document diagnostics describe the files already counted above. A dash means the screen did not report word coverage for that type.

</details>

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

**Updating to RC7.** Close iSearch in every Windows account and run Setup directly. It checks the existing installation folder, including supported custom locations on local drives. Keep the existing installation in place to preserve your settings and prepared index.

**Removing iSearch.** Windows will ask before removing the program, its indexing service and recognized search data across standard local profiles. The cleanup helper never uses your indexed locations as deletion targets. It leaves unfamiliar files, links and busy databases alone. If a folder cannot be cleaned safely, setup reports it. Custom development profiles stay separate.

**Before installing.** Setup requires administrator permission. This preview is unsigned. Upgrade and removal tests used simulated services. Live Windows service checks remain open.

Choose **Full** for local AI with CPU support and Vulkan acceleration for text embeddings on compatible GPUs. Settings → Performance shows which processor handled the work. **Compact** installs filename search only. CUDA is available separately for developer builds. [Hardware details](docs/engineering/BuildGuide.md#processing-devices)

1. Choose drives or folders. Exclude anything you want to keep out of search.
2. Start with names. Preparing document and media contents takes longer. You can choose a smaller set for this step.
3. Switch between List, Table and Grid. Use the preview to check the match, open its folder or copy its path.

Files are processed locally. The optional assistant bridge can share results outside the app when you enable it. [What can leave the PC?](docs/architecture/SecurityDesign.md)

## Search from an AI assistant

A compatible desktop assistant can use **Model Context Protocol (MCP)** to search your local index. For example, ask it to find the lecture that explains database normalization and return the filename and page. Open the source in iSearch to check the match.

1. Open **Settings → AI integrations → Connect an AI assistant → Set up**. Choose a folder you are comfortable sharing. Leave excerpts off unless the assistant needs text.
2. Select **Start sharing**, then **Copy connection path**. In a client that supports local MCP over standard input and output, use `ISearchMcp.exe` from the installation folder as the command. Pass the copied connection file path as its single argument. Keep iSearch open.
3. Choose **Stop sharing** when finished. Sessions expire after one hour at most. Use a fresh connection path for a new session.

**Keep the connection file private.** It contains an access token. A cloud assistant may send filenames, match locations and any enabled excerpts to its provider. Revoking access cannot take back data already sent. Never paste the connection file into a chat or issue. [Sharing and security](docs/architecture/SecurityDesign.md)

## How it works

The service tracks file changes. The desktop app prepares content separately, so you can find filenames while document and media indexing continues.

```mermaid
flowchart TB
  subgraph prep["On your PC · background indexing"]
    F["Selected locations"] --> S["Windows service · NTFS changes"]
    S --> N["Filename index"]
    N --> C["Optional content preparation"]
    C --> W["Document words"]
    C --> M["Local AI · text, images and media"]
  end
  subgraph query["When you search"]
    Q["One search box"] --> R["Look up matches for the chosen mode"]
    R --> P["Rank and group by file"]
    P --> V["Preview the page, passage or media"]
  end
  N --> R
  W --> R
  M --> R
```

**Filename** checks names. **Words** adds indexed text. **Smart search** can also compare meaning. A result can arrive before all three searches finish.

The engineering question was simple. Can we put the right file **and the right page** in the first three results? Real documents proved harder than generated examples. We publish the [test method](docs/evaluation/Methodology.md) and [measured limits](docs/evaluation/Results.md) so you can judge the tradeoffs.

- **Product** · [Use cases](docs/analysis/UseCases.md) · [Requirements](docs/analysis/Requirements.md) · [Domain model](docs/analysis/DomainModel.md)
- **Design** · [Architecture](docs/architecture/SystemArchitecture.md) · [UML](docs/architecture/UmlDiagrams.md) · [Database](docs/architecture/DatabaseDesign.md)
- **Engineering** · [Search algorithms](docs/architecture/SearchAlgorithms.md) · [Design decisions](docs/architecture/DecisionRegister.md)

## Help and privacy

iSearch is a free, independent Windows project maintained by [Ali Ajib](https://aliajib.com/impressum). The source is available for noncommercial use under the license below.

- For general questions and bugs, use [public GitHub Issues](https://github.com/Kaesar515/iSearch/issues). Leave out personal details, file paths and raw logs.
- For private questions or privacy requests, [contact me on my website](https://aliajib.com/#contact). Mention iSearch and read the [website privacy notice](https://aliajib.com/privacy).
- For a suspected security issue, [report it privately](https://github.com/Kaesar515/iSearch/security/advisories/new).

## Terms and privacy

Read the [installation terms and full license](docs/legal/Terms.txt) and [privacy notice](docs/legal/Privacy.txt) in English or German. RC7 Setup requires interactive acceptance before installation or upgrade. It cannot run silently. The earlier RC4 download retains its original license screen. Assistant sharing remains a separate choice.

## License

Original project code and documentation are available under [PolyForm Noncommercial 1.0.0](LICENSE). Personal study, hobbies and noncommercial research are welcome. The license grants specific institutions broader permissions. Dependencies and model weights have their own terms.
