require "math"

module BloomFilter
  VERSION = "0.1.0"
end

require "./bloom_filter/errors"
require "./bloom_filter/classic"
require "./bloom_filter/split_block"
