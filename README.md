# bloom-filter

Zero-dependency, pure-Crystal Bloom filters providing classic double-hashed bit-array Bloom filters, auto-growing Scalable Bloom filters, and cache-line-aligned 256-bit Apache Parquet-compatible Split-Block Bloom Filters.

## Types

- **`BloomFilter::Filter`** — Classic Kirsch-Mitzenmacher double-hashed bit-array Bloom filter (64-bit FNV-1a + SplitMix64 / Murmur3-fmix64) with zero-allocation precomputed hash probing (`#might_contain_hashes?`), bitwise-OR `#merge`, and compact binary serialization (`#to_bytes` / `.from_bytes`).
- **`BloomFilter::Scalable`** — Almeida et al. scalable Bloom filter that grows automatically by chaining larger, tighter `BloomFilter::Filter` layers while keeping overall false-positive rates bounded (`#add`, `#might_contain?`, `#to_bytes` / `.from_bytes`).
- **`BloomFilter::SplitBlock`** (alias **`BloomFilter::SplitBlockBloomFilter`**) — Cache-line-friendly 256-bit Split-Block Bloom Filter (Putze et al. 2009) using embedded pure-Crystal XXH64 hashing, wire-compatible with the Apache Parquet / Impala Split-Block Bloom Filter bitset format (`#raw_bytes` / `.from_raw_bytes`) as well as framed serialization (`#serialize` / `.deserialize`).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  bloom-filter:
    github: algo-cr/bloom-filter
    version: ~> 1.1.0
```

Requires Crystal `>= 1.22.0` and has zero third-party dependencies.

## Usage

```crystal
require "bloom-filter"

# 1. Classic double-hashed Bloom filter
keys = (0...10_000).map { |i| "key-#{i}".to_slice }
bf = BloomFilter::Filter.build(keys, bits_per_key: 10)
bf.might_contain?("key-42".to_slice) # => true

# Zero-allocation probing with precomputed hashes
h1, h2 = BloomFilter::Filter.double_hash("key-42".to_slice)
bf.might_contain_hashes?(h1, h2) # => true

# Binary round-trip
restored = BloomFilter::Filter.from_bytes(bf.to_bytes)

# 2. Parquet-compatible 256-bit Split-Block Bloom Filter
sb = BloomFilter::SplitBlock.from_capacity(10_000, false_positive_rate: 0.01)
sb.add("user-123")
sb.add(42_u64)
sb.includes?("user-123") # => true

# Raw Parquet bitset & framed binary round-trips
from_raw = BloomFilter::SplitBlock.from_raw_bytes(sb.raw_bytes)
from_framed = BloomFilter::SplitBlock.deserialize(sb.serialize)

# 3. Scalable Bloom filter (grows automatically without pre-sizing)
sbf = BloomFilter::Scalable.new(initial_capacity: 1_000, false_positive_rate: 0.01)
sbf.add("event-1")            # => true
sbf.might_contain?("event-1") # => true
restored_sbf = BloomFilter::Scalable.from_bytes(sbf.to_bytes)
```

## Development

```bash
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal build --release --no-debug -Dexecution_context bench/benchmark.cr -o /tmp/bloom-filter-bench
/tmp/bloom-filter-bench
/tmp/bloom-filter-bench --json
```

## License

MIT — see [LICENSE](LICENSE).
