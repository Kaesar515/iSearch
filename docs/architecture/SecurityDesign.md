# Access and privacy

**Choose a narrow scope first.** A whole drive can include sensitive material. Hidden files, excluded locations and operating-system access checks affect what appears.

| Boundary | What to know |
|---|---|
| Windows service | Setup can request administrator approval. The service reads NTFS metadata. The desktop app handles content preparation separately |
| Local storage | Names, extracted passages, embeddings and optional history can reveal private information. Protect the Windows account and backups |
| Preview | File permissions or contents may change after indexing. Recheck access and reject stale preview data |
| Assistant | An enabled share allows an external client to query the permitted scope. Excerpts can contain personal information. Choose a narrow folder and revoke access when finished |

Keep connection files, logs and index databases out of public issues. Revoking a share stops future access through it. It cannot retrieve information already sent. Treat retrieved text as untrusted input to an assistant.

Review [access policy](../../desktop/lib/windows_files.dart) and [sharing tests](../../desktop/test/mcp_share_test.dart).
