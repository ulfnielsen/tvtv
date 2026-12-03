# Parquet column labels in Quick Look

Show the descriptive labels beneath column names in Finder’s Quick Look, just as the app does for labeled Parquet files. Leave unlabeled files, column names, the preview row limit, other formats, and the app unchanged.

**Approach:** Extend `FilePreview.Column` with optional label metadata and attach labels by column name using the existing `ParquetColumnLabels` footer reader. Pass the labels to the shared grid header keyed by source column index. This keeps reads off the main thread and avoids separate parsing or drawing in the extension. Reusing the full app’s open path would couple the read-only preview to the app’s session and view setup without adding any information.

Verify with the existing labeled Parquet fixture and the native preview harness. Files without readable labels should still preview normally. No changes to signing, sandboxing, or file associations.
