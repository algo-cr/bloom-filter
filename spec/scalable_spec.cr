require "./spec_helper"

describe BloomFilter::Scalable do
  it "inserts items, reports newly added vs existing, and has zero false negatives" do
    bf = BloomFilter::Scalable.new(initial_capacity: 64, false_positive_rate: 0.01)
    bf.empty?.should be_true
    bf.layer_count.should eq 1

    200.times do |i|
      bf.add("item-#{i}").should be_true
    end

    bf.empty?.should be_false
    bf.layer_count.should be >= 2
    bf.count.should eq 200_i64

    # Re-adding existing items returns false and does not inflate count
    50.times do |i|
      bf.add("item-#{i}").should be_false
    end
    bf.count.should eq 200_i64

    # Zero false negatives
    200.times do |i|
      bf.might_contain?("item-#{i}").should be_true
      bf.includes?("item-#{i}").should be_true
    end
  end

  it "keeps false positive rate bounded as layers grow" do
    bf = BloomFilter::Scalable.new(initial_capacity: 500, false_positive_rate: 0.01)
    5_000.times { |i| bf.add("present-#{i}") }
    bf.layer_count.should be >= 4

    false_positives = 0
    10_000.times do |i|
      false_positives += 1 if bf.might_contain?("absent-#{i}")
    end
    # Theoretical upper bound for p0=0.01, r=0.5 is ~0.02 (2%); allow margin for randomness
    (false_positives / 10_000.0).should be < 0.03
  end

  it "round-trips through binary serialization and rejects corrupted data" do
    bf = BloomFilter::Scalable.new(initial_capacity: 32, false_positive_rate: 0.01)
    150.times { |i| bf.add("key-#{i}") }

    raw = bf.to_bytes
    restored = BloomFilter::Scalable.from_bytes(raw)
    restored.should eq bf
    restored.layer_count.should eq bf.layer_count
    restored.count.should eq bf.count
    150.times { |i| restored.might_contain?("key-#{i}").should be_true }

    expect_raises(BloomFilter::CorruptionError) do
      BloomFilter::Scalable.from_bytes(Bytes[0, 1, 2])
    end
    expect_raises(BloomFilter::CorruptionError) do
      bad = raw.dup
      bad[0] = 'X'.ord.to_u8
      BloomFilter::Scalable.from_bytes(bad)
    end
    expect_raises(BloomFilter::CorruptionError) do
      BloomFilter::Scalable.from_bytes(raw[0, raw.size - 5])
    end
  end

  it "supports dup, clear, and zero-allocation hash probing" do
    bf = BloomFilter::Scalable.new(initial_capacity: 32)
    h1, h2 = BloomFilter::Filter.double_hash("hello")
    bf.add_hashes(h1, h2).should be_true
    bf.might_contain_hashes?(h1, h2).should be_true
    bf.add_hashes(h1, h2).should be_false

    copy = bf.dup
    copy.should eq bf
    copy.add("world").should be_true
    bf.might_contain?("world").should be_false

    bf.clear
    bf.empty?.should be_true
    bf.layer_count.should eq 1
    bf.count.should eq 0_i64
  end

  it "validates constructor arguments" do
    expect_raises(ArgumentError) { BloomFilter::Scalable.new(initial_capacity: 0) }
    expect_raises(ArgumentError) { BloomFilter::Scalable.new(false_positive_rate: 0.0) }
    expect_raises(ArgumentError) { BloomFilter::Scalable.new(false_positive_rate: 1.0) }
    expect_raises(ArgumentError) { BloomFilter::Scalable.new(growth_factor: 0) }
    expect_raises(ArgumentError) { BloomFilter::Scalable.new(tightening_ratio: 0.0) }
  end
end
