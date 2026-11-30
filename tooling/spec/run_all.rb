# Runs every tooling spec on /usr/bin/ruby:
#   /usr/bin/ruby -Itooling tooling/spec/run_all.rb
require "minitest/autorun"
Dir.glob(File.join(__dir__, "*_spec.rb")).sort.each { |path| require path }
