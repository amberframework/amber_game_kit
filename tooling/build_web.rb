#!/usr/bin/ruby
# Copies the locked kit's page modules (lib/amber_game_kit/web/kit/) into the
# game's web/kit/ and writes web/kit/KIT_VERSION:
#   kit_commit=<the kit this tool copied from: Tooling.built_kit_commit>
#   kit_commit_pinned=<the kit commit the game's shard.lock pins; empty when it pins none>
#   tree_sha256=<sha256 of the copied tree>
# deploy.rb refuses a web/kit/ whose sha256 differs from KIT_VERSION or from
# the locked kit's own tree, and a kit_commit other than the game's pin.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/build_web.rb [--game-root DIR]
#
# The tree sha256 is Tooling.tree_sha256: each file's relative path and the
# sha256 of its bytes, one line each in sorted order, hashed again
# (KIT_VERSION itself left out).
require_relative "kit_tooling"
require "fileutils"

module AmberGameKit
  module Tooling
    KIT_VERSION_NAME = "KIT_VERSION".freeze

    # The lines of web/kit/KIT_VERSION: the kit copied, the kit the game
    # pins, and the copy's tree sha256.
    class KitVersion
      attr_reader :kit_commit, :kit_commit_pinned, :tree_sha256

      def self.read(path)
        raise Refusal, "missing #{path} (run build_web.rb)" unless File.exist?(path)
        value_by_key = File.readlines(path).map { |line| line.strip.split("=", 2) }.select { |pair| pair.size == 2 }.to_h
        new(kit_commit: value_by_key["kit_commit"], kit_commit_pinned: value_by_key["kit_commit_pinned"], tree_sha256: value_by_key["tree_sha256"])
      end

      def initialize(kit_commit:, tree_sha256:, kit_commit_pinned: nil)
        @kit_commit = kit_commit
        @kit_commit_pinned = kit_commit_pinned
        @tree_sha256 = tree_sha256
      end

      def text
        "kit_commit=#{@kit_commit}\nkit_commit_pinned=#{@kit_commit_pinned}\ntree_sha256=#{@tree_sha256}\n"
      end
    end

    def self.web_kit_tree_sha256(web_kit_dir)
      tree_sha256(web_kit_dir, [KIT_VERSION_NAME])
    end

    # Copies the kit's web/kit into the game and writes KIT_VERSION.
    class CopyKitPagesIntoGame
      attr_reader :kit_version

      # kit_commit names the kit copied from (kit_root's own commit);
      # kit_commit_pinned the one the game's shard.lock names, or nil.
      def initialize(game_root:, kit_root:, kit_commit:, kit_commit_pinned: nil)
        @game_root = game_root
        @kit_root = kit_root
        @kit_commit = kit_commit
        @kit_commit_pinned = kit_commit_pinned
      end

      def perform
        source = File.join(@kit_root, "web", "kit")
        target = File.join(@game_root, "web", "kit")
        raise Refusal, "the kit has no web/kit at #{source}" unless File.directory?(source)
        raise Refusal, "no kit commit: #{@kit_root} is not a git checkout and no shard.lock beside its lib/ folder pins amber_game_kit" if @kit_commit.to_s.empty?
        raise Refusal, "the game root is the kit itself; give --game-root" if File.expand_path(source) == File.expand_path(target)
        FileUtils.rm_rf(target)
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp_r(source, target)
        stale = File.join(target, KIT_VERSION_NAME)
        File.delete(stale) if File.exist?(stale)
        @kit_version = KitVersion.new(kit_commit: @kit_commit, kit_commit_pinned: @kit_commit_pinned, tree_sha256: Tooling.web_kit_tree_sha256(target))
        source_sha = Tooling.web_kit_tree_sha256(source)
        raise Refusal, "the copy of web/kit differs from the kit's (#{@kit_version.tree_sha256} against #{source_sha})" unless source_sha == @kit_version.tree_sha256
        File.write(File.join(target, KIT_VERSION_NAME), @kit_version.text)
        self
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    kit_commits = AmberGameKit::Tooling.kit_commits_for_receipt(game_root)
    copy = AmberGameKit::Tooling::CopyKitPagesIntoGame.new(
      game_root: game_root, kit_root: AmberGameKit::Tooling::KIT_ROOT,
      kit_commit: kit_commits.fetch("kit_commit"), kit_commit_pinned: kit_commits.fetch("kit_commit_pinned")
    ).perform
    puts "web/kit copied: kit #{copy.kit_version.kit_commit} (the game pins #{copy.kit_version.kit_commit_pinned || "none"}), " \
         "tree sha256 #{copy.kit_version.tree_sha256}"
  end
end
