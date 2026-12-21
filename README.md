<img src="assets/layers.svg" width="88" alt="iSearch layers icon">

# iSearch

Find a file on your Windows PC even when you forget its name.

Try **database normalization**. A filename can appear first, followed by passages from a lecture PDF. Select a result to inspect the page before opening the file. If you remember a picture instead, try **a castle beside a river** in Images.

| Choose | When you remember |
|---|---|
| Filename | Part of a name, even with words in a different order |
| Words | A name or words inside an indexed document |
| Smart search | The idea, scene or sound, when local models are available |

**Windows x64 preview · 1.3.0-rc.2** · [Windows installer](https://github.com/Kaesar515/iSearch/releases/tag/v1.3.0-rc.2) · [Build on Windows](docs/engineering/BuildGuide.md) · [See the results](docs/evaluation/Results.md)

## Getting started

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
