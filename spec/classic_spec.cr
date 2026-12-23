require "./spec_helper"

describe BloomFilter::Filter do
  it "validates constructor parameters and computes sizing" do
    expect_raises(ArgumentError) { BloomFilter::Filter.new(100, 0) }
    expect_raises(ArgumentError) { BloomFilter::Filter.new(100, -3) }
    expect_raises(ArgumentError) { BloomFilter::Filter.from_capacity(0, 0.01) }
    expect_raises(ArgumentError) { BloomFilter::Filter.from_capacity(-5, 0.01) }
    expect_raises(ArgumentError) { BloomFilter::Filter.from_capacity(100, 0.0) }
    expect_raises(ArgumentError) { BloomFilter::Filter.from_capacity(100, 1.0) }
    expect_raises(ArgumentError) { BloomFilter::Filter.from_capacity(100, Float64::NAN) }

    tiny = BloomFilter::Filter.new(0, 1)
    tiny.num_bits.should eq(BloomFilter::Filter::MIN_BITS)
    tiny.byte_size.should eq(BloomFilter::Filter::MIN_BITS // 8)
    tiny.bit_size.should eq(BloomFilter::Filter::MIN_BITS.to_i64)
    tiny.num_hashes.should eq(1)
    tiny.empty?.should be_true

    bf = BloomFilter::Filter.new(1000, 10)
    bf.num_bits.should eq(10_000)
    bf.byte_size.should eq(1_250)
    bf.num_hashes.should eq(7)
    bf.empty?.should be_true
  end

  it "has zero false negatives across keys, empty slices, strings, and precomputed hashes" do
    n = 10_000
    keys = Array(Bytes).new(n) { |i| "key-#{i}".to_slice }
    bf = BloomFilter::Filter.build(keys, bits_per_key: 10)
    bf.empty?.should be_false

    keys.each do |k|
      bf.might_contain?(k).should be_true
      h1, h2 = BloomFilter::Filter.double_hash(k)
      bf.might_contain_hashes?(h1, h2).should be_true
    end

    # Empty key, embedded null bytes, long key (> 8 bytes), and String overloads
    bf.add(Bytes.empty)
    bf.add(Bytes[0_u8, 1_u8, 0_u8, 255_u8])
    bf.add("a-longer-key-spanning-multiple-64-bit-words-0123456789")
    bf.add_hashes(*BloomFilter::Filter.double_hash("prehashed-key"))

    bf.might_contain?(Bytes.empty).should be_true
    bf.might_contain?(Bytes[0_u8, 1_u8, 0_u8, 255_u8]).should be_true
    bf.might_contain?("a-longer-key-spanning-multiple-64-bit-words-0123456789").should be_true
    bf.might_contain?("prehashed-key").should be_true

    copy = bf.dup
    copy.should eq(bf)
    copy.clear
    copy.empty?.should be_true
    copy.might_contain?("key-0").should be_false
  end

  it "meets target false positive rates empirically at 1% and 0.1%" do
    [{10_000, 0.01}, {10_000, 0.001}].each do |n, target_fpr|
      bf = BloomFilter::Filter.from_capacity(n, target_fpr)
      n.times { |i| bf.add("present-key-#{i}".to_slice) }

      # Zero false negatives
      n.times { |i| bf.might_contain?("present-key-#{i}".to_slice).should be_true }

      probes = 50_000
      false_positives = 0
      probes.times do |i|
        false_positives += 1 if bf.might_contain?("absent-key-#{i}".to_slice)
      end

      observed_fpr = false_positives.to_f64 / probes.to_f64
      observed_fpr.should be <= target_fpr * 1.5
    end
  end

  it "produces deterministic, well-mixed double_hash outputs across alignments and lengths" do
    samples = [
      Bytes.empty,
      "a".to_slice,
      "ab".to_slice,
      "1234567".to_slice,
      "12345678".to_slice,
      "123456789".to_slice,
      "the quick brown fox jumps over the lazy dog".to_slice,
    ]

    seen = Set({UInt64, UInt64}).new
    samples.each do |key|
      h1, h2 = BloomFilter::Filter.double_hash(key)
      # Deterministic across repeated calls
      BloomFilter::Filter.double_hash(key).should eq({h1, h2})
      # h2 is always forced odd so step sequences cover the full 64-bit ring
      (h2 & 1_u64).should eq(1_u64)
      seen.includes?({h1, h2}).should be_false
      seen << {h1, h2}

      # Unaligned slice produces identical hashes
      padded = Bytes.new(key.size + 3, 0xAA_u8)
      key.copy_to(padded + 1) unless key.empty?
      unaligned = padded[1, key.size]
      BloomFilter::Filter.double_hash(unaligned).should eq({h1, h2})
    end
  end

  it "satisfies merge associativity, commutativity, idempotence, and partition equivalence" do
    a = BloomFilter::Filter.new(4_000, 10)
    b = BloomFilter::Filter.new(4_000, 10)
    c = BloomFilter::Filter.new(4_000, 10)
    whole = BloomFilter::Filter.new(4_000, 10)

    3_000.times do |i|
      key = "elem-#{i}".to_slice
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

    # Mismatched num_bits or num_hashes cannot merge
    expect_raises(ArgumentError) { a.dup.merge(BloomFilter::Filter.new(2_000, 10)) }
    expect_raises(ArgumentError) { a.dup.merge(BloomFilter::Filter.new(4_000, 14)) }
  end

  it "round-trips through binary serialization and rejects malformed or truncated payloads" do
    keys = (0...500).map { |i| "item-#{i}".to_slice }
    bf = BloomFilter::Filter.build(keys, bits_per_key: 12)
    bf.add(Bytes.empty)

    raw = bf.to_bytes
    raw.size.should eq(BloomFilter::Filter::HEADER_SIZE + bf.byte_size)
    raw[0].to_i32.should eq(bf.num_hashes)
    IO::ByteFormat::LittleEndian.decode(UInt32, raw[1, 4]).should eq(bf.num_bits.to_u32)
    IO::ByteFormat::LittleEndian.decode(UInt32, raw[5, 4]).should eq(bf.byte_size.to_u32)

    restored = BloomFilter::Filter.from_bytes(raw)
    restored.should eq(bf)
    restored.num_bits.should eq(bf.num_bits)
    restored.num_hashes.should eq(bf.num_hashes)
    restored.byte_size.should eq(bf.byte_size)
    restored.might_contain?(Bytes.empty).should be_true
    keys.each { |k| restored.might_contain?(k).should be_true }

    # Mutating raw buffer does not mutate restored filter
    raw[BloomFilter::Filter::HEADER_SIZE] ^= 0xFF_u8
    restored.should eq(bf)

    # Empty & truncated headers
    expect_raises(BloomFilter::Error) { BloomFilter::Filter.from_bytes(Bytes.empty) }
    expect_raises(BloomFilter::CorruptionError) { BloomFilter::Filter.from_bytes(Bytes[1_u8, 2_u8, 3_u8]) }
    expect_raises(BloomFilter::Error) { BloomFilter::Filter.from_bytes(Bytes.new(8, 0_u8)) }

    # num_hashes = 0
    bad_hashes = bf.to_bytes
    bad_hashes[0] = 0_u8
    expect_raises(BloomFilter::Error, /Corrupted/) { BloomFilter::Filter.from_bytes(bad_hashes) }

    # num_bits = 0
    bad_bits = Bytes.new(BloomFilter::Filter::HEADER_SIZE, 0_u8)
    bad_bits[0] = 3_u8
    expect_raises(BloomFilter::Error, /Corrupted/) { BloomFilter::Filter.from_bytes(bad_bits) }

    # byte_len mismatch against num_bits
    bad_len = bf.to_bytes
    IO::ByteFormat::LittleEndian.encode((bf.byte_size + 4).to_u32, bad_len[5, 4])
    expect_raises(BloomFilter::Error, /Corrupted/) { BloomFilter::Filter.from_bytes(bad_len) }

    # Overflowing UInt32 values in header (> Int32::MAX)
    huge_header = Bytes.new(BloomFilter::Filter::HEADER_SIZE, 0_u8)
    huge_header[0] = 7_u8
    IO::ByteFormat::LittleEndian.encode(0xFFFF_FFF8_u32, huge_header[1, 4])
    IO::ByteFormat::LittleEndian.encode(0x1FFF_FFFF_u32, huge_header[5, 4])
    expect_raises(BloomFilter::Error, /Corrupted/) { BloomFilter::Filter.from_bytes(huge_header) }

    # Truncated bitset body
    valid = bf.to_bytes
    expect_raises(BloomFilter::Error, /Truncated/) { BloomFilter::Filter.from_bytes(valid[0, valid.size - 1]) }
  end
end
