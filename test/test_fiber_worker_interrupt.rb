# frozen_string_literal: true

require "tempfile"
require_relative "test_helper"

class TestFiberWorkerInterrupt < Minitest::Test
  class MiniScheduler
    def initialize
      @ready = []
      @blocked = {}
      @timers = []
      @lock = Thread::Mutex.new
      @woken = []
      @r, @w = IO.pipe
    end

    def fiber(&block)
      f = Fiber.new(blocking: false, &block)
      f.resume
      f
    end

    def block(_blocker, timeout = nil)
      f = Fiber.current
      @blocked[f] = true
      @timers << [now + timeout, f] if timeout
      Fiber.yield
    ensure
      @blocked.delete(f)
    end

    def unblock(_blocker, fiber)
      @lock.synchronize { @woken << fiber }
      @w.write_nonblock("x", exception: false)
    end

    def kernel_sleep(duration = nil)
      @timers << [now + (duration || 0), Fiber.current]
      Fiber.yield
    end

    def yield
      @ready << Fiber.current
      Fiber.yield
    end

    def io_wait(_io, _events, _timeout)
      raise NotImplementedError
    end

    def close
      run
      @r.close
      @w.close
    end

    def run
      loop do
        @lock.synchronize do
          @ready.concat(@woken)
          @woken.clear
        end
        due, @timers = @timers.partition { |t, _| t <= now }
        @ready.concat(due.map(&:last))
        if @ready.empty?
          break if @blocked.empty? && @timers.empty?

          wait = @timers.map(&:first).min
          IO.select([@r], nil, nil, wait ? [wait - now, 0].max : nil)
          @r.read_nonblock(1024, exception: false)
          next
        end
        f = @ready.shift
        f.resume if f.alive?
      end
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  def setup
    skip "requires Fiber.set_scheduler" unless Fiber.respond_to?(:set_scheduler)
    skip "Skipped under ASAN: CRuby Thread/Fiber runtime issue" if ENV["MULTI_COMPRESS_SKIP_FIBER_SCHEDULER_TESTS"] == "1"
  end

  def with_scheduler(&block)
    Thread.new do
      Fiber.set_scheduler(MiniScheduler.new)
      block.call
    end.join
  end

  def test_double_interrupt_waits_for_the_worker_and_keeps_the_input_locked
    raw = Random.new(9).bytes(32 * 1024 * 1024)
    blob = MultiCompress.compress(raw, algo: :zstd)
    events = []

    with_scheduler do
      victim = Fiber.schedule do
        MultiCompress.decompress(blob, algo: :zstd)
        events << :finished
      rescue Interrupt
        events << :interrupted
      end

      Fiber.schedule do
        2.times { victim.raise(Interrupt) if victim.alive? }
        begin
          blob.clear
          events << :input_released_early
        rescue RuntimeError => e
          events << (e.message.match?(/locked/i) ? :input_still_locked : e.message)
        end
        GC.start
      end
    end

    assert_equal %i[input_still_locked interrupted], events
    blob << "mutable again"
    assert_equal raw, MultiCompress.decompress(MultiCompress.compress(raw, algo: :zstd), algo: :zstd)
  end

  def test_interrupted_stream_write_marks_the_stream_unusable_until_reset
    raw = Random.new(5).bytes(4 * 1024 * 1024)

    %i[zstd brotli].each do |algo|
      deflater = MultiCompress::Deflater.new(algo: algo)
      stream = deflater.write(raw) + deflater.finish
      deflater.close
      head = stream.byteslice(0, stream.bytesize / 2)

      inflater = MultiCompress::Inflater.new(algo: algo)
      deflater = MultiCompress::Deflater.new(algo: algo)
      events = []
      with_scheduler do
        [[inflater, head], [deflater, raw]].each do |codec, input|
          victim = Fiber.schedule do
            codec.write(input)
            events << :completed
          rescue Interrupt
            events << :interrupted
          end
          Fiber.schedule { victim.raise(Interrupt) if victim.alive? }
        end
      end

      assert_equal %i[interrupted interrupted], events, algo.to_s
      [inflater, deflater].each do |codec|
        error = assert_raises(MultiCompress::StreamError, "#{algo} #{codec.class}") { codec.write("x") }
        assert_match(/call reset/, error.message)
        assert_raises(MultiCompress::StreamError) { codec.finish }
        codec.reset
      end

      assert_equal raw, inflater.write(stream) + inflater.finish, algo.to_s
      roundtrip = deflater.write(raw) + deflater.finish
      assert_equal raw, MultiCompress.decompress(roundtrip, algo: algo), algo.to_s
    ensure
      inflater&.close
      deflater&.close
    end
  end

  def test_writer_close_releases_the_io_when_finish_cannot_complete
    raw = Random.new(7).bytes(4 * 1024 * 1024)
    file = Tempfile.new("mc-writer-close")
    writer = MultiCompress::Writer.new(file, algo: :zstd)
    writer.instance_variable_set(:@owned_io, true)
    events = []

    with_scheduler do
      victim = Fiber.schedule do
        writer.write("hello")
        writer.flush
        writer.write(raw)
        events << :completed
      rescue Interrupt
        events << :interrupted
      end
      Fiber.schedule { victim.raise(Interrupt) if victim.alive? }
    end

    assert_equal [:interrupted], events
    error = assert_raises(MultiCompress::StreamError) { writer.close }
    assert_match(/call reset/, error.message)
    assert writer.closed?
    assert file.closed?
    assert_operator File.size(file.path), :>, 0
    assert_nil writer.close
    assert_raises(MultiCompress::StreamError) { writer.write("x") }
  ensure
    file.close unless file.closed?
    file.unlink
  end

  def test_writer_open_closes_the_file_when_write_is_interrupted
    raw = Random.new(8).bytes(4 * 1024 * 1024)
    file = Tempfile.new("mc-writer-open")
    path = file.path
    file.close!

    error = nil
    with_scheduler do
      victim = Fiber.schedule do
        MultiCompress::Writer.open(path) { |writer| writer.write(raw) }
      rescue Interrupt, MultiCompress::StreamError => e
        error = e
      end
      Fiber.schedule { victim.raise(Interrupt) if victim.alive? }
    end

    assert_instance_of MultiCompress::StreamError, error
    assert_match(/call reset/, error.message)
    assert_instance_of Interrupt, error.cause
    open_paths = Dir.children("/dev/fd").filter_map do |fd|
      File.readlink("/dev/fd/#{fd}")
    rescue SystemCallError
      nil
    end
    refute_includes open_paths, path
    assert File.exist?(path)
  ensure
    File.unlink(path) if path && File.exist?(path)
  end

  def test_neighbor_fiber_does_not_share_the_leased_dctx
    big_raw = Random.new(10).bytes(24 * 1024 * 1024)
    deflater = MultiCompress::Deflater.new(algo: :zstd)
    big = deflater.write(big_raw) + deflater.finish
    deflater.close
    small_raw = ("small " * 500).b
    small = MultiCompress.compress(small_raw, algo: :zstd)
    small_d = MultiCompress::Deflater.new(algo: :zstd)
    small_unknown = small_d.write(small_raw) + small_d.finish
    small_d.close

    results = {}
    with_scheduler do
      Fiber.schedule { results[:big] = MultiCompress.decompress(big, algo: :zstd) == big_raw }
      Fiber.schedule do
        ok = true
        200.times do
          ok &&= MultiCompress.decompress(small, algo: :zstd) == small_raw
          ok &&= MultiCompress.decompress(small_unknown, algo: :zstd) == small_raw
          sleep 0
        end
        results[:small] = ok
      end
    end

    assert_equal({ big: true, small: true }, results)
  end
end
