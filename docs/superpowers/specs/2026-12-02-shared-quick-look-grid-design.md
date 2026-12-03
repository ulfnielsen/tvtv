# Share TVTV’s grid with Quick Look

Finder should use the same optimized AppKit grid, header, row drawing and column layout as the main app. Keep the app’s DuckDB paging unchanged. In Finder, adapt the existing bounded `FilePreview` to the grid's row-source interface; show only its loaded prefix and retain its count/truncation footer. Hide header controls and the minimap, and keep editing off. Do not add a second table renderer or pull the app’s SQL/editor state into the extension.

The native standalone table proved Finder scrolling without WebKit, but styling it to resemble the app still duplicates rendering and drops the app’s horizontal drawing optimization. Sharing the existing view with a different row source is the chosen approach. Dataset-JSON loading and release are separate.
