# frozen_string_literal: true

require_relative "test_helper"

class TestStringLock < Minitest::Test
  def test_another_thread_cannot_change_the_input_during_decompress
    raw = Random.new(3).bytes(8 * 1024 * 1024)
    compressed = MultiCompress.compress(raw, algo: :zstd)
    race_mutation(compressed) do |input|
      assert_equal raw, MultiCompress.decompress(input, algo: :zstd)
    end
  end

  def test_another_thread_cannot_change_the_input_during_lz4_compress
    raw = Random.new(4).bytes(8 * 1024 * 1024)
    race_mutation(raw) do |input|
      out = MultiCompress.compress(input, algo: :lz4)
      assert_equal raw, MultiCompress.decompress(out, algo: :lz4)
    end
  end

  def test_one_frozen_input_can_be_used_by_many_threads_at_once
    raw = Random.new(5).bytes(4 * 1024 * 1024).freeze
    blob = MultiCompress.compress(raw, algo: :zstd).freeze

    errors = Queue.new
    threads = 4.times.map do
      Thread.new do
        5.times do
          MultiCompress.compress(raw, algo: :zstd)
          errors << :mismatch unless MultiCompress.decompress(blob, algo: :zstd) == raw
        rescue StandardError => e
          errors << e
        end
      end
    end
    threads.each(&:join)

    assert errors.empty?, "concurrent readers failed: #{errors.size.times.map { errors.pop }.inspect}"
  end

  def test_one_mutable_input_can_be_used_by_many_threads_at_once
    raw = Random.new(6).bytes(4 * 1024 * 1024)
    shared = raw.dup

    errors = Queue.new
    threads = 4.times.map do
      Thread.new do
        5.times do
          out = MultiCompress.compress(shared, algo: :zstd)
          errors << :mismatch unless MultiCompress.decompress(out, algo: :zstd) == raw
        rescue StandardError => e
          errors << e
        end
      end
    end
    threads.each(&:join)

    assert errors.empty?, "concurrent readers failed: #{errors.size.times.map { errors.pop }.inspect}"
    shared << "still mutable"
  end

  def test_a_neighbor_fiber_cannot_change_the_input_during_decompress
    skip "requires Async and Fiber::Scheduler" unless MultiCompressTestSupport.async_available?
    skip "Skipped under ASAN: CRuby Thread/Fiber runtime issue" if ENV["MULTI_COMPRESS_SKIP_FIBER_SCHEDULER_TESTS"] == "1"

    raw = Random.new(5).bytes(2 * 1024 * 1024)
    compressed = MultiCompress.compress(raw, algo: :zstd)
    out = nil
    refused = 0

    Async do |task|
      racer = task.async do
        loop do
          Async::Task.current.sleep(0)
          begin
            compressed.clear
            compressed << "garbage"
          rescue RuntimeError => e
            raise unless e.message.match?(/locked/i)

            refused += 1
          end
        end
      end

      begin
        out = MultiCompress.decompress(compressed, algo: :zstd)
      ensure
        racer.stop
      end
    end

    assert_equal raw, out
    assert_operator refused, :>, 0, "the neighbor fiber never ran while decompress waited"
  end

  private

  def race_mutation(input)
    copy = input.dup
    stop = false
    mutations = 0
    go = Queue.new
    racer = Thread.new do
      go.pop
      until stop
        begin
          copy.clear
          copy << "x" * 64
        rescue RuntimeError => e
          raise unless e.message.match?(/locked/i)
        end
        mutations += 1
        Thread.pass
      end
    end

    Thread.pass until racer.status == "sleep"
    begin
      go << true
      yield copy
    ensure
      stop = true
      racer.join
    end

    assert_operator mutations, :>, 0, "the other thread never ran during the codec call"
  end
end
