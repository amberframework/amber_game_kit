#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/check_release_tag.rb TAG [SHARD_YML]
#
# Passes when the release tag TAG (`vX.Y.Z`, or `refs/tags/vX.Y.Z` as
# GITHUB_REF gives it) names the version that `shard.yml` at the tagged
# commit carries, so a lockfile that pins the tag reads that version
# (kit#10). SHARD_YML defaults to the repository's own shard.yml.
# CI runs it on every `v*` tag push (.github/workflows/release-tag.yml).
require 'yaml'

module CheckReleaseTag
  TAG_PATTERN = /\Av(\d+\.\d+\.\d+)\z/.freeze
  DEFAULT_SHARD_YML = File.expand_path('../shard.yml', __dir__)

  class Refusal < StandardError
  end

  # Returns the version both name, or raises Refusal saying what differs.
  def self.check(tag, shard_yml_path)
    tag_name = tag.to_s.sub(%r{\Arefs/tags/}, '')
    raise Refusal, 'no tag given: pass the release tag, such as v0.1.4' if tag_name.empty?

    match = TAG_PATTERN.match(tag_name)
    raise Refusal, "tag #{tag_name} is not a release tag vX.Y.Z" unless match

    tag_version = match[1]
    raise Refusal, "#{shard_yml_path} does not exist" unless File.file?(shard_yml_path)

    manifest = YAML.safe_load(File.read(shard_yml_path, encoding: 'UTF-8'))
    shard_version = manifest.is_a?(Hash) ? manifest['version'] : nil
    raise Refusal, "#{shard_yml_path} has no version:" if shard_version.nil? || shard_version.to_s.empty?

    unless shard_version.to_s == tag_version
      raise Refusal, "tag #{tag_name} names version #{tag_version}, but #{shard_yml_path} says version: #{shard_version}; " \
                     'set version: in shard.yml in the release pull request and tag its merge commit (CONTRIBUTING.md, Releases)'
    end

    tag_version
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.empty? || ARGV.size > 2
    warn 'usage: ruby scripts/check_release_tag.rb TAG [SHARD_YML]'
    exit 2
  end
  begin
    version = CheckReleaseTag.check(ARGV[0], ARGV[1] || CheckReleaseTag::DEFAULT_SHARD_YML)
    puts "tag v#{version} matches shard.yml version: #{version}"
  rescue CheckReleaseTag::Refusal => e
    warn "release tag check failed: #{e.message}"
    exit 1
  end
end
