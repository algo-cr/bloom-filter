module BloomFilter
  # Scalable Bloom filter (Almeida et al., 2007) built over a chain of
  # `BloomFilter::Filter` layers.
  #
  # Automatically appends a new, larger, and tighter filter layer whenever the
  # active layer reaches capacity, keeping the overall false-positive rate
  # bounded by `P0 / (1 - r)` (e.g. `2 * P0` for `tightening_ratio = 0.5`)
  # without requiring the final cardinality to be known in advance.
  #
  # Wire format (`#to_bytes` / `.from_bytes`):
  # `[magic:"SBF1"][growth_factor:i64 LE][tightening_ratio:f64 LE][layer_count:u32 LE]`
  # followed by `layer_count` records of:
  # `[capacity:i64 LE][false_positive_rate:f64 LE][count:i64 LE][filter_len:u32 LE][Filter#to_bytes]`
  #
  # ```
  # bf = BloomFilter::Scalable.new(initial_capacity: 1_000, false_positive_rate: 0.01)
  # bf.add("user-1")            # => true
  # bf.add("user-1")            # => false
  # bf.might_contain?("user-1") # => true
  # ```
  class Scalable
    DEFAULT_INITIAL_CAPACITY    = 1024_i64
    DEFAULT_FALSE_POSITIVE_RATE =     0.01
    DEFAULT_GROWTH_FACTOR       =    2_i64
    DEFAULT_TIGHTENING_RATIO    =      0.5
    MIN_LAYER_CAPACITY          =   16_i64
    MIN_ERROR_RATE              =     1e-7
    MAX_ERROR_RATE              =      0.5

    MAGIC       = "SBF1".to_slice
    HEADER_SIZE = 24 # 4 (magic) + 8 (growth) + 8 (tightening) + 4 (layer_count)
    LAYER_META  = 28 # 8 (capacity) + 8 (error_rate) + 8 (count) + 4 (filter_len)

    # A single fixed-capacity layer inside a `Scalable` Bloom filter.
    class Layer
      getter filter : Filter
      getter capacity : Int64
      getter false_positive_rate : Float64
      getter count : Int64

      def self.create(capacity : Int64, false_positive_rate : Float64) : Layer
        cap = Math.max(MIN_LAYER_CAPACITY, capacity)
        err = false_positive_rate.clamp(MIN_ERROR_RATE, MAX_ERROR_RATE)
        filter_cap = Math.min(cap, Int32::MAX.to_i64).to_i32
        filter = Filter.from_capacity(filter_cap, false_positive_rate: err)
        new(filter, cap, err, 0_i64)
      end

      def initialize(@filter : Filter, @capacity : Int64, @false_positive_rate : Float64, @count : Int64 = 0_i64)
      end

      def full? : Bool
        @count >= @capacity
      end

      @[AlwaysInline]
      def might_contain_hashes?(h1 : UInt64, h2 : UInt64) : Bool
        @filter.might_contain_hashes?(h1, h2)
      end

      @[AlwaysInline]
      def add_hashes(h1 : UInt64, h2 : UInt64) : Bool
        newly_set = @filter.add_hashes?(h1, h2)
        @count &+= 1_i64 if newly_set
        newly_set
      end

      def byte_size : Int64
        @filter.byte_size.to_i64
      end

      def dup : Layer
        Layer.new(@filter.dup, @capacity, @false_positive_rate, @count)
      end

      def ==(other : Layer) : Bool
        @capacity == other.capacity &&
          @false_positive_rate == other.false_positive_rate &&
          @count == other.count &&
          @filter == other.filter
      end
    end

    getter layers : Array(Layer)
    getter growth_factor : Int64
    getter tightening_ratio : Float64

    # Creates a new `Scalable` Bloom filter with a single initial layer.
    def initialize(
      initial_capacity : Int64 = DEFAULT_INITIAL_CAPACITY,
      false_positive_rate : Float64 = DEFAULT_FALSE_POSITIVE_RATE,
      @growth_factor : Int64 = DEFAULT_GROWTH_FACTOR,
      @tightening_ratio : Float64 = DEFAULT_TIGHTENING_RATIO,
    )
      raise ArgumentError.new("initial_capacity must be > 0") if initial_capacity <= 0
      if false_positive_rate <= 0.0 || false_positive_rate >= 1.0 || false_positive_rate.nan?
        raise ArgumentError.new("false_positive_rate must be in (0, 1)")
      end
      raise ArgumentError.new("growth_factor must be >= 1") if @growth_factor < 1
      if @tightening_ratio <= 0.0 || @tightening_ratio > 1.0 || @tightening_ratio.nan?
        raise ArgumentError.new("tightening_ratio must be in (0, 1]")
      end

      @layers = [Layer.create(initial_capacity, false_positive_rate)]
    end

    # :nodoc:
    protected def initialize(@layers : Array(Layer), @growth_factor : Int64, @tightening_ratio : Float64)
    end

    # Total number of items recorded across all layers.
    def count : Int64
      total = 0_i64
      @layers.each { |l| total &+= l.count }
      total
    end

    # Number of active filter layers.
    def layer_count : Int32
      @layers.size
    end

    # Total raw bitset bytes allocated across all layers.
    def byte_size : Int64
      total = 0_i64
      @layers.each { |l| total &+= l.byte_size }
      total
    end

    # Returns `true` if no items have been inserted.
    def empty? : Bool
      @layers.all? { |l| l.count == 0_i64 && l.filter.empty? }
    end

    # Resets the filter back to a single empty initial layer.
    def clear : Nil
      first = @layers.first
      @layers.clear
      @layers << Layer.create(first.capacity, first.false_positive_rate)
    end

    # Returns a deep copy of this scalable filter.
    def dup : Scalable
      Scalable.new(@layers.map(&.dup), @growth_factor, @tightening_ratio)
    end

    # Returns `true` if *other* has identical parameters and layer contents.
    def ==(other : Scalable) : Bool
      @growth_factor == other.growth_factor &&
        @tightening_ratio == other.tightening_ratio &&
        @layers == other.layers
    end

    # Inserts *key* into the scalable filter.
    # Returns `true` if the key was likely not already present, or `false` if
    # an existing layer already matched it.
    @[AlwaysInline]
    def add(key : Bytes) : Bool
      h1, h2 = Filter.double_hash(key)
      add_hashes(h1, h2)
    end

    # Inserts UTF-8 string *key* into the scalable filter.
    @[AlwaysInline]
    def add(key : String) : Bool
      add(key.to_slice)
    end

    # Zero-allocation insert using precomputed `(h1, h2)` hashes from `Filter.double_hash`.
    def add_hashes(h1 : UInt64, h2 : UInt64) : Bool
      return false if might_contain_hashes?(h1, h2)

      active = @layers.last
      if active.full?
        next_cap = active.capacity &* @growth_factor
        next_cap = Int32::MAX.to_i64 if next_cap <= 0 || next_cap > Int32::MAX.to_i64
        next_err = active.false_positive_rate * @tightening_ratio
        active = Layer.create(next_cap, next_err)
        @layers << active
      end

      active.add_hashes(h1, h2)
    end

    # Returns `false` if *key* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def might_contain?(key : Bytes) : Bool
      h1, h2 = Filter.double_hash(key)
      might_contain_hashes?(h1, h2)
    end

    # Returns `false` if UTF-8 string *key* is definitely absent; `true` if it may be present.
    @[AlwaysInline]
    def might_contain?(key : String) : Bool
      might_contain?(key.to_slice)
    end

    # Alias for `#might_contain?`.
    @[AlwaysInline]
    def includes?(key : Bytes | String) : Bool
      might_contain?(key)
    end

    # Zero-allocation probe across all layers using precomputed `(h1, h2)` hashes.
    @[AlwaysInline]
    def might_contain_hashes?(h1 : UInt64, h2 : UInt64) : Bool
      # Check newest layers first? Actually older layers often hold more hot items,
      # and layers.size is tiny (typically 1..10).
      i = 0
      n = @layers.size
      while i < n
        return true if @layers.unsafe_fetch(i).might_contain_hashes?(h1, h2)
        i &+= 1
      end
      false
    end

    # Serializes the scalable filter and all of its layers into a binary byte slice.
    def to_bytes : Bytes
      filter_blobs = @layers.map(&.filter.to_bytes)
      total_size = HEADER_SIZE
      filter_blobs.each { |b| total_size += LAYER_META + b.size }

      buf = Bytes.new(total_size)
      MAGIC.copy_to(buf)
      IO::ByteFormat::LittleEndian.encode(@growth_factor, buf[4, 8])
      IO::ByteFormat::LittleEndian.encode(@tightening_ratio, buf[12, 8])
      IO::ByteFormat::LittleEndian.encode(@layers.size.to_u32, buf[20, 4])

      pos = HEADER_SIZE
      @layers.each_with_index do |layer, i|
        blob = filter_blobs[i]
        IO::ByteFormat::LittleEndian.encode(layer.capacity, buf[pos, 8])
        IO::ByteFormat::LittleEndian.encode(layer.false_positive_rate, buf[pos + 8, 8])
        IO::ByteFormat::LittleEndian.encode(layer.count, buf[pos + 16, 8])
        IO::ByteFormat::LittleEndian.encode(blob.size.to_u32, buf[pos + 24, 4])
        pos += LAYER_META
        blob.copy_to(buf + pos)
        pos += blob.size
      end

      buf
    end

    # Deserializes a `Scalable` filter from bytes produced by `#to_bytes`.
    def self.from_bytes(bytes : Bytes) : Scalable
      if bytes.size < HEADER_SIZE
        raise CorruptionError.new("Truncated Scalable BloomFilter header: expected at least #{HEADER_SIZE} bytes, got #{bytes.size}")
      end

      unless bytes[0, 4] == MAGIC
        raise CorruptionError.new("Invalid Scalable BloomFilter magic header")
      end

      growth_factor = IO::ByteFormat::LittleEndian.decode(Int64, bytes[4, 8])
      tightening_ratio = IO::ByteFormat::LittleEndian.decode(Float64, bytes[12, 8])
      layer_count = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[20, 4])

      if growth_factor < 1 || tightening_ratio <= 0.0 || tightening_ratio > 1.0 || tightening_ratio.nan? || layer_count == 0_u32
        raise CorruptionError.new("Corrupted Scalable BloomFilter header parameters")
      end

      layers = Array(Layer).new(layer_count.to_i32)
      pos = HEADER_SIZE
      layer_count.times do
        if pos + LAYER_META > bytes.size
          raise CorruptionError.new("Truncated Scalable BloomFilter layer header")
        end

        capacity = IO::ByteFormat::LittleEndian.decode(Int64, bytes[pos, 8])
        error_rate = IO::ByteFormat::LittleEndian.decode(Float64, bytes[pos + 8, 8])
        count = IO::ByteFormat::LittleEndian.decode(Int64, bytes[pos + 16, 8])
        filter_len = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[pos + 24, 4])
        pos += LAYER_META

        if capacity < 1 || count < 0 || error_rate <= 0.0 || error_rate >= 1.0 || error_rate.nan?
          raise CorruptionError.new("Corrupted Scalable BloomFilter layer metadata")
        end
        if filter_len.to_u64 > (bytes.size - pos).to_u64
          raise CorruptionError.new("Truncated Scalable BloomFilter layer payload")
        end

        filter = Filter.from_bytes(bytes[pos, filter_len.to_i32])
        pos += filter_len.to_i32
        layers << Layer.new(filter, capacity, error_rate, count)
      end

      new(layers, growth_factor, tightening_ratio)
    end
  end
end
