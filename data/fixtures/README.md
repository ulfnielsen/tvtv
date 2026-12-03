# TVTV test fixtures

`synthetic-grid.vtx` has 46 rows (`id` 0–45, `name` `row_0`–`row_45`) and contains no external data. To recreate it from the repository root:

```bash
scratch=$(mktemp -d)
duckdb :memory: -c "COPY (SELECT range AS id, 'row_' || range AS name FROM range(46)) TO '$scratch/grid.parquet' (FORMAT PARQUET)"
cargo run --locked --release --manifest-path rust/tvtv-vortex/Cargo.toml \
    --example parquet_to_vtx -- "$scratch/grid.parquet" data/fixtures/synthetic-grid.vtx
rm -rf "$scratch"
```

`derive-parquet-column-labels.parquet` is the Derive authoring example used to test Arrow field labels in a Parquet footer.
