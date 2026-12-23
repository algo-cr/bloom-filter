module BloomFilter
  # Base exception raised for invalid, truncated, or corrupted Bloom filter payloads.
  class Error < Exception
  end

  # Raised when serialized Bloom filter data fails header, magic, or size validation.
  class CorruptionError < Error
  end
end
