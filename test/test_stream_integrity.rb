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
