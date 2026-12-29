module BloomFilter
  # Fast pure-Crystal Bloom filter using Kirsch-Mitzenmacher double hashing
  # over 64-bit FNV-1a + SplitMix64 / Murmur3-fmix64.
  #
  # Guarantees zero false negatives and a configurable false-positive rate
  # (`bits_per_key = 10` yields ~0.82% false-positive rate with `k = 7` hashes).
  #
  # Wire format (`#to_bytes` / `.from_bytes`):
  # `[num_hashes:u8][num_bits:u32 LE][byte_len:u32 LE][bitset:byte_len bytes]`
  #
  # ```
  # keys = (0...1_000).map { |i| "key-#{i}".to_slice }
  # bf = BloomFilter::Filter.build(keys, bits_per_key: 10)
  # bf.might_contain?("key-42") # => true
  #
  # h1, h2 = BloomFilter::Filter.double_hash("key-42")
  # bf.might_contain_hashes?(h1, h2) # => true
  # ```
  class Filter
    # Default bit budget per expected key (~0.82% false-positive rate).
    DEFAULT_BITS_PER_KEY = 10

    # Minimum allocated bitset width in bits (8 bytes).
    MIN_BITS = 64

    # Binary header size in bytes (`num_hashes` + `num_bits` + `byte_len`).
    HEADER_SIZE = 9 # num_hashes (1) + num_bits (4) + byte_len (4)

    # Total number of bits in the filter.
    getter num_bits : Int32

    # Number of double-hashed bit probes per key.
    getter num_hashes : Int32

    # Raw underlying bitset bytes.
    getter bits : Bytes

    # Creates an empty `Filter` sized for *expected_keys* using *bits_per_key*
    # bits per key. Raises `ArgumentError` if `bits_per_key < 1` or the
    # resulting bit count overflows `Int32`.
    def initialize(expected_keys : Int32 = 1024, bits_per_key : Int32 = DEFAULT_BITS_PER_KEY)
      raise ArgumentError.new("bits_per_key must be >= 1, got #{bits_per_key}") if bits_per_key < 1
      keys = Math.max(1, expected_keys)
      raw_bits = Math.max(MIN_BITS.to_i64, keys.to_i64 * bits_per_key.to_i64)
      # Round up to a whole number of bytes so every allocated bit is utilized.
      rounded_bits = ((raw_bits + 7_i64) // 8_i64) * 8_i64
      raise ArgumentError.new("BloomFilter::Filter size overflow") if rounded_bits > Int32::MAX.to_i64

      @num_bits = rounded_bits.to_i32
      @num_hashes = (bits_per_key * Math.log(2.0)).round.to_i32.clamp(1, 30)
      @bits = Bytes.new(@num_bits // 8, 0_u8)
    end

    # :nodoc:
    protected def initialize(@num_bits : Int32, @num_hashes : Int32, @bits : Bytes)
    end

    # Constructs a `Filter` sized for *expected_items* at or below *false_positive_rate*.
    def self.from_capacity(expected_items : Int32, false_positive_rate : Float64 = 0.01) : Filter
      raise ArgumentError.new("expected_items must be > 0") if expected_items <= 0
      if false_positive_rate <= 0.0 || false_positive_rate >= 1.0 || false_positive_rate.nan?
        raise ArgumentError.new("false_positive_rate must be in (0, 1)")
      end

      bits_per_key = (-Math.log(false_positive_rate) / (Math.log(2.0) ** 2)).ceil.to_i32.clamp(1, Int32::MAX)
      new(expected_items, bits_per_key)
    end

    # Builds a populated `Filter` from an indexable collection of byte keys.
    def self.build(keys : Indexable(Bytes), bits_per_key : Int32 = DEFAULT_BITS_PER_KEY) : Filter
      filter = new(Math.max(1, keys.size), bits_per_key)
      keys.each { |k| filter.add(k) }
      filter
    end

    # Size of the underlying bitset in bytes.
    def byte_size : Int32
      @bits.size
    end

    # Size of the underlying bitset in bits.
    def bit_size : Int64
      @num_bits.to_i64
    end

    # Returns `true` if no bits are set in the filter.
    def empty? : Bool
      @bits.all?(&.==(0_u8))
    end

    # Resets all bits in the filter to zero.
    def clear : Nil
      @bits.fill(0_u8)
    end

    # Returns a deep copy of this filter.
    def dup : Filter
      Filter.new(@num_bits, @num_hashes, @bits.dup)
    end

    # Returns `true` if *other* has identical parameters and bitset contents.
    def ==(other : Filter) : Bool
      @num_bits == other.num_bits && @num_hashes == other.num_hashes && @bits == other.bits
    end

    # Adds a byte-slice key to the filter.
    @[AlwaysInline]
    def add(key : Bytes) : Nil
      h1, h2 = Filter.double_hash(key)
      add_hashes(h1, h2)
    end

    # Adds a UTF-8 string key to the filter.
    @[AlwaysInline]
    def add(key : String) : Nil
      add(key.to_slice)
    end

    # Zero-allocation insert using precomputed `(h1, h2)` hashes from `Filter.double_hash`.
    @[AlwaysInline]
    def add_hashes(h1 : UInt64, h2 : UInt64) : Nil
      ptr = @bits.to_unsafe
      m = @num_bits.to_u64!.to_u128
      h = h1
      i = 0
      k = @num_hashes
      while i < k
        bit_idx = ((h.to_u128 &* m) >> 64).to_i32!
        ptr[bit_idx >> 3] |= (1_u8 << (bit_idx & 7))
        h &+= h2
        i += 1
      end
    end

    # Zero-allocation insert using precomputed `(h1, h2)` hashes.
    # Returns `true` if at least one bit flipped from `0` to `1` (the key was
    # definitely not present before), or `false` if all bits were already set.
    @[AlwaysInline]
    def add_hashes?(h1 : UInt64, h2 : UInt64) : Bool
      ptr = @bits.to_unsafe
      m = @num_bits.to_u64!.to_u128
      h = h1
      i = 0
      k = @num_hashes
      newly_set = false
      while i < k
        bit_idx = ((h.to_u128 &* m) >> 64).to_i32!
        byte_idx = bit_idx >> 3
        mask = 1_u8 << (bit_idx & 7)
        b = ptr[byte_idx]
        if (b & mask) == 0_u8
          ptr[byte_idx] = b | mask
          newly_set = true
        end
        h &+= h2
        i += 1
      end
      newly_set
    end

    # Returns `false` if *key* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def might_contain?(key : Bytes) : Bool
      h1, h2 = Filter.double_hash(key)
      might_contain_hashes?(h1, h2)
    end

    # Returns `false` if *key* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def might_contain?(key : String) : Bool
      might_contain?(key.to_slice)
    end

    # Zero-allocation probe using precomputed `(h1, h2)` hashes from `Filter.double_hash`.
    # Evaluates probes branchlessly to avoid branch misprediction stalls on misses
    # while allowing out-of-order memory-level parallelism across bit probes.
    @[AlwaysInline]
    def might_contain_hashes?(h1 : UInt64, h2 : UInt64) : Bool
      ptr = @bits.to_unsafe
      m = @num_bits.to_u64!.to_u128
      h = h1
      i = 0
      k = @num_hashes
      acc = 1_u8
      while i < k
        bit_idx = ((h.to_u128 &* m) >> 64).to_i32!
        acc &= (ptr[bit_idx >> 3] >> (bit_idx & 7))
        h &+= h2
        i += 1
      end
      acc != 0_u8
    end

    # Merges *other* into `self` via bitwise OR. Both filters must have identical
    # `num_bits` and `num_hashes`.
    def merge(other : Filter) : self
      unless @num_bits == other.num_bits && @num_hashes == other.num_hashes
        raise ArgumentError.new(
          "Cannot merge Filter(num_bits=#{other.num_bits}, num_hashes=#{other.num_hashes}) " \
          "into Filter(num_bits=#{@num_bits}, num_hashes=#{@num_hashes})"
        )
      end
      n = @bits.size
      dst = @bits.to_unsafe
      src = other.bits.to_unsafe
      i = 0
      while i < n
        dst[i] |= src[i]
        i += 1
      end
      self
    end

    # Serializes the Bloom filter into a compact binary byte slice.
    def to_bytes : Bytes
      buf = Bytes.new(HEADER_SIZE + @bits.size)
      buf[0] = @num_hashes.to_u8
      IO::ByteFormat::LittleEndian.encode(@num_bits.to_u32, buf[1, 4])
      IO::ByteFormat::LittleEndian.encode(@bits.size.to_u32, buf[5, 4])
      @bits.copy_to(buf + HEADER_SIZE) unless @bits.empty?
      buf
    end

    # Deserializes a `Filter` from bytes produced by `#to_bytes`.
    def self.from_bytes(bytes : Bytes) : Filter
      if bytes.size < HEADER_SIZE
        raise CorruptionError.new("Truncated BloomFilter header: expected at least #{HEADER_SIZE} bytes, got #{bytes.size}")
      end

      num_hashes = bytes[0].to_i32
      num_bits_u32 = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[1, 4])
      byte_len_u32 = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[5, 4])

      expected_byte_len = (num_bits_u32.to_u64 + 7_u64) // 8_u64
      if num_hashes < 1 || num_bits_u32 == 0_u32 ||
         num_bits_u32 > Int32::MAX.to_u32 || byte_len_u32 > Int32::MAX.to_u32 ||
         byte_len_u32.to_u64 != expected_byte_len
        raise CorruptionError.new(
          "Corrupted BloomFilter header (num_hashes=#{num_hashes}, num_bits=#{num_bits_u32}, byte_len=#{byte_len_u32})"
        )
      end

      total_required = HEADER_SIZE.to_u64 + byte_len_u32.to_u64
      if bytes.size.to_u64 < total_required
        raise CorruptionError.new("Truncated BloomFilter bitset: expected #{total_required} bytes, got #{bytes.size}")
      end

      byte_len = byte_len_u32.to_i32
      bits = Bytes.new(byte_len)
      bytes[HEADER_SIZE, byte_len].copy_to(bits)
      new(num_bits_u32.to_i32, num_hashes, bits)
    end

    @[AlwaysInline]
    private def self.read_u64_le(ptr : Pointer(UInt8)) : UInt64
      {% if flag?(:big_endian) %}
        ptr[0].to_u64 |
          (ptr[1].to_u64 << 8) |
          (ptr[2].to_u64 << 16) |
          (ptr[3].to_u64 << 24) |
          (ptr[4].to_u64 << 32) |
          (ptr[5].to_u64 << 40) |
          (ptr[6].to_u64 << 48) |
          (ptr[7].to_u64 << 56)
      {% else %}
        v = uninitialized UInt64
        Intrinsics.memcpy(pointerof(v).as(Void*), ptr.as(Void*), 8_u64, false)
        v
      {% end %}
    end

    # Computes two independent 64-bit hashes:
    # - `h1`: 64-bit FNV-1a finalized with SplitMix64 avalanche
    # - `h2`: 64-bit Murmur-style mix finalized with MurmurHash3 fmix64 (forced odd)
    @[AlwaysInline]
    def self.double_hash(key : Bytes) : {UInt64, UInt64}
      ptr = key.to_unsafe
      len = key.size
      len_u64 = len.to_u64!

      h1 = 0xcbf29ce484222325_u64
      h2 = 0x9e3779b97f4a7c15_u64 ^ len_u64

      i = 0
      limit = len - 8
      while i <= limit
        word = read_u64_le(ptr + i)
        h1 = (h1 ^ word) &* 0x100000001b3_u64

        k = word &* 0x87c37b91114253d5_u64
        k = (k << 31) | (k >> 33)
        k &*= 0x4cf5ad432745937f_u64
        h2 ^= k
        h2 = ((h2 << 27) | (h2 >> 37)) &* 5_u64 &+ 0x52dce729_u64
        i += 8
      end

      while i < len
        b = ptr[i].to_u64
        h1 = (h1 ^ b) &* 0x100000001b3_u64
        h2 = (h2 ^ (b &+ 0x9e3779b97f4a7c15_u64)) &* 0xff51afd7ed558ccd_u64
        h2 = (h2 << 13) | (h2 >> 51)
        i += 1
      end

      # SplitMix64 finalizer for h1
      h1 ^= h1 >> 30
      h1 &*= 0xbf58476d1ce4e5b9_u64
      h1 ^= h1 >> 27
      h1 &*= 0x94d049bb133111eb_u64
      h1 ^= h1 >> 31

      # MurmurHash3 fmix64 finalizer for h2
      h2 ^= len_u64
      h2 ^= h2 >> 33
      h2 &*= 0xff51afd7ed558ccd_u64
      h2 ^= h2 >> 33
      h2 &*= 0xc4ceb9fe1a85ec53_u64
      h2 ^= h2 >> 33
      h2 |= 1_u64

      {h1, h2}
    end

    # Convenience overload of `.double_hash` for UTF-8 strings.
    @[AlwaysInline]
    def self.double_hash(key : String) : {UInt64, UInt64}
      double_hash(key.to_slice)
    end
  end
end
