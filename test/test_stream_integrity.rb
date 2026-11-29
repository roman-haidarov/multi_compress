# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

class TestStreamIntegrity < Minitest::Test
  STREAM_ALGOS = %i[zstd brotli lz4].freeze

  def setup
    @text = (1..20_000).map { |i| "line #{i} #{i * 31 % 977}\n" }.join
  end

  def test_inflater_round_trips_complete_streams_in_any_chunking
    STREAM_ALGOS.each do |algo|
      stream = deflate_stream(algo, @text)

      assert_equal @text, inflate(algo, stream), "#{algo} whole stream"
      assert_equal @text, inflate(algo, stream, step: 1), "#{algo} byte by byte"
      assert_equal @text, inflate(algo, stream, step: 4093), "#{algo} odd chunks"
    end
  end

  def test_inflater_finish_raises_on_truncated_stream
    STREAM_ALGOS.each do |algo|
      stream = deflate_stream(algo, @text)

      [stream.byteslice(0, stream.bytesize / 2), stream.byteslice(0, stream.bytesize - 1)].each do |cut|
        error = assert_raises(MultiCompress::DataError, "#{algo} accepted #{cut.bytesize} bytes") do
          inflate(algo, cut)
        end
        assert_match(/truncated/, error.message)
      end
    end
  end

  def test_inflater_finish_without_input_is_still_allowed
    STREAM_ALGOS.each do |algo|
      assert_equal "", MultiCompress::Inflater.new(algo: algo).finish
    end
  end

  def test_inflater_reset_forgets_a_truncated_stream
    stream = deflate_stream(:zstd, @text)
    inflater = MultiCompress::Inflater.new(algo: :zstd)
    inflater.write(stream.byteslice(0, 100))
    inflater.reset

    assert_equal @text, inflater.write(stream) + inflater.finish
  end

  def test_reader_raises_on_truncated_stream
    STREAM_ALGOS.each do |algo|
      cut = deflate_stream(algo, @text).then { |s| s.byteslice(0, s.bytesize / 2) }

      assert_raises(MultiCompress::DataError, "#{algo} Reader#read") do
        MultiCompress::Reader.new(StringIO.new(cut), algo: algo).read
      end
      assert_raises(MultiCompress::DataError, "#{algo} Reader#read(length)") do
        MultiCompress::Reader.new(StringIO.new(cut), algo: algo).read(1 << 30)
      end
      assert_raises(MultiCompress::DataError, "#{algo} Reader#each_line") do
        MultiCompress::Reader.new(StringIO.new(cut), algo: algo).each_line { |_line| nil }
      end
    end
  end

  def test_zstd_decompress_without_content_size_raises_on_truncated_frame
    stream = deflate_stream(:zstd, @text)

    error = assert_raises(MultiCompress::DataError) do
      MultiCompress.decompress(stream.byteslice(0, stream.bytesize - 3), algo: :zstd)
    end
    assert_match(/truncated/, error.message)
  end

  def test_zstd_concatenated_frames_decode_completely
    stream = deflate_stream(:zstd, @text)
    doubled = @text * 2

    assert_equal doubled, MultiCompress.decompress(stream + stream, algo: :zstd)
    assert_equal doubled, inflate(:zstd, stream + stream)
    assert_equal doubled, MultiCompress::Reader.new(StringIO.new(stream + stream), algo: :zstd).read
  end

  def test_zstd_garbage_after_frame_is_rejected
    stream = deflate_stream(:zstd, @text)

    assert_raises(MultiCompress::DataError) { MultiCompress.decompress(stream + "GARBAGE!", algo: :zstd) }
    assert_raises(MultiCompress::DataError) { inflate(:zstd, stream + "GARBAGE!") }
  end

  def test_zstd_output_exactly_at_limit_is_accepted
    stream = deflate_stream(:zstd, @text)
    limit = @text.bytesize

    assert_equal @text, MultiCompress.decompress(stream, algo: :zstd, max_output_size: limit)
    assert_equal @text, inflate(:zstd, stream, step: 1000, max_output_size: limit)
    assert_raises(MultiCompress::DataError) do
      MultiCompress.decompress(stream, algo: :zstd, max_output_size: limit - 1)
    end
    assert_raises(MultiCompress::DataError) { inflate(:zstd, stream, max_output_size: limit - 1) }
  end

  def test_zstd_oneshot_decodes_every_frame_with_a_content_size
    alpha = MultiCompress.compress("alpha", algo: :zstd)
    beta = MultiCompress.compress("beta", algo: :zstd)
    empty = MultiCompress.compress("", algo: :zstd)
    skippable = [0x184D2A50, 4].pack("V2") + "skip"

    assert_equal "alphabeta", MultiCompress.decompress(alpha + beta, algo: :zstd)
    assert_equal "alpha", MultiCompress.decompress(alpha + empty, algo: :zstd)
    assert_equal "alpha", MultiCompress.decompress(skippable + alpha, algo: :zstd)
    assert_equal "alpha", MultiCompress.decompress(alpha + skippable, algo: :zstd)
  end

  def test_lz4_concatenated_blocks_decode_completely
    alpha = MultiCompress.compress("alpha", algo: :lz4)
    beta = MultiCompress.compress("beta", algo: :lz4)
    joined = alpha + beta

    assert_equal "alphabeta", MultiCompress.decompress(joined, algo: :lz4)
    assert_equal "alphabeta", MultiCompress.decompress(joined)
    assert_equal "alphabeta", inflate(:lz4, joined)
    assert_equal "alphabeta", MultiCompress::Reader.new(StringIO.new(joined), algo: :lz4).read
  end

  def test_brotli_concatenated_streams_are_rejected
    alpha = deflate_stream(:brotli, "alpha")
    beta = deflate_stream(:brotli, "beta")
    joined = alpha + beta

    assert_raises(MultiCompress::DataError) { MultiCompress.decompress(joined, algo: :brotli) }
    assert_raises(MultiCompress::DataError) { inflate(:brotli, joined) }
    assert_raises(MultiCompress::DataError) do
      MultiCompress::Reader.new(StringIO.new(joined), algo: :brotli).read
    end
  end

  def test_lz4_and_brotli_reject_trailing_garbage
    %i[lz4 brotli].each do |algo|
      stream = deflate_stream(algo, @text)
      dirty = stream + "GARBAGE!"

      assert_raises(MultiCompress::DataError, "#{algo} one-shot") do
        MultiCompress.decompress(dirty, algo: algo)
      end
      assert_raises(MultiCompress::DataError, "#{algo} inflater") { inflate(algo, dirty) }
    end
  end

  def test_lz4_requires_an_end_marker
    stream = deflate_stream(:lz4, @text)
    without_marker = stream.byteslice(0, stream.bytesize - 4)
    truncated_second = stream + without_marker.byteslice(0, 12)

    [without_marker, truncated_second].each do |cut|
      assert_raises(MultiCompress::DataError) { MultiCompress.decompress(cut, algo: :lz4) }
      assert_raises(MultiCompress::DataError) { inflate(:lz4, cut) }
    end
  end

  def test_lz4_accepts_an_output_that_lands_on_the_limit
    raw = "hello" * 200
    stream = deflate_stream(:lz4, raw)
    body = stream.byteslice(0, stream.bytesize - 4)
    marker = stream.byteslice(stream.bytesize - 4, 4)
    output = +"".b
    inflater = MultiCompress::Inflater.new(algo: :lz4, max_output_size: raw.bytesize, max_ratio: nil)

    output << inflater.write(body)
    output << inflater.write(marker)
    output << inflater.finish

    assert_equal raw, output
  ensure
    inflater&.close
  end

  def test_legacy_empty_lz4_block_still_decompresses
    legacy = [0, 1].pack("V2") + "\x00" + [0].pack("V")

    assert_equal "\x00\x00\x00\x00".b, MultiCompress.compress("", algo: :lz4)
    assert_equal "", MultiCompress.decompress(legacy, algo: :lz4)
    assert_equal "", inflate(:lz4, legacy)
    assert_nil MultiCompress::Reader.new(StringIO.new(legacy), algo: :lz4).read
  end

  def test_legacy_empty_lz4_block_inside_a_concatenation
    legacy = [0, 1].pack("V2") + "\x00" + [0].pack("V")
    joined = legacy + MultiCompress.compress("payload", algo: :lz4) + legacy

    assert_equal "payload", MultiCompress.decompress(joined, algo: :lz4)
    assert_equal "payload", MultiCompress.decompress(joined)
    assert_equal "payload", inflate(:lz4, joined)

    one_byte_at_a_time = MultiCompress::Inflater.new(algo: :lz4)
    out = joined.each_char.map { |byte| one_byte_at_a_time.write(byte) }.join
    out << one_byte_at_a_time.finish
    assert_equal "payload", out
  ensure
    one_byte_at_a_time&.close
  end

  def test_lz4_frames_decode_every_concatenated_frame
    alpha = MultiCompress.compress("alpha", algo: :lz4, format: :frame)
    beta = MultiCompress.compress("beta", algo: :lz4, format: :frame)
    skippable = [0x184D2A50, 4].pack("V2") + "skip"

    assert_equal "alphabeta", MultiCompress.decompress(alpha + beta, algo: :lz4)
    assert_equal "alphabeta", MultiCompress.decompress(alpha + beta)
    assert_equal "alphabeta", MultiCompress.decompress(alpha + skippable + beta, algo: :lz4)
  end

  def test_lz4_frames_reject_trailing_garbage_and_truncation
    alpha = MultiCompress.compress("alpha" * 100, algo: :lz4, format: :frame)

    [alpha + "GARBAGE!", alpha + "GA", alpha.byteslice(0, alpha.bytesize - 2)].each do |bad|
      assert_raises(MultiCompress::DataError) { MultiCompress.decompress(bad, algo: :lz4) }
    end
  end

  def test_empty_lz4_stream_then_block_is_not_mistaken_for_legacy
    rng = Random.new(42)
    payload = nil
    5000.times do
      rnd = rng.bytes(rng.rand(40..400))
      x = rnd + rnd.byteslice(0, rng.rand(8..60))
      orig, comp = MultiCompress.compress(x, algo: :lz4).unpack("V2")
      if comp == orig - 4
        payload = x
        break
      end
    end
    skip "no payload with comp_size == orig_size - 4" unless payload

    joined = MultiCompress.compress("", algo: :lz4) + MultiCompress.compress(payload, algo: :lz4)
    assert_equal payload, MultiCompress.decompress(joined, algo: :lz4)
    assert_equal payload, inflate(:lz4, joined)
  end

  def test_brotli_accepts_an_output_that_lands_on_the_limit
    raw = "hello" * 200
    deflater = MultiCompress::Deflater.new(algo: :brotli)
    head = deflater.write(raw) + deflater.flush
    tail = deflater.finish
    deflater.close
    inflater = MultiCompress::Inflater.new(algo: :brotli, max_output_size: raw.bytesize, max_ratio: nil)

    output = inflater.write(head)
    assert_equal raw.bytesize, output.bytesize
    output << inflater.write(tail)
    output << inflater.finish

    assert_equal raw, output
  ensure
    inflater&.close
  end

  def test_reader_reraises_a_stream_error
    STREAM_ALGOS.each do |algo|
      text = (1..40).map { |i| "line #{i}\n" }.join
      cut = deflate_stream(algo, text).byteslice(0, deflate_stream(algo, text).bytesize / 2)
      reader = MultiCompress::Reader.new(StringIO.new(cut), algo: algo)

      error = assert_raises(MultiCompress::DataError, "#{algo} first gets") do
        loop { break if reader.gets.nil? }
      end
      again = assert_raises(MultiCompress::DataError, "#{algo} second gets") { reader.gets }
      assert_equal error.message, again.message

      sized = MultiCompress::Reader.new(StringIO.new(cut), algo: algo)
      assert_raises(MultiCompress::DataError, "#{algo} read(n)") { sized.read(1 << 20) }
      assert_raises(MultiCompress::DataError, "#{algo} second read") { sized.read(4) }
    end
  end

  def test_reader_eof_after_a_full_read
    STREAM_ALGOS.each do |algo|
      reader = MultiCompress::Reader.new(StringIO.new(deflate_stream(algo, @text)), algo: algo)

      assert_equal @text, reader.read
      assert_predicate reader, :eof?
    end
  end

  def test_reader_rejects_an_overlapping_call_without_consuming_input
    STREAM_ALGOS.each do |algo|
      source = StringIO.new(deflate_stream(algo, @text))
      io = Object.new
      overlapping = []
      io.define_singleton_method(:read) do |n|
        begin
          @reader.read(1)
        rescue MultiCompress::StreamError => e
          overlapping << e.message
        end
        source.read(n)
      end
      reader = MultiCompress::Reader.new(io, algo: algo)
      io.instance_variable_set(:@reader, reader)

      assert_equal @text, reader.read, algo.to_s
      refute_empty overlapping, algo.to_s
      assert(overlapping.all? { |m| m.include?("already in progress") }, overlapping.inspect)
    end
  end

  def test_a_failed_write_makes_the_stream_unusable_until_reset
    STREAM_ALGOS.each do |algo|
      inflater = MultiCompress::Inflater.new(algo: algo)
      assert_raises(MultiCompress::DataError, algo.to_s) { inflater.write("\xFF".b * 64) }
      assert_raises(MultiCompress::StreamError, algo.to_s) { inflater.write(deflate_stream(algo, "x")) }
      assert_raises(MultiCompress::StreamError, algo.to_s) { inflater.finish }

      inflater.reset
      assert_equal @text, inflater.write(deflate_stream(algo, @text)) + inflater.finish, algo.to_s
    ensure
      inflater&.close
    end
  end

  def test_a_conversion_error_does_not_break_the_stream
    deflater = MultiCompress::Deflater.new(algo: :zstd)
    assert_raises(TypeError) { deflater.write(nil) }
    assert_equal "ok", MultiCompress.decompress(deflater.write("ok") + deflater.finish, algo: :zstd)
  ensure
    deflater&.close
  end

  def test_reset_reopens_a_closed_stream
    STREAM_ALGOS.each do |algo|
      deflater = MultiCompress::Deflater.new(algo: algo)
      deflater.close
      deflater.reset
      stream = deflater.write(@text) + deflater.finish

      inflater = MultiCompress::Inflater.new(algo: algo)
      inflater.close
      inflater.reset
      assert_equal @text, inflater.write(stream) + inflater.finish, algo.to_s
    ensure
      deflater&.close
      inflater&.close
    end
  end

  def test_brotli_deflater_with_a_dictionary_across_writes_and_resets
    samples = 200.times.map { |i| "user_id=#{i}&session=abcdef#{i}&action=login&ts=170000#{i}" }
    dict = MultiCompress::Dictionary.new(samples.join * 20, algo: :brotli)
    payload = "user_id=42&session=abcdef42&action=login&ts=17000042" * 50
    deflater = MultiCompress::Deflater.new(algo: :brotli, dictionary: dict, level: 11)

    3.times do |round|
      GC.start
      out = deflater.write(payload.byteslice(0, 1000)) + deflater.write(payload.byteslice(1000..)) +
            deflater.finish
      assert_equal payload, MultiCompress.decompress(out, algo: :brotli, dictionary: dict), "round #{round}"
      round == 1 ? (deflater.close; deflater.reset) : deflater.reset
    end
  ensure
    deflater&.close
  end

  def test_reader_does_not_remember_errors_that_are_not_about_the_stream
    reader = MultiCompress::Reader.new(StringIO.new(deflate_stream(:zstd, @text)), algo: :zstd)
    inflater = reader.instance_variable_get(:@inflater)
    calls = 0
    inflater.define_singleton_method(:write) do |chunk|
      calls += 1
      raise MultiCompress::StreamError, "transient" if calls == 1

      super(chunk)
    end

    assert_raises(MultiCompress::StreamError) { reader.read(10) }
    assert_nil reader.instance_variable_get(:@error)
  end

  private

  def deflate_stream(algo, data)
    deflater = MultiCompress::Deflater.new(algo: algo)
    stream = deflater.write(data) + deflater.finish
    deflater.close
    stream
  end

  def inflate(algo, data, step: nil, **opts)
    inflater = MultiCompress::Inflater.new(algo: algo, **opts)
    output = +"".b
    if step
      (0...data.bytesize).step(step) { |offset| output << inflater.write(data.byteslice(offset, step)) }
    else
      output << inflater.write(data)
    end
    output << inflater.finish
  ensure
    inflater&.close
  end
end
