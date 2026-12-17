#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/check_release_tag_test.rb
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'

class CheckReleaseTagTest < Minitest::Test
  SCRIPT = File.join(__dir__, 'check_release_tag.rb')

  def setup
    @root = Dir.mktmpdir
    @shard_yml = File.join(@root, 'shard.yml')
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def write_shard(text)
    File.write(@shard_yml, text)
  end

  def run_check(*arguments)
    output, status = Open3.capture2e(RbConfig.ruby, SCRIPT, *arguments)
    [output, status.exitstatus]
  end

  def test_passes_when_the_tag_names_shard_yml_version
    write_shard("name: amber_game_kit\nversion: 0.1.4\n")
    output, exit_status = run_check('v0.1.4', @shard_yml)
    assert_equal 0, exit_status, output
    assert_equal "tag v0.1.4 matches shard.yml version: 0.1.4\n", output
  end

  def test_passes_for_the_ref_form_github_gives
    write_shard("name: amber_game_kit\nversion: 0.1.4\n")
    _output, exit_status = run_check('refs/tags/v0.1.4', @shard_yml)
    assert_equal 0, exit_status
  end

  # The case kit#10 reported: tag v0.1.1 on a shard.yml that still said 0.1.0.
  def test_refuses_a_tag_one_patch_ahead_of_shard_yml
    write_shard("name: amber_game_kit\nversion: 0.1.0\n")
    output, exit_status = run_check('v0.1.1', @shard_yml)
    assert_equal 1, exit_status
    assert_equal "release tag check failed: tag v0.1.1 names version 0.1.1, but #{@shard_yml} says version: 0.1.0; " \
                 "set version: in shard.yml in the release pull request and tag its merge commit (CONTRIBUTING.md, Releases)\n", output
  end

  def test_refuses_a_tag_one_patch_behind_shard_yml
    write_shard("name: amber_game_kit\nversion: 0.1.5\n")
    output, exit_status = run_check('v0.1.4', @shard_yml)
    assert_equal 1, exit_status
    assert_includes output, 'tag v0.1.4 names version 0.1.4, but'
    assert_includes output, 'says version: 0.1.5;'
  end

  def test_refuses_a_tag_without_the_v
    write_shard("version: 0.1.4\n")
    output, exit_status = run_check('0.1.4', @shard_yml)
    assert_equal 1, exit_status
    assert_equal "release tag check failed: tag 0.1.4 is not a release tag vX.Y.Z\n", output
  end

  def test_refuses_a_pre_release_suffix
    write_shard("version: 0.1.4\n")
    output, exit_status = run_check('v0.1.4-rc1', @shard_yml)
    assert_equal 1, exit_status
    assert_equal "release tag check failed: tag v0.1.4-rc1 is not a release tag vX.Y.Z\n", output
  end

  def test_refuses_an_empty_tag
    write_shard("version: 0.1.4\n")
    output, exit_status = run_check('', @shard_yml)
    assert_equal 1, exit_status
    assert_equal "release tag check failed: no tag given: pass the release tag, such as v0.1.4\n", output
  end

  def test_refuses_a_shard_yml_without_a_version
    write_shard("name: amber_game_kit\n")
    output, exit_status = run_check('v0.1.4', @shard_yml)
    assert_equal 1, exit_status
    assert_equal "release tag check failed: #{@shard_yml} has no version:\n", output
  end

  def test_refuses_a_missing_shard_yml
    output, exit_status = run_check('v0.1.4', @shard_yml)
    assert_equal 1, exit_status
    assert_equal "release tag check failed: #{@shard_yml} does not exist\n", output
  end

  def test_prints_usage_without_a_tag
    output, exit_status = run_check
    assert_equal 2, exit_status
    assert_equal "usage: ruby scripts/check_release_tag.rb TAG [SHARD_YML]\n", output
  end

  # The repository's own shard.yml against the tag its version names.
  def test_this_repository_shard_yml_passes_for_its_own_version
    version = File.read(File.expand_path('../shard.yml', __dir__))[/^version: (\S+)$/, 1]
    _output, exit_status = run_check("v#{version}")
    assert_equal 0, exit_status
  end
end
