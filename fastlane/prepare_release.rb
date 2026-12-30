# frozen_string_literal: true

module SDKRelease
  VERSION_FILE = 'Sources/SDKVersion.swift'
  VERSION_LINE = /^([ \t]*static let current: String = )"([^"\n]+)"$/
  STABLE_VERSION = /\A7\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
  ROOT = File.expand_path('..', __dir__)

  def self.prepare(version, write: false)
    raise ArgumentError, 'Expected a version such as 7.0.0' unless STABLE_VERSION.match?(version.to_s)

    path = File.join(ROOT, VERSION_FILE)
    source = File.read(path)
    matches = source.scan(VERSION_LINE)
    raise "Expected exactly one SDK version in #{VERSION_FILE}" unless matches.length == 1

    current = matches.first.last
    puts "#{VERSION_FILE}: #{current} -> #{version}"
    if write && current != version
      File.write(path, source.sub(VERSION_LINE) { "#{$1}\"#{version}\"" })
    end
  end
end

if $PROGRAM_NAME == __FILE__
  version, option = ARGV
  abort 'Usage: ruby fastlane/prepare_release.rb 7.x.y [--write]' unless (1..2).cover?(ARGV.length) && [nil, '--write'].include?(option)
  SDKRelease.prepare(version, write: option == '--write')
end
