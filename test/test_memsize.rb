require "minitest/autorun"
require "multi_compress"
require "objspace"

class TestMemsize < Minitest::Test
  def test_dictionary_memsize_grows_after_zstd_warmup
    dict = MultiCompress::Dictionary.new(("dictionary-pattern-" * 512), algo: :zstd)
    payload = ("dictionary-pattern-" * 8_000) + ("payload-" * 4_000)

    before = ObjectSpace.memsize_of(dict)

    compressed = MultiCompress.compress(payload, algo: :zstd, level: 3, dictionary: dict)
    after_compress = ObjectSpace.memsize_of(dict)
    restored = MultiCompress.decompress(compressed, algo: :zstd, dictionary: dict)
    after_decompress = ObjectSpace.memsize_of(dict)

    assert_equal payload, restored
    assert_operator after_compress, :>, before
    assert_operator after_decompress, :>, after_compress
  end

  def test_unknown_size_zstd_output_is_not_over_allocated
    raw = Random.new(1).bytes(10_000)
    deflater = MultiCompress::Deflater.new(algo: :zstd)
    compressed = deflater.write(raw) + deflater.finish
    deflater.close

    out = MultiCompress.decompress(compressed, algo: :zstd)

    assert_equal raw, out
    assert_operator ObjectSpace.memsize_of(out), :<, out.bytesize * 2
  end
end
