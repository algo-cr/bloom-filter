require "math"

# Zero-dependency, pure-Crystal Bloom filter implementations:
#
# - `BloomFilter::Filter` — classic Kirsch-Mitzenmacher double-hashed bit-array
#   Bloom filter.
# - `BloomFilter::Scalable` — Almeida et al. scalable Bloom filter that grows
#   automatically by chaining tighter `BloomFilter::Filter` layers.
# - `BloomFilter::SplitBlock` (alias `BloomFilter::SplitBlockBloomFilter`) —
#   cache-line-aligned 256-bit Apache Parquet-compatible Split-Block Bloom Filter.
#
# ```
# require "bloom-filter"
#
# bf = BloomFilter::Filter.from_capacity(10_000, false_positive_rate: 0.01)
# bf.add("key-42")
# bf.might_contain?("key-42") # => true
#
# sbf = BloomFilter::Scalable.new(initial_capacity: 1_000, false_positive_rate: 0.01)
# sbf.add("key-42")            # => true
# sbf.might_contain?("key-42") # => true
#
# sb = BloomFilter::SplitBlock.from_capacity(10_000, false_positive_rate: 0.01)
# sb.add("user-123")
# sb.includes?("user-123") # => true
# ```
module BloomFilter
  # Current shard version.
  VERSION = "1.1.0"
end

require "./bloom_filter/errors"
require "./bloom_filter/classic"
require "./bloom_filter/scalable"
require "./bloom_filter/split_block"
