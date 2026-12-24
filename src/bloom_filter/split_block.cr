module BloomFilter
  # Cache-efficient 256-bit Split-Block Bloom Filter (Putze et al. 2009),
  # wire-compatible with the Apache Parquet / Impala Split-Block Bloom Filter
  # specification (`#raw_bytes` / `.from_raw_bytes`).
  #
  # Each block is 8 contiguous 32-bit words (32 bytes), so every insert and
  # membership probe touches at most one CPU cache line.
  #
  # ```
  # sb = BloomFilter::SplitBlock.from_capacity(10_000, false_positive_rate: 0.01)
  # sb.add("user-123")
  # sb.add(42_u64)
  # sb.includes?("user-123") # => true
  #
  # raw = sb.raw_bytes
  # restored = BloomFilter::SplitBlock.from_raw_bytes(raw)
  # ```
  class SplitBlock
    # Little-endian 4-byte framed serialization magic (`"SBB1"`).
    MAGIC = 0x5342_4231_u32

    # Framed serialization header size in bytes (`magic + num_blocks`).
    HEADER_SIZE = 8

    # Number of 32-bit words per 256-bit block.
    WORDS_PER_BLK = 8

    # Number of bytes per 256-bit block.
    BYTES_PER_BLK = 32

    # Number of bits per block.
    BITS_PER_BLK = 256

    # Standard 8 odd salt constants from the Split-Block Bloom Filter specification.
    SALT = StaticArray[
      0x47b6137b_u32, 0x44974d91_u32, 0x8824ad5b_u32, 0xa2b7289d_u32,
      0x705495c7_u32, 0x2df1424b_u32, 0x9efc4947_u32, 0x5c6bfb31_u32,
    ]

    private XXH_PRIME64_1 = 0x9E3779B185EBCA87_u64
    private XXH_PRIME64_2 = 0xC2B2AE3D27D4EB4F_u64
    private XXH_PRIME64_3 = 0x165667B19E3779F9_u64
    private XXH_PRIME64_4 = 0x85EBCA77C2B2AE63_u64
    private XXH_PRIME64_5 = 0x27D4EB2F165667C5_u64

    # Number of 256-bit blocks in this filter.
    getter num_blocks : Int32

    # Underlying 32-bit word slice of length `num_blocks * WORDS_PER_BLK`.
    getter words : Slice(UInt32)

    # Creates a `SplitBlock` with *num_blocks* 256-bit blocks, optionally
    # backed by an existing *words* slice of length `num_blocks * WORDS_PER_BLK`.
    # Raises `ArgumentError` on invalid block counts or mismatched *words*.
    def initialize(@num_blocks : Int32, words : Slice(UInt32)? = nil)
      raise ArgumentError.new("SplitBlockBloomFilter num_blocks must be > 0") if @num_blocks <= 0
      word_count = @num_blocks.to_i64 * WORDS_PER_BLK
      raise ArgumentError.new("SplitBlockBloomFilter size overflow") if word_count > Int32::MAX

      if w = words
        raise ArgumentError.new("SplitBlockBloomFilter word slice mismatch: expected #{word_count}, got #{w.size}") unless w.size.to_i64 == word_count
        @words = w
      else
        @words = Slice(UInt32).new(word_count.to_i32, 0_u32)
      end
    end

    # Constructs a `SplitBlock` sized for *expected_items* at or below
    # *false_positive_rate*. The block count is rounded up to a power of two for
    # optimal compatibility with Parquet-style split-block filters.
    def self.from_capacity(expected_items : Int32, false_positive_rate : Float64 = 0.01) : SplitBlock
      raise ArgumentError.new("expected_items must be > 0") if expected_items <= 0
      if false_positive_rate <= 0.0 || false_positive_rate >= 1.0 || false_positive_rate.nan?
        raise ArgumentError.new("false_positive_rate must be in (0, 1)")
      end

      # Compute required bits for 8-bit-per-key split-block filter with a 15%
      # overhead factor to account for Poisson variance across 256-bit blocks.
      bits = (-8.0 * expected_items.to_f64 / Math.log(1.0 - (false_positive_rate ** (1.0 / 8.0)))) * 1.15
      min_blocks = Math.max(1, (bits / BITS_PER_BLK.to_f64).ceil.to_i32)

      # Round up to next power of 2
      blocks = 1
      while blocks < min_blocks
        blocks <<= 1
      end
      new(blocks)
    end

    # Size of the underlying block bitset in bytes (`num_blocks * 32`).
    def byte_size : Int32
      @num_blocks * BYTES_PER_BLK
    end

    # Size of the underlying block bitset in bits (`num_blocks * 256`).
    def bit_size : Int64
      @num_blocks.to_i64 * BITS_PER_BLK
    end

    @[AlwaysInline]
    private def block_index(hash : UInt64) : Int32
      (((hash >> 32) &* @num_blocks.to_u32!.to_u64) >> 32).to_i32!
    end

    # Inserts a precomputed 64-bit *hash* directly into its target 256-bit block.
    @[AlwaysInline]
    def add_hash(hash : UInt64) : Nil
      base = block_index(hash) << 3
      key = hash.to_u32!
      ptr = @words.to_unsafe + base
      {% for i in 0...8 %}
        ptr[{{i}}] |= 1_u32 << ((key &* SALT[{{i}}]) >> 27)
      {% end %}
    end

    # Hashes *bytes* with XXH64 and inserts it into the filter.
    @[AlwaysInline]
    def add(bytes : Bytes) : Nil
      add_hash(SplitBlock.xxhash64(bytes))
    end

    # Hashes *value*'s UTF-8 bytes with XXH64 and inserts it into the filter.
    @[AlwaysInline]
    def add(value : String) : Nil
      add(value.to_slice)
    end

    # Hashes a 64-bit signed integer with XXH64 and inserts it into the filter.
    @[AlwaysInline]
    def add(value : Int64) : Nil
      add_hash(SplitBlock.xxhash64_u64(value.to_u64!))
    end

    # Hashes a 64-bit unsigned integer with XXH64 and inserts it into the filter.
    @[AlwaysInline]
    def add(value : UInt64) : Nil
      add_hash(SplitBlock.xxhash64_u64(value))
    end

    # Hashes a 64-bit IEEE-754 float (bit pattern) with XXH64 and inserts it into the filter.
    @[AlwaysInline]
    def add(value : Float64) : Nil
      add_hash(SplitBlock.xxhash64_u64(value.unsafe_as(UInt64)))
    end

    # Hashes a boolean (`1_u8` or `0_u8`) with XXH64 and inserts it into the filter.
    def add(value : Bool) : Nil
      v = value ? 1_u8 : 0_u8
      add(Bytes.new(pointerof(v), 1))
    end

    # Branchless 8-lane block probe: all 8 words live in a single 32-byte block,
    # so checking `(~ptr[i] & mask[i])` across all 8 lanes avoids branch
    # mispredictions on misses and enables NEON/SLP vectorization.
    @[AlwaysInline]
    def includes_hash?(hash : UInt64) : Bool
      base = block_index(hash) << 3
      key = hash.to_u32!
      ptr = @words.to_unsafe + base
      missing =
        ((~ptr[0]) & (1_u32 << ((key &* SALT[0]) >> 27))) |
          ((~ptr[1]) & (1_u32 << ((key &* SALT[1]) >> 27))) |
          ((~ptr[2]) & (1_u32 << ((key &* SALT[2]) >> 27))) |
          ((~ptr[3]) & (1_u32 << ((key &* SALT[3]) >> 27))) |
          ((~ptr[4]) & (1_u32 << ((key &* SALT[4]) >> 27))) |
          ((~ptr[5]) & (1_u32 << ((key &* SALT[5]) >> 27))) |
          ((~ptr[6]) & (1_u32 << ((key &* SALT[6]) >> 27))) |
          ((~ptr[7]) & (1_u32 << ((key &* SALT[7]) >> 27)))
      missing == 0_u32
    end

    # Returns `false` if *bytes* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def includes?(bytes : Bytes) : Bool
      includes_hash?(SplitBlock.xxhash64(bytes))
    end

    # Returns `false` if *value* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def includes?(value : String) : Bool
      includes?(value.to_slice)
    end

    # Returns `false` if *value* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def includes?(value : Int64) : Bool
      includes_hash?(SplitBlock.xxhash64_u64(value.to_u64!))
    end

    # Returns `false` if *value* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def includes?(value : UInt64) : Bool
      includes_hash?(SplitBlock.xxhash64_u64(value))
    end

    # Returns `false` if *value* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def includes?(value : Float64) : Bool
      includes_hash?(SplitBlock.xxhash64_u64(value.unsafe_as(UInt64)))
    end

    # Returns `false` if *value* is definitely absent; `true` if it may be present.
    def includes?(value : Bool) : Bool
      v = value ? 1_u8 : 0_u8
      includes?(Bytes.new(pointerof(v), 1))
    end

    # Merges *other* into `self` in-place via bitwise OR and returns `self`.
    # Raises `ArgumentError` if block counts differ.
    def merge(other : SplitBlock) : self
      unless @num_blocks == other.num_blocks
        raise ArgumentError.new("Cannot merge SplitBlockBloomFilter of #{other.num_blocks} blocks into #{@num_blocks} blocks")
      end
      n = @words.size
      dst = @words.to_unsafe
      src = other.words.to_unsafe
      i = 0
      while i < n
        dst[i] |= src[i]
        i += 1
      end
      self
    end

    # Resets all block words in the filter to zero.
    def clear : Nil
      @words.fill(0_u32)
    end

    # Returns `true` if no bits are set in any block.
    def empty? : Bool
      @words.all?(&.==(0_u32))
    end

    # Returns a deep copy of this filter.
    def dup : SplitBlock
      SplitBlock.new(@num_blocks, @words.dup)
    end

    # Returns `true` if *other* has the same block count and identical words.
    def ==(other : SplitBlock) : Bool
      @num_blocks == other.num_blocks && @words == other.words
    end

    # Returns the raw little-endian 32-byte-aligned block payload matching the
    # Apache Parquet Split-Block Bloom Filter bitset format.
    def raw_bytes : Bytes
      bsize = byte_size
      buf = Bytes.new(bsize)
      {% if flag?(:big_endian) %}
        @words.each_with_index do |w, i|
          IO::ByteFormat::LittleEndian.encode(w, buf[i * 4, 4])
        end
      {% else %}
        Intrinsics.memcpy(buf.to_unsafe.as(Void*), @words.to_unsafe.as(Void*), bsize.to_u64!, false)
      {% end %}
      buf
    end

    # Reconstructs a `SplitBlock` from a raw Parquet-compatible bitset.
    def self.from_raw_bytes(bytes : Bytes) : SplitBlock
      if bytes.empty? || (bytes.size % BYTES_PER_BLK) != 0
        raise Error.new("Invalid SplitBlockBloomFilter raw byte length: #{bytes.size} (must be a positive multiple of #{BYTES_PER_BLK})")
      end
      num_blocks = bytes.size // BYTES_PER_BLK
      word_count = num_blocks * WORDS_PER_BLK
      words = {% if flag?(:big_endian) %}
                Slice(UInt32).new(word_count) do |i|
                  IO::ByteFormat::LittleEndian.decode(UInt32, bytes[i * 4, 4])
                end
              {% else %}
                w = Slice(UInt32).new(Pointer(UInt32).malloc(word_count), word_count)
                Intrinsics.memcpy(w.to_unsafe.as(Void*), bytes.to_unsafe.as(Void*), bytes.size.to_u64!, false)
                w
              {% end %}
      new(num_blocks, words)
    end

    # Framed binary encoding: `[MAGIC:u32][num_blocks:u32]([word:u32] * num_blocks * 8)`
    def serialize : Bytes
      bsize = byte_size
      buf = Bytes.new(HEADER_SIZE + bsize)
      IO::ByteFormat::LittleEndian.encode(MAGIC, buf[0, 4])
      IO::ByteFormat::LittleEndian.encode(@num_blocks.to_u32, buf[4, 4])
      {% if flag?(:big_endian) %}
        @words.each_with_index do |w, i|
          IO::ByteFormat::LittleEndian.encode(w, buf[HEADER_SIZE + i * 4, 4])
        end
      {% else %}
        Intrinsics.memcpy((buf.to_unsafe + HEADER_SIZE).as(Void*), @words.to_unsafe.as(Void*), bsize.to_u64!, false)
      {% end %}
      buf
    end

    # Deserializes a framed `"SBB1"` binary payload produced by `#serialize`.
    # Raises `BloomFilter::Error` on truncated, corrupted, or invalid payloads.
    def self.deserialize(bytes : Bytes) : SplitBlock
      if bytes.size < HEADER_SIZE
        raise Error.new("Truncated SplitBlockBloomFilter payload: expected at least #{HEADER_SIZE} bytes, got #{bytes.size}")
      end

      magic = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[0, 4])
      raise Error.new("Invalid SplitBlockBloomFilter magic: 0x#{magic.to_s(16)}") unless magic == MAGIC

      num_blocks = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[4, 4])
      raise Error.new("Invalid SplitBlockBloomFilter num_blocks: 0") if num_blocks == 0_u32

      expected_size = HEADER_SIZE.to_u64 + num_blocks.to_u64 * BYTES_PER_BLK.to_u64
      unless bytes.size.to_u64 == expected_size
        raise Error.new("Invalid SplitBlockBloomFilter payload size: expected #{expected_size} bytes, got #{bytes.size}")
      end

      word_count = num_blocks.to_u64 * WORDS_PER_BLK.to_u64
      if word_count > Int32::MAX.to_u64
        raise Error.new("SplitBlockBloomFilter exceeds maximum size")
      end

      wc = word_count.to_i32
      words = {% if flag?(:big_endian) %}
                Slice(UInt32).new(wc) do |i|
                  IO::ByteFormat::LittleEndian.decode(UInt32, bytes[HEADER_SIZE + i * 4, 4])
                end
              {% else %}
                w = Slice(UInt32).new(Pointer(UInt32).malloc(wc), wc)
                Intrinsics.memcpy(w.to_unsafe.as(Void*), (bytes.to_unsafe + HEADER_SIZE).as(Void*), (wc.to_u64 * 4_u64), false)
                w
              {% end %}
      new(num_blocks.to_i32, words)
    end

    # Computes the 64-bit XXH64 hash of *bytes* (bit-identical to Yann Collet's
    # reference XXH64 and the Apache Parquet Bloom filter hash specification).
    def self.xxhash64(bytes : Bytes, seed : UInt64 = 0_u64) : UInt64
      ptr = bytes.to_unsafe
      len = bytes.size
      p = 0

      if len >= 32
        v1 = seed &+ XXH_PRIME64_1 &+ XXH_PRIME64_2
        v2 = seed &+ XXH_PRIME64_2
        v3 = seed
        v4 = seed &- XXH_PRIME64_1
        limit = len - 32

        while p <= limit
          v1 = xxh_round(v1, xxh_read_u64_le(ptr, p)); p += 8
          v2 = xxh_round(v2, xxh_read_u64_le(ptr, p)); p += 8
          v3 = xxh_round(v3, xxh_read_u64_le(ptr, p)); p += 8
          v4 = xxh_round(v4, xxh_read_u64_le(ptr, p)); p += 8
        end

        h64 = xxh_rotl64(v1, 1) &+ xxh_rotl64(v2, 7) &+ xxh_rotl64(v3, 12) &+ xxh_rotl64(v4, 18)
        h64 = xxh_merge_round(h64, v1)
        h64 = xxh_merge_round(h64, v2)
        h64 = xxh_merge_round(h64, v3)
        h64 = xxh_merge_round(h64, v4)
      else
        h64 = seed &+ XXH_PRIME64_5
      end

      h64 = h64 &+ len.to_u64!

      while p + 8 <= len
        k1 = xxh_round(0_u64, xxh_read_u64_le(ptr, p))
        h64 ^= k1
        h64 = (xxh_rotl64(h64, 27) &* XXH_PRIME64_1) &+ XXH_PRIME64_4
        p += 8
      end

      if p + 4 <= len
        h64 ^= xxh_read_u32_le(ptr, p).to_u64 &* XXH_PRIME64_1
        h64 = (xxh_rotl64(h64, 23) &* XXH_PRIME64_2) &+ XXH_PRIME64_3
        p += 4
      end

      while p < len
        h64 ^= ptr[p].to_u64 &* XXH_PRIME64_5
        h64 = xxh_rotl64(h64, 11) &* XXH_PRIME64_1
        p += 1
      end

      h64 ^= h64 >> 33
      h64 = h64 &* XXH_PRIME64_2
      h64 ^= h64 >> 29
      h64 = h64 &* XXH_PRIME64_3
      h64 ^= h64 >> 32
      h64
    end

    # Computes the 64-bit XXH64 hash of *value*'s UTF-8 bytes.
    def self.xxhash64(value : String, seed : UInt64 = 0_u64) : UInt64
      xxhash64(value.to_slice, seed)
    end

    # Computes the 64-bit XXH64 hash of a single 64-bit unsigned integer (little-endian).
    @[AlwaysInline]
    def self.xxhash64_u64(value : UInt64, seed : UInt64 = 0_u64) : UInt64
      h64 = (seed &+ XXH_PRIME64_5) &+ 8_u64
      k1 = xxh_round(0_u64, value)
      h64 ^= k1
      h64 = (xxh_rotl64(h64, 27) &* XXH_PRIME64_1) &+ XXH_PRIME64_4
      h64 ^= h64 >> 33
      h64 = h64 &* XXH_PRIME64_2
      h64 ^= h64 >> 29
      h64 = h64 &* XXH_PRIME64_3
      h64 ^= h64 >> 32
      h64
    end

    @[AlwaysInline]
    private def self.xxh_rotl64(x : UInt64, r : Int32) : UInt64
      (x << r) | (x >> (64 - r))
    end

    @[AlwaysInline]
    private def self.xxh_round(acc : UInt64, input : UInt64) : UInt64
      acc = acc &+ (input &* XXH_PRIME64_2)
      acc = xxh_rotl64(acc, 31)
      acc &* XXH_PRIME64_1
    end

    @[AlwaysInline]
    private def self.xxh_merge_round(acc : UInt64, val : UInt64) : UInt64
      v = xxh_round(0_u64, val)
      acc ^= v
      (acc &* XXH_PRIME64_1) &+ XXH_PRIME64_4
    end

    @[AlwaysInline]
    private def self.xxh_read_u64_le(ptr : Pointer(UInt8), off : Int32) : UInt64
      {% if flag?(:big_endian) %}
        ptr[off].to_u64 |
          (ptr[off + 1].to_u64 << 8) |
          (ptr[off + 2].to_u64 << 16) |
          (ptr[off + 3].to_u64 << 24) |
          (ptr[off + 4].to_u64 << 32) |
          (ptr[off + 5].to_u64 << 40) |
          (ptr[off + 6].to_u64 << 48) |
          (ptr[off + 7].to_u64 << 56)
      {% else %}
        v = uninitialized UInt64
        Intrinsics.memcpy(pointerof(v).as(Void*), (ptr + off).as(Void*), 8_u64, false)
        v
      {% end %}
    end

    @[AlwaysInline]
    private def self.xxh_read_u32_le(ptr : Pointer(UInt8), off : Int32) : UInt32
      {% if flag?(:big_endian) %}
        ptr[off].to_u32 |
          (ptr[off + 1].to_u32 << 8) |
          (ptr[off + 2].to_u32 << 16) |
          (ptr[off + 3].to_u32 << 24)
      {% else %}
        v = uninitialized UInt32
        Intrinsics.memcpy(pointerof(v).as(Void*), (ptr + off).as(Void*), 4_u64, false)
        v
      {% end %}
    end
  end

  # Ergonomic alias for `BloomFilter::SplitBlock`.
  alias SplitBlockBloomFilter = SplitBlock
end
