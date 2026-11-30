# Runs every tooling spec on /usr/bin/ruby:
#   /usr/bin/ruby -Itooling tooling/spec/run_all.rb
require "minitest/autorun"
Dir.glob(File.join(__dir__, "*_spec.rb")).sort.each { |path| require path }
# The relay load runner's own tests (lifted with relay_load from Woodshop).
Dir.glob(File.join(__dir__, "..", "relay_load", "test", "*_test.rb")).sort.each { |path| require File.expand_path(path) }
