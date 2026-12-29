require "json"
require "../src/bloom-filter"

module BenchHarness
  record Result,
    name : String,
    iterations : Int32,
    min_ms : Float64,
    median_ms : Float64,
    p95_ms : Float64,
    ops_per_sec : Float64,
    throughput : Float64,
    unit : String

  def self.run(
    name : String,
    units_per_iter : Float64,
    unit : String,
    warmup : Int32 = 3,
    iterations : Int32 = 15,
    reps : Int32 = 1,
    &block : -> UInt64
  ) : Result
    sink = 0_u64
    warmup.times do
      reps.times { sink &+= yield }
    end

    samples = Array(Float64).new(iterations)
    iterations.times do
      t0 = Time.instant
      reps.times { sink &+= yield }
      elapsed_ms = (Time.instant - t0).total_milliseconds / reps.to_f64
      samples << elapsed_ms
    end

    raise "unreachable" if sink == 0xDEAD_BEEF_CAFE_BABE_u64 && samples.empty?

    sorted = samples.sort
    n = sorted.size
    min_ms = sorted.first
    median_ms = n.odd? ? sorted[n // 2] : (sorted[n // 2 - 1] + sorted[n // 2]) / 2.0
    p95_idx = Math.min(n - 1, ((0.95 * n).ceil.to_i - 1).clamp(0, n - 1))
    p95_ms = sorted[p95_idx]
    ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
    throughput = units_per_iter * ops_per_sec

    Result.new(name, iterations, min_ms, median_ms, p95_ms, ops_per_sec, throughput, unit)
  end

  private def self.round_ms(v : Float64) : Float64
    v < 0.1 ? v.round(6) : v.round(4)
  end

  def self.emit(shard : String, results : Array(Result), json_mode : Bool) : Nil
    if json_mode
      JSON.build(STDOUT) do |json|
        json.object do
          json.field "shard", shard
          json.field "benchmarks" do
            json.array do
              results.each do |r|
                json.object do
                  json.field "name", r.name
                  json.field "iterations", r.iterations
                  json.field "min_ms", round_ms(r.min_ms)
                  json.field "median_ms", round_ms(r.median_ms)
                  json.field "p95_ms", round_ms(r.p95_ms)
                  json.field "ops_per_sec", r.ops_per_sec.round(2)
                  json.field "throughput", r.throughput.round(3)
                  json.field "unit", r.unit
                end
              end
            end
          end
        end
      end
      STDOUT.puts
    else
      puts "=== #{shard} ==="
      printf "%-30s %5s %10s %10s %10s %12s %18s\n",
        "Benchmark", "Iters", "Min (ms)", "Med (ms)", "P95 (ms)", "Ops/s", "Throughput"
      puts "-" * 101
      results.each do |r|
        printf "%-30s %5d %10.4f %10.4f %10.4f %12.1f %12.2f %s\n",
          r.name, r.iterations, r.min_ms, r.median_ms, r.p95_ms, r.ops_per_sec, r.throughput, r.unit
      end
    end
  end
end

json_mode = ARGV.includes?("--json")
results = [] of BenchHarness::Result

n = 100_000
present_keys = Array(Bytes).new(n) { |i| "key-#{i.to_s.rjust(8, '0')}".to_slice }
absent_keys = Array(Bytes).new(n) { |i| "miss-#{i.to_s.rjust(8, '0')}".to_slice }

# 1. BloomFilter::Filter (classic double-hashed bit-array)
results << BenchHarness.run("filter_build_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  bf = BloomFilter::Filter.build(present_keys, bits_per_key: 10)
  bf.bits[0].to_u64
end

filter_reuse = BloomFilter::Filter.new(n, 10)
results << BenchHarness.run("filter_insert_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  filter_reuse.clear
  present_keys.each { |k| filter_reuse.add(k) }
  filter_reuse.bits[0].to_u64
end

filter_built = BloomFilter::Filter.build(present_keys, bits_per_key: 10)

results << BenchHarness.run("filter_probe_hit_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  hits = 0_u64
  present_keys.each { |k| hits &+= 1_u64 if filter_built.might_contain?(k) }
  hits
end

results << BenchHarness.run("filter_probe_miss_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  hits = 0_u64
  absent_keys.each { |k| hits &+= 1_u64 if filter_built.might_contain?(k) }
  hits
end

# 2. BloomFilter::SplitBlock (cache-line-aligned 256-bit Parquet-compatible)
results << BenchHarness.run("split_block_build_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  sb = BloomFilter::SplitBlock.from_capacity(n, 0.01)
  present_keys.each { |k| sb.add(k) }
  sb.words[0].to_u64
end

sb_reuse = BloomFilter::SplitBlock.from_capacity(n, 0.01)
results << BenchHarness.run("split_block_insert_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  sb_reuse.clear
  present_keys.each { |k| sb_reuse.add(k) }
  sb_reuse.words[0].to_u64
end

sb_built = BloomFilter::SplitBlock.from_capacity(n, 0.01)
present_keys.each { |k| sb_built.add(k) }

results << BenchHarness.run("split_block_probe_hit_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  hits = 0_u64
  present_keys.each { |k| hits &+= 1_u64 if sb_built.includes?(k) }
  hits
end

results << BenchHarness.run("split_block_probe_miss_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  hits = 0_u64
  absent_keys.each { |k| hits &+= 1_u64 if sb_built.includes?(k) }
  hits
end

# 3. BloomFilter::Scalable (auto-growing chain of Filter layers)
results << BenchHarness.run("scalable_insert_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  sbf = BloomFilter::Scalable.new(initial_capacity: 10_000, false_positive_rate: 0.01)
  present_keys.each { |k| sbf.add(k) }
  sbf.count.to_u64
end

sbf_built = BloomFilter::Scalable.new(initial_capacity: 10_000, false_positive_rate: 0.01)
present_keys.each { |k| sbf_built.add(k) }

results << BenchHarness.run("scalable_probe_hit_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  hits = 0_u64
  present_keys.each { |k| hits &+= 1_u64 if sbf_built.might_contain?(k) }
  hits
end

results << BenchHarness.run("scalable_probe_miss_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  hits = 0_u64
  absent_keys.each { |k| hits &+= 1_u64 if sbf_built.might_contain?(k) }
  hits
end

BenchHarness.emit("bloom-filter", results, json_mode)
