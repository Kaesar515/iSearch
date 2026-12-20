# What a successful search looks like

| Requirement | Acceptance check |
|---|---|
| Find by name | Reverse two distinctive name fragments and check that both orders find the same file |
| Search contents independently | Restrict content preparation to a subfolder. Names outside it remain searchable within the chosen search locations |
| Keep the user informed | Delay meaning results. Earlier matches remain usable and an empty search does not appear finished |
| Inspect evidence | A matching PDF page opens in preview when available. A missing preview leaves the file action usable |
| Respect access | Exclude a folder and verify that neither results nor assistant requests expose its contents |
| Keep work local | With the assistant disabled, search already prepared files without a cloud inference service |

Our quality target is the correct file and supporting page in the top three for at least 90% of a representative test set. This remains a goal. See [measurements](../evaluation/Results.md).
