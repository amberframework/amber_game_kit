# Shared helpers for the tooling specs (minitest, Ruby 2.6 stdlib).
require "minitest/autorun"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require_relative "../kit_tooling"

module ToolingSpecHelper
  KIT_ROOT = File.expand_path("../..", __dir__)
  def kit_root
    KIT_ROOT
  end

  def write_file(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def write_json(path, data)
    write_file(path, JSON.pretty_generate(data))
  end

  # An executable shell script at dir/name that prints text.
  def write_script(dir, name, text)
    path = write_file(File.join(dir, name), "#!/bin/sh\necho #{text.inspect}\n")
    File.chmod(0o755, path)
    path
  end
end
