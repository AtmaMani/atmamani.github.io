---
date: 2026-12-13
slug: clickhouse-in-practice
categories:
    - databases
    - architecture
    - clickhouse
    - time-series
    - geospatial
---
# ClickHouse in practice: my experiments with analytical processing on fast-moving big data

A while ago, I had the opportunity, and the need, to work with large-scale numerical data (such as global weather forecasts) that were not only voluminous but also frequently changing. The challenge was to ingest and store a continuous stream of gridded weather forecasts, and to query it by variable, by location, by time, or all of the above. The database of choice was [ClickHouse](https://clickhouse.com/clickhouse). It is a very powerful analytical database, but not without its own set of caveats and quirks. In this post, I give the lay of the land for this type of database, a little history, a look under the hood, and then the lessons from practice - patterns and anti-patterns.

<!-- more -->

> ClickHouse is designed to ingest your data off a firehose. However, deciding which of those rows is *the* answer to your query remains partly your job.

## The lay of the land
Database types are often defined by what they optimize for and what they trade off. A transactional (OLTP) database is designed for transactions, consistency and small, low-latency atomic writes. You can model your business logic through relationships, establish constraints to protect business rules, and so on. An analytical (OLAP) database is designed for computation over large scans: it scans millions or billions of rows, reads only a few columns of each, and summarizes them. The analytical family has itself split three ways:

| Family | Optimized for | Examples |
|---|---|---|
| **Cloud warehouses** | Broad SQL analytics, managed operations, separated storage and compute | BigQuery, Snowflake, Redshift |
| **Lake engines** | Querying open files (Parquet, Iceberg) in object storage in place | Trino, Spark, DuckDB |
| **Real-time OLAP** | Analytics on fresh, continuously arriving data, serving applications rather than only analysts | ClickHouse, Druid, Pinot |

ClickHouse lives in the third row with a clear sweet spot: the ability to ingest large streams of data quickly and still answer queries efficiently.

## A short history
ClickHouse was born at [Yandex](https://yandex.com), the Russian search company, to power its web analytics product, [Metrica](https://metrica.yandex.com), which at the time was one of the largest such platforms in the world. Around 2009, Alexey Milovidov started prototyping an engine that would keep the raw, non-aggregated events and compute any report on the fly. That engine went into production for Metrica in 2012, ingesting billions of events a day, and the name stuck: **Click**stream Data ware**House**.

[Yandex](https://yandex.com/dev/clickhouse/) open-sourced ClickHouse under the Apache 2.0 license in 2016, and it quickly found a following among companies with log, telemetry and event data. In 2021 it was spun out into an independent company, ClickHouse Inc., which launched a managed ClickHouse Cloud in 2022. The core database remains open source, and self-hosting it is entirely reasonable. I find the origin story relevant, because the founding requirement, *answer arbitrary questions over raw events, fast*, still guides when and where we want to apply ClickHouse in our architecture.

## Under the hood
### Table engines: a decision in every `CREATE TABLE`
The first thing that stands out in ClickHouse DDL is the `ENGINE` clause. MySQL users will recognize the syntax, but in ClickHouse it carries far more weight. Every table names a **table engine**, and the engine decides how the data is stored and indexed, whether it is replicated, and what happens to rows over time. In a relational database the storage engine is mostly invisible; in ClickHouse, choosing one is a design decision you make in every `CREATE TABLE`. The engines fall into a few families:

- **MergeTree family**, the workhorse for anything large. Plain `MergeTree` stores and indexes rows. Its variants change what happens to rows that share a sort key: `ReplacingMergeTree` keeps only the latest version, `SummingMergeTree` adds up their numeric columns, `AggregatingMergeTree` combines partial aggregate states, and `CollapsingMergeTree` cancels pairs of rows using a sign column. Each has a `Replicated` counterpart that keeps copies in sync across servers.
- **Log family** (`TinyLog`, `StripeLog`, `Log`): lightweight, write-once tables without indexes, suited to small or temporary data.
- **Integration engines** (`MySQL`, `PostgreSQL`, `S3`, `Kafka` and others): a table that is a window onto an external system, queried in place. We used one to read lookup tables straight out of our transactional database.
- **Special-purpose engines** such as `Memory`, `Distributed` (fans a query out across shards), `Dictionary`, `Buffer` and `Null`.

### Parts, merges and the sort key
Almost everything interesting happens in the MergeTree family, so it is worth understanding how it stores data. Every `INSERT` becomes a new, immutable **part**. ClickHouse first sorts the rows to be inserted by the table's `ORDER BY` key, builds a sparse primary index over them, splits the rows into columns, compresses each column, and writes everything into a fresh directory on disk. Inside that directory sits one compressed `.bin` file per column, plus the primary index, the marks that map index entries to offsets in the column files, checksums, min-max values for the partition and any data-skipping indexes. (Very small parts pack all columns into a single file, called the compact format, until they grow large enough to be split.) A part is self-contained, so it can be read, merged or dropped without touching anything else.

<img src="/images/clickhouse-docs-part-insert.jpg" alt="How an insert of four rows is sorted, split into columns, compressed and written as a new data part">

*How an insert becomes a part. Image from the ClickHouse documentation, [Table parts](https://clickhouse.com/docs/concepts/core-concepts/parts), licensed [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/), resized.*

Parts are never edited in place. Instead, background threads continuously **merge** small parts into larger ones, much like an LSM tree, until a part reaches a configurable size of around 150 GB. Merges only ever combine parts within the same partition. The merged part becomes active, and its source parts are marked inactive and deleted a few minutes later. This is why ClickHouse ingests so quickly: a write is nothing more than a sort of the new records into granules and a sequential append, and the expensive reorganization happens later, in the background. **It is also why inserts work better in large batches than in small ones.** Each insert creates a part, and if parts arrive faster than merges can absorb them, ClickHouse eventually rejects inserts with a "too many parts" error. The documentation recommends batches on the order of 20,000 rows or more, or asynchronous inserts that buffer on the server.

> LSM stands for Log-Structured Merge tree. It's a way to handle lots of writes efficiently by merging sorted files in the background.

<img src="/images/clickhouse-docs-part-merges.jpg" alt="Initial parts from separate inserts merged into progressively larger parts in the background">

*Background merges combine parts into larger ones. Image from the ClickHouse documentation, [Table parts](https://clickhouse.com/docs/concepts/core-concepts/parts), licensed [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/), resized.*

#### Eventual consistency
The merge operation is the moment when the engine applies its semantics to rows that share a sort key, i.e., replacing, summing, aggregating or collapsing them. The insert path is identical across the family, and only the merge differs. That design keeps writes fast, but it also means the engine's semantics are applied *eventually*, whenever a merge happens to run, which is a theme I return to later.

> In the MergeTree family, the merge is the essential housekeeping step that happens after inserts. Thus, writes always look like fast appends to the end user, and each engine variant decides what a merge does to rows that share a key. This allows ClickHouse to deliver high-throughput writes.

#### In-memory index
The **sort key is the single most important design decision** you will make. Rows are grouped into **granules** of 8,192 rows, and the primary index stores one entry per granule rather than one per row. Because it is so sparse, the **index fits comfortably in memory** even for tables with billions of rows. A query whose filters align with the leading columns of the sort key can binary-search that index and skip most granules without ever reading them. A query that filters on something the key ignores scans everything, which is costly. Note too that the primary key in ClickHouse is **not a uniqueness constraint**. Two rows with identical keys can coexist happily, which matters later in this story.

### Compression and codecs
Since each column is stored on its own, and sorted, neighboring values tend to resemble each other, which makes them compress very well. ClickHouse lets you stack a specialized **codec** on top of a general-purpose compressor such as ZSTD:

- **Delta** stores the difference between consecutive values. For example, with weather data, which I work with a lot, a temperature series sorted by location and time changes slowly, so the deltas are small numbers that compress rather efficiently.
- **DoubleDelta** stores the difference between consecutive deltas. Hourly timestamps differ by a constant 3,600 seconds, so their delta-of-delta is zero, and a column of a million timestamps collapses to a few bytes per granule. Applied to timestamp columns, it compresses extremely well.
- **T64** trims the unused high bits of integers, which suits small counts stored in wide types.
- **LowCardinality** dictionary-encodes strings with few distinct values, such as region names.

### Vectorized execution
At query time, ClickHouse reads only the columns a query names and processes them in batches of thousands of values at a time, using vectorized (SIMD) operators and running across all cores. Partition pruning, the sparse index, data-skipping indexes and `PREWHERE` all exist to reduce how much data reaches those operators in the first place.

### Strengths and weaknesses of ClickHouse

| Does well | Does not do well |
|---|---|
| High-throughput batch ingestion | Frequent single-row updates and deletes |
| Scanning and aggregating billions of rows | Uniqueness constraints and multi-row transactions |
| Very high compression on sorted, typed data | Queries that ignore the sort key |
| Fresh data available within seconds | Large joins between big tables |
| Precomputation through materialized views | Many tiny inserts, which create too many parts |

## Spatial types and operations: where does ClickHouse stand?
Since the workload in this story is geospatial (weather, environmental), it is worth positioning ClickHouse's spatial toolkit the way I did for Elastic in my [last post](building-geospatial-feature-store.md). For types, ClickHouse supports `Point`, `Ring`, `Polygon` and `MultiPolygon`, with line types in recent releases. For operations, it supports point-in-polygon tests, great-circle and ellipsoidal distance, a few polygon set operations, and WKT parsing. It also offers rich support for discrete global grid systems (DGGS): **H3**, **S2** and **geohash** functions encode coordinates into cell IDs. Special in-memory dictionaries, called **polygon dictionaries**, can load a set of boundaries and assign millions of points to regions at speed. This is particularly effective for spatial enrichment, that is, tagging points with attributes of the polygons that contain them.

Below is a comparison of ClickHouse and PostGIS for spatial workloads.

| | ClickHouse | PostGIS |
|---|---|---|
| **Geometry types** | Point, Ring, Polygon, MultiPolygon, lines | Full OGC model, geography, raster, topology, 3D |
| **Operations** | Point-in-polygon, distance, a few set operations, H3/S2/geohash | Hundreds of `ST_` functions: buffer, overlay, union, simplify |
| **Coordinate systems** | Lon/lat only, no reprojection | Thousands of CRS, with reprojection |
| **Spatial index** | None on geometries. Selectivity comes from the sort key | GiST and SP-GiST indexes |
| **Sweet spot** | Aggregating billions of spatially tagged observations | Geometry processing and spatial joins |

The practical consequence is that you should do your geometry elsewhere, once, and turn it into plain numbers that ClickHouse can aggregate forever. A grid cell ID or a pair of integer coordinates in the sort key does the job of a spatial index. A precomputed mapping from points to regions turns an expensive spatial join into a regular join. That is exactly the pattern we followed: zone boundaries were processed once in a GIS, and ClickHouse only ever joined on integer coordinates. ClickHouse shines for heat maps over H3 cells, regional rollups of sensor or weather data, and proximity filters over large point sets. It is the wrong tool for buffering parcels, overlaying layers or reprojecting data, which remain PostGIS work.

## Patterns and anti-patterns
ClickHouse fits event, log and telemetry analytics, time-series observations and forecasts, user-facing dashboards over large tables, and any workload where data arrives frequently and in batches, and is read through filtered aggregations. I would approach it carefully as the system of record for an application, for workloads dominated by row-level updates, for anything that relies on the database to enforce uniqueness, and for pipelines that insert a few rows at a time. It *can* update, delete, join and even run limited transactions. The question is always whether the semantics and the cost of those operations fit your workload, not whether they exist.

## How it compares to its neighbors
If your data is modest and you need transactions, **PostgreSQL** or **TimescaleDB** will serve you with far fewer surprises. If your analysis is occasional and your data already sits in Parquet, **DuckDB** or a lake engine queries it in place with no server to run. If you want broad SQL analytics with no infrastructure to own and can tolerate pay-per-scan pricing and second-scale latency, a **cloud warehouse** is the pragmatic pick. **Druid** and **Pinot** chase the same real-time niche as ClickHouse, with strong streaming ingestion but more moving parts. ClickHouse earns its place when the same large tables are queried constantly, at low latency, while fresh data keeps landing, and when you want all of that through plain SQL on a single binary.

## ClickHouse in practice: weather at scale
### The workload
Weather models publish forecasts on a grid. Every run produces values for each grid point, for each hour into the future, for a few dozen variables such as temperature, humidity, wind and radiation. A new run arrives every hour or few hours, so for any given location and hour there are many forecasts, issued at different times with different **horizons** (the lead time between when a forecast was issued and the hour it predicts). Downstream forecasting models consumed this data in two ways. Live models wanted the *best current* forecast for each hour, which usually means the shortest horizon. Backtests wanted the forecast *as it was known* at some point in the past, so that no future information leaked into the evaluation.

### Getting data in
My pipelines fetched raw weather model output, staged it in object storage, and transformed it into one Parquet file per region per run, holding only the grid points we cared about. An inserter then walked the object store, loaded each file into a DataFrame and inserted it in a single batch, typically hundreds of thousands of rows. The inserter kept a task inventory in our transactional database, keyed by each file's checksum, so reruns skipped work that was already done and failures retried with backoff.

The batch size was deliberate. Every insert creates a part, so a thousand tiny inserts create a thousand parts for the merge threads to chase. One file per insert kept part counts healthy. Retries were safe too, because of the engine choice described below.

### MergeTree and the anatomy of a forecast table
Each raw forecast table was partitioned by month and sorted by region, location and time. Every value was stored as a **scaled integer** rather than a float. Coordinates went in as hundredths of a degree in a 16-bit integer, and temperatures and wind speeds as fixed-point integers, all with Delta or DoubleDelta codecs under ZSTD. Integers that change slowly along the sort order compress dramatically better than floats, and the read layer divided by the scale factor on the way out. A simplified, generic version of such a table looks like this (the names are illustrative):

```sql
CREATE TABLE forecasts
(
    cell_lat   Int16    CODEC(Delta, ZSTD),        -- hundredths of a degree
    cell_lon   Int16    CODEC(Delta, ZSTD),
    valid_at   DateTime CODEC(DoubleDelta, ZSTD),  -- the hour being forecast
    issued_at  DateTime CODEC(DoubleDelta, ZSTD),  -- when the forecast was made
    lead_hours Int16    CODEC(Delta, ZSTD),        -- the horizon
    temp_c100  Int16    CODEC(Delta, ZSTD),        -- temperature x 100
    loaded_at  DateTime DEFAULT now()
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(valid_at)
ORDER BY (cell_lat, cell_lon, valid_at, issued_at);
```

### ReplacingMergeTree: versions without updates
Weather forecasts by nature get more accurate as the horizon shrinks. That is, the forecast for next Wednesday at 9 AM will be more accurate when issued on Tuesday afternoon than when first issued two weeks earlier. Thus, as the ingestion pipeline continually collects weather forecasts, we need to keep the latest version of each forecast. However, updating rows in place is exactly what ClickHouse is bad at. For such applications, the **ReplacingMergeTree** engine is its answer. It behaves like MergeTree, except that when a merge finds rows with the **same sort key**, it keeps only the one with the highest value in a designated **version** column. With ClickHouse, you never update. Instead, you insert a newer version and let the merges throw the old one away. Nearly every table in our system used this engine.

For the table above, it is a one-line change to `ENGINE = ReplacingMergeTree(loaded_at)`: a reprocessed forecast carries the same key and a later `loaded_at`, so it eventually replaces the original. Note that because `issued_at` is part of that sort key, forecasts from different runs never replace each other, which is what you want for a full history. To keep only the latest forecast for each cell and hour, drop `issued_at` from the sort key and use it as the version instead: `ENGINE = ReplacingMergeTree(issued_at)` with `ORDER BY (cell_lat, cell_lon, valid_at)`. We kept both: the full history for backtests, and the latest forecasts for live models.

There are three caveats that every user of this engine learns the hard way:

- **Replacement happens during merges, and merges happen whenever they please.** Until then, old and new versions coexist, and some duplicates may never merge at all.
- **Replacement is per partition.** Two rows with the same key in different partitions are never collapsed, so the partition key has to be derived from columns in the sort key.
- **Readers must still pick the right row.** Either query with `FINAL`, which applies the merge logic at read time and costs extra work, or select the winning version explicitly with aggregate functions such as `argMax`.

## Lessons for engineers
- **Choose the sort key from your real filters**, and revisit it when the access pattern changes.
- **Batch your inserts.** Partition coarsely (by month, not by sensor) and keep part counts low.
- **Never assume deduplication has happened.** Every read that needs one current value must select it explicitly.
- **Treat materialized views as triggers**, and budget for drop, recreate and backfill whenever one changes.
- **Use a discrete global grid** (H3, S2 or geohash) for spatial indexing and aggregation.

## Conclusion
ClickHouse was a good fit for large, time-windowed reads over continuously refreshed weather data, and it handled our historical backfills reasonably well. The trade-offs are worth stating plainly:

- **Correctness lives in your queries, not in the engine.** ReplacingMergeTree is eventually deduplicated. This means that if you write records that supersede older ones, a plain read may return the old versions alongside the new ones until a merge runs, and you cannot know when that will happen.
- **Materialized views are powerful but rigid.** They move work to insert time but must be maintained by hand.
- **The spatial toolkit is narrow.** It is excellent at aggregating spatially tagged data but no substitute for a GIS database.

If your data is small or row-level updates dominate your workload, a relational database will serve you better. But if you are drowning in time-stamped observations that need to be sliced, aggregated and served while new ones keep arriving, ClickHouse remains a strong choice.

## Resources
- [What is ClickHouse?](https://clickhouse.com/docs/get-started/about/intro)
- [Choosing a primary key](https://clickhouse.com/docs/concepts/best-practices/choosing-a-primary-key)
- [Table parts](https://clickhouse.com/docs/concepts/core-concepts/parts)
- [ReplacingMergeTree](https://clickhouse.com/docs/concepts/features/operations/update/replacing-merge-tree)
- [Incremental materialized views](https://clickhouse.com/docs/concepts/features/materialized-views/incremental-materialized-view)
- [Inserting data](https://clickhouse.com/docs/concepts/features/operations/insert/inserting-data)
- [Geographical coordinate functions](https://clickhouse.com/docs/reference/functions/regular-functions/geo/coordinates)
- [PostGIS documentation](https://postgis.net/documentation/) 
