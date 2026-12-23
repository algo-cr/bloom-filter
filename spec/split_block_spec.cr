require "./spec_helper"

describe BloomFilter::SplitBlock do
  it "exposes SplitBlockBloomFilter alias" do
    BloomFilter::SplitBlockBloomFilter.should eq(BloomFilter::SplitBlock)
    bf = BloomFilter::SplitBlockBloomFilter.from_capacity(100, 0.01)
    bf.should be_a(BloomFilter::SplitBlock)
  end

  it "validates constructor parameters" do
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.new(0) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.new(-4) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.new(2, Slice(UInt32).new(8, 0_u32)) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.from_capacity(0, 0.01) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.from_capacity(-10, 0.01) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.from_capacity(100, 0.0) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.from_capacity(100, 1.0) }
    expect_raises(ArgumentError) { BloomFilter::SplitBlock.from_capacity(100, Float64::NAN) }

    bf = BloomFilter::SplitBlock.from_capacity(1_000, 0.01)
    # Power-of-2 block count
    (bf.num_blocks & (bf.num_blocks - 1)).should eq(0)
  end

  it "matches official XXH64 reference vectors and typed-value byte equivalence" do
    prime32 = 2654435761_u64
    BloomFilter::SplitBlock.xxhash64("").should eq(0xEF46DB3751D8E999_u64)
    BloomFilter::SplitBlock.xxhash64("", prime32).should eq(0xAC75FDA2929B17EF_u64)
    BloomFilter::SplitBlock.xxhash64("a").should eq(0xD24EC4F1A98C6E5B_u64)
    BloomFilter::SplitBlock.xxhash64("abc").should eq(0x44BC2CF5AD770999_u64)
    BloomFilter::SplitBlock.xxhash64("The quick brown fox jumps over the lazy dog").should eq(0x0B242D361FDA71BC_u64)
    BloomFilter::SplitBlock.xxhash64("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef!").should eq(0x2020B26DBC09CEE8_u64)

    # xxhash64_u64 matches hashing little-endian 8-byte representation
    [0_u64, 1_u64, 42_u64, 0x0123456789ABCDEF_u64, UInt64::MAX].each do |v|
      buf = Bytes.new(8)
      IO::ByteFormat::LittleEndian.encode(v, buf)
      BloomFilter::SplitBlock.xxhash64_u64(v).should eq(BloomFilter::SplitBlock.xxhash64(buf))
    end
  end

  it "has zero false negatives across all value types" do
    bf = BloomFilter::SplitBlock.from_capacity(10_000, 0.01)
    bf.empty?.should be_true
    bf.byte_size.should eq(bf.num_blocks * 32)
    bf.bit_size.should eq(bf.num_blocks.to_i64 * 256)

    bf.add("alpha")
    bf.add(Bytes[10_u8, 20_u8, 30_u8])
    bf.add(Bytes.empty)
    bf.add(-123_i64)
    bf.add(456_u64)
    bf.add(3.14_f64)
    bf.add(true)
    bf.add(false)
    bf.add_hash(0x123456789ABCDEF0_u64)

    bf.empty?.should be_false
    bf.includes?("alpha").should be_true
    bf.includes?(Bytes[10_u8, 20_u8, 30_u8]).should be_true
    bf.includes?(Bytes.empty).should be_true
    bf.includes?(-123_i64).should be_true
    bf.includes?(456_u64).should be_true
    bf.includes?(3.14_f64).should be_true
    bf.includes?(true).should be_true
    bf.includes?(false).should be_true
    bf.includes_hash?(0x123456789ABCDEF0_u64).should be_true

    10_000.times { |i| bf.add("key-#{i}") }
    10_000.times { |i| bf.includes?("key-#{i}").should be_true }

    copy = bf.dup
    copy.should eq(bf)
    copy.clear
    copy.empty?.should be_true
    copy.includes?("alpha").should be_false
  end

  it "meets target false positive rates empirically at 1% and 0.1%" do
    [{10_000, 0.01}, {10_000, 0.001}].each do |n, target_fpr|
      bf = BloomFilter::SplitBlock.from_capacity(n, target_fpr)
      n.times { |i| bf.add(i.to_u64) }

      # Zero false negatives
      n.times { |i| bf.includes?(i.to_u64).should be_true }

      probes = 50_000
      false_positives = 0
      probes.times do |i|
        false_positives += 1 if bf.includes?((n + i + 1_000_000).to_u64)
      end

      observed_fpr = false_positives.to_f64 / probes.to_f64
      observed_fpr.should be <= target_fpr * 1.5
    end
  end

  it "satisfies merge associativity, commutativity, idempotence, and partition equivalence" do
    a = BloomFilter::SplitBlock.new(64)
    b = BloomFilter::SplitBlock.new(64)
    c = BloomFilter::SplitBlock.new(64)
    whole = BloomFilter::SplitBlock.new(64)

    3_000.times do |i|
      key = "elem-#{i}"
      whole.add(key)
      case i % 3
      when 0 then a.add(key)
      when 1 then b.add(key)
      else        c.add(key)
      end
    end

    a.dup.merge(b).should eq(b.dup.merge(a))
    left = a.dup.merge(b).merge(c)
    right = a.dup.merge(b.dup.merge(c))
    left.should eq(right)
    left.should eq(whole)
    a.dup.merge(a).should eq(a)

    expect_raises(ArgumentError) do
      a.dup.merge(BloomFilter::SplitBlock.new(32))
    end
  end

  it "round-trips through raw Parquet-compatible bytes and framed serialization, rejecting malformed payloads" do
    bf = BloomFilter::SplitBlock.from_capacity(2_000, 0.01)
    2_000.times { |i| bf.add("row-#{i}") }

    raw = bf.raw_bytes
    raw.size.should eq(bf.byte_size)
    bf_from_raw = BloomFilter::SplitBlock.from_raw_bytes(raw)
    bf_from_raw.should eq(bf)

    framed = bf.serialize
    framed.size.should eq(BloomFilter::SplitBlock::HEADER_SIZE + bf.byte_size)
    IO::ByteFormat::LittleEndian.decode(UInt32, framed[0, 4]).should eq(BloomFilter::SplitBlock::MAGIC)
    IO::ByteFormat::LittleEndian.decode(UInt32, framed[4, 4]).should eq(bf.num_blocks.to_u32)

    bf_from_framed = BloomFilter::SplitBlock.deserialize(framed)
    bf_from_framed.should eq(bf)

    # Raw payload rejections
    expect_raises(BloomFilter::Error) { BloomFilter::SplitBlock.from_raw_bytes(Bytes.empty) }
    expect_raises(BloomFilter::Error) { BloomFilter::SplitBlock.from_raw_bytes(Bytes.new(31)) }
    expect_raises(BloomFilter::Error) { BloomFilter::SplitBlock.from_raw_bytes(Bytes.new(33)) }

    # Framed payload rejections
    expect_raises(BloomFilter::Error, /Truncated/) { BloomFilter::SplitBlock.deserialize(Bytes.empty) }
    expect_raises(BloomFilter::Error, /Truncated/) { BloomFilter::SplitBlock.deserialize(Bytes.new(4)) }
    expect_raises(BloomFilter::Error, /magic/) { BloomFilter::SplitBlock.deserialize(Bytes.new(40, 0_u8)) }

    zero_blocks = Bytes.new(8, 0_u8)
    IO::ByteFormat::LittleEndian.encode(BloomFilter::SplitBlock::MAGIC, zero_blocks[0, 4])
    expect_raises(BloomFilter::Error, /num_blocks/) { BloomFilter::SplitBlock.deserialize(zero_blocks) }

    # Truncated & trailing-bytes framed payloads
    expect_raises(BloomFilter::Error, /payload size/) { BloomFilter::SplitBlock.deserialize(framed[0, framed.size - 4]) }
    with_trailing = Bytes.new(framed.size + 4, 0_u8)
    framed.copy_to(with_trailing)
    expect_raises(BloomFilter::Error, /payload size/) { BloomFilter::SplitBlock.deserialize(with_trailing) }
  end
end
