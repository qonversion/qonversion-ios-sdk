# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'

class PrepareReleaseTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  SCRIPT = 'fastlane/prepare_release.rb'
  VERSION = 'Sources/SDKVersion.swift'

  def setup
    @dir = Dir.mktmpdir
    [SCRIPT, VERSION].each do |file|
      target = File.join(@dir, file)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.join(ROOT, file), target)
    end
    @path = File.join(@dir, VERSION)
    @source = File.read(@path)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def run_script(*args)
    output, status = Open3.capture2e(RbConfig.ruby, SCRIPT, *args, chdir: @dir)
    [status.success?, output]
  end

  def test_stable_version_and_preview
    versions = @source.scan(/^[ \t]*static let current: String = "([^"]+)"$/).flatten
    assert_equal 1, versions.length
    assert_match(/\A7\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/, versions.first)
    ok, output = run_script('7.12.34')
    assert ok, output
    assert_includes output, "#{versions.first} -> 7.12.34"
    assert_equal @source, File.read(@path)
  end

  def test_explicit_write_only_changes_the_version
    expected = @source.sub(/static let current: String = "[^"]+"/, 'static let current: String = "7.0.0"')
    File.write(@path, expected.sub('"7.0.0"', '"7.0.0-alpha.1"'))
    2.times do
      ok, output = run_script('7.0.0', '--write')
      assert ok, output
      assert_equal expected, File.read(@path)
    end
  end

  def test_rejects_prereleases_malformed_versions_and_other_majors
    %w[7.0.0-alpha.1 7.0.0-beta.1 7.0.0+build 7.00.1 7.1 6.18.0 8.0.0].each do |version|
      refute run_script(version, '--write').first, version
      assert_equal @source, File.read(@path)
    end
  end

  def test_rejects_missing_or_ambiguous_version_declarations
    ['', @source * 2].each do |source|
      File.write(@path, source)
      refute run_script('7.0.1', '--write').first
      assert_equal source, File.read(@path)
    end
  end
end
