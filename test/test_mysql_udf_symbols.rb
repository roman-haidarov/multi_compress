# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"

class TestMysqlUdfSymbols < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  UDF = File.join(ROOT, "mysql_udf")

  def test_makefile_keeps_vendored_zstd_private
    makefile = File.read(File.join(UDF, "Makefile"))

    assert_includes makefile, "-fvisibility=hidden"
    assert_includes makefile, "-DZSTDLIB_VISIBLE="
    assert_includes makefile, "--version-script=$(UDF_EXPORT_MAP)"
    assert_match(/\$\(ZSTD_CFLAGS\) \$\(ZSTD_PRIVATE_FLAGS\)/, makefile)

    exports = File.read(File.join(UDF, "multi_compress_mysql.exports"))
    assert_includes exports, "multi_compress_db_*;"
    assert_includes exports, "local:"
  end

  def test_built_udf_exports_only_udf_entry_points
    skip "ELF symbol check requires Linux" unless RUBY_PLATFORM.include?("linux")
    %w[make nm readelf].each { |tool| skip "#{tool} is unavailable" unless tool_available?(tool) }

    Dir.mktmpdir("mcdb-udf-build") do |build|
      _out, err, status = Open3.capture3("make", "-C", UDF, "udf", "BUILD=#{build}")
      assert status.success?, err

      library = File.join(build, "multi_compress_mysql.so")
      exports, = Open3.capture2("nm", "-D", "--defined-only", library)
      names = exports.lines.map { |line| line.split.last }
      refute_empty names
      assert names.all? { |name| name.start_with?("multi_compress_db_") }, names.join(", ")
      assert_includes names, "multi_compress_db_decompress_dict_init"

      relocations, = Open3.capture2("readelf", "-rW", library)
      refute_match(/\bZSTD_/, relocations, "UDF still resolves ZSTD_* symbols at load time")
    end
  end

  private

  def tool_available?(tool)
    system(tool, "--version", out: File::NULL, err: File::NULL)
  rescue Errno::ENOENT
    false
  end
end
