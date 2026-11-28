# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

class TestVendoredVersions < Minitest::Test
  VENDORED_MANIFEST = File.expand_path("../ext/multi_compress/vendor/.vendored", __dir__)

  def test_manifest_pins_zstd_to_1_6_0
    manifest = File.read(VENDORED_MANIFEST)
    versions = manifest.lines(chomp: true).to_h do |line|
      name, version = line.split("=", 2)
      [name, version]
    end

    assert_equal "1.6.0", versions.fetch("zstd")
  end

  def test_runtime_uses_zstd_1_6_0
    assert_equal "1.6.0", MultiCompress.version(:zstd)
  end

  def test_manifest_pins_brotli_to_1_2_1
    manifest = File.read(VENDORED_MANIFEST)
    versions = manifest.lines(chomp: true).to_h do |line|
      name, version = line.split("=", 2)
      [name, version]
    end

    assert_equal "1.2.1", versions.fetch("brotli")
  end

  def test_runtime_uses_brotli_1_2_1
    assert_equal "1.2.1", MultiCompress.version(:brotli)
  end

  def test_vendored_extension_exports_only_ruby_initializer
    skip "symbol table check requires macOS or Linux" unless RUBY_PLATFORM.match?(/darwin|linux/)

    extension = $LOADED_FEATURES.find do |path|
      File.basename(path) == "multi_compress.#{RbConfig::CONFIG.fetch('DLEXT')}"
    end
    refute_nil extension

    command = RUBY_PLATFORM.include?("darwin") ? %w[nm -gU] : %w[nm -D --defined-only]
    output, status = Open3.capture2(*command, extension)
    assert status.success?

    exports = output.lines.map { |line| line.split.last.delete_prefix("_") }
    assert_equal ["Init_multi_compress"], exports

    imports, = Open3.capture2(*(RUBY_PLATFORM.include?("darwin") ? %w[nm -gu] : %w[nm -D --undefined-only]),
                              extension)
    refute_match(/\bZSTD_/, imports, "the extension must not import zstd symbols (e.g. ZSTD_trace_*)")
  rescue Errno::ENOENT
    skip "nm is unavailable"
  end
end
