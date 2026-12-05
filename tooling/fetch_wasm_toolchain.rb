#!/usr/bin/ruby
# Downloads the pinned WASI SDK, wasm32 library tarball and binaryen named in
# toolchain.lock.json into ~/.amber_game_kit/toolchain/<toolchain_version>/,
# checks each sha256 and stops on a mismatch (the bad download is deleted and
# nothing is unpacked). build_wasm.rb reads WASI_SDK_PATH and
# CRYSTAL_LIBRARY_PATH only from that directory.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/fetch_wasm_toolchain.rb [--chrome] [--chrome-headless-shell] [--toolchain-dir DIR] [--github-env FILE]
#
# --chrome also fetches the pinned Chrome for Testing (the harness and CI).
# --chrome-headless-shell also fetches the pinned chrome-headless-shell
# (web_socket_transport_check.rb).
# --github-env FILE appends AMBER_GAME_KIT_TOOLCHAIN_DIR for GitHub Actions
# ($GITHUB_ENV). It never exports WASI_SDK_PATH or CRYSTAL_LIBRARY_PATH for the
# whole job: crystal-alpha adds CRYSTAL_LIBRARY_PATH to every link, so a native
# build (the relay, the specs) would link the wasm32 libgc.a and fail.
# build_wasm.rb sets both, and the build PATH, for its own wasm build only.
# Works the same on our Macs and GitHub's macos-26 arm64 runner: curl, tar
# (xz and gzip) and ditto ship with macOS.
require_relative "kit_tooling"
require "fileutils"

module AmberGameKit
  module Tooling
    # Fetches one URL to a path over HTTPS only. Specs pass a fake.
    class HttpsDownloader
      def download(url, path)
        raise Refusal, "#{url} is not an https URL" unless url.start_with?("https://")
        is_ok = system("curl", "-fsSL", "--proto", "=https", "--retry", "5", "--retry-all-errors", "--retry-delay", "5", "-A", PUBLIC_USER_AGENT, "-o", path, url)
        raise Refusal, "download failed: #{url}" unless is_ok
      end
    end

    # Unpacks an archive into a directory with the system tools.
    class ArchiveUnpacker
      def unpack(archive_path, directory)
        is_ok = if archive_path.end_with?(".zip")
                  system("ditto", "-x", "-k", archive_path, directory) || system("unzip", "-q", archive_path, "-d", directory)
                else
                  system("tar", "-xf", archive_path, "-C", directory)
                end
        raise Refusal, "could not unpack #{File.basename(archive_path)}" unless is_ok
      end
    end

    # The lines --github-env appends to $GITHUB_ENV.
    def self.github_env_lines(toolchain_dir)
      ["AMBER_GAME_KIT_TOOLCHAIN_DIR=#{toolchain_dir}"]
    end

    # Fetches every archive the lock names (plus Chrome when asked) into the
    # toolchain directory and writes toolchain_receipt.json.
    class FetchPinnedToolchain
      attr_reader :list_of_fetched_names

      def initialize(lock:, toolchain_dir:, is_with_chrome: false, is_with_chrome_headless_shell: false, downloader: HttpsDownloader.new,
                     unpacker: ArchiveUnpacker.new, output: $stdout)
        @lock = lock
        @toolchain_dir = toolchain_dir
        @is_with_chrome = is_with_chrome
        @is_with_chrome_headless_shell = is_with_chrome_headless_shell
        @downloader = downloader
        @unpacker = unpacker
        @output = output
      end

      def perform
        FileUtils.mkdir_p(@toolchain_dir)
        @list_of_fetched_names = []
        receipt = read_receipt
        list_of_entries.each do |entry|
          check_entry_is_pinned(entry)
          tree = File.join(@toolchain_dir, entry.fetch("install_as"))
          is_tree_recorded = !receipt["tree_sha256_by_name"][entry["name"]].nil?
          if receipt["sha256_by_name"][entry["name"]] == entry["sha256"] && is_tree_recorded && File.directory?(tree)
            @output.puts("have #{entry["name"]} #{entry["version"]} (#{tree})")
            next
          end
          fetch(entry, tree)
          receipt["sha256_by_name"][entry["name"]] = entry["sha256"]
          receipt["version_by_name"][entry["name"]] = entry["version"]
          # verify_toolchain.rb rehashes the tree against this on every run.
          receipt["tree_sha256_by_name"][entry["name"]] = Tooling.tree_sha256(tree)
          write_receipt(receipt)
          @list_of_fetched_names << entry["name"]
        end
        self
      end

      private

      def list_of_entries
        list = @lock.fetch("list_of_archives").map { |entry| entry }
        list << @lock.fetch("chrome_for_testing").merge("name" => "chrome_for_testing") if @is_with_chrome
        list << @lock.fetch("chrome_headless_shell").merge("name" => "chrome_headless_shell") if @is_with_chrome_headless_shell
        list
      end

      def check_entry_is_pinned(entry)
        %w[url sha256 install_as top_folder].each do |key|
          value = entry[key].to_s
          raise Refusal, "toolchain.lock.json #{entry["name"]} has no #{key} yet (#{value.inspect})" if value.empty? || value.start_with?("FILL")
        end
        raise Refusal, "toolchain.lock.json #{entry["name"]} sha256 is not 64 hex characters" unless entry["sha256"] =~ /\A[0-9a-f]{64}\z/
      end

      def fetch(entry, tree)
        downloads = File.join(@toolchain_dir, ".downloads")
        FileUtils.mkdir_p(downloads)
        archive = File.join(downloads, File.basename(entry["url"]))
        File.delete(archive) if File.exist?(archive)
        @output.puts("fetching #{entry["name"]} #{entry["version"]} from #{entry["url"]}")
        @downloader.download(entry["url"], archive)
        actual = File.exist?(archive) ? Digest::SHA256.file(archive).hexdigest : nil
        unless actual == entry["sha256"]
          File.delete(archive) if File.exist?(archive)
          raise Refusal, "#{entry["name"]} sha256 #{actual.inspect} does not match the lock's #{entry["sha256"]}; the download was deleted"
        end
        staging = File.join(@toolchain_dir, ".staging-#{entry["name"]}")
        FileUtils.rm_rf(staging)
        FileUtils.mkdir_p(staging)
        @unpacker.unpack(archive, staging)
        unpacked = File.join(staging, entry["top_folder"])
        raise Refusal, "#{File.basename(archive)} has no top-level #{entry["top_folder"]}/" unless File.directory?(unpacked)
        FileUtils.rm_rf(tree)
        FileUtils.mv(unpacked, tree)
        FileUtils.rm_rf(staging)
        File.delete(archive)
        @output.puts("verified #{entry["name"]} sha256 #{actual} -> #{tree}")
      end

      def receipt_path
        File.join(@toolchain_dir, "toolchain_receipt.json")
      end

      def read_receipt
        receipt = File.exist?(receipt_path) ? (JSON.parse(File.read(receipt_path)) rescue {}) : {}
        receipt["sha256_by_name"] ||= {}
        receipt["version_by_name"] ||= {}
        receipt["tree_sha256_by_name"] ||= {}
        receipt
      end

      def write_receipt(receipt)
        receipt["toolchain_version"] = @lock["toolchain_version"]
        File.write(receipt_path, JSON.pretty_generate(receipt) + "\n")
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    lock = AmberGameKit::Tooling.toolchain_lock
    override = AmberGameKit::Tooling.take_option(arguments, "--toolchain-dir")
    github_env = AmberGameKit::Tooling.take_option(arguments, "--github-env")
    toolchain_dir = override ? File.expand_path(override) : AmberGameKit::Tooling.default_toolchain_dir(lock)
    AmberGameKit::Tooling::FetchPinnedToolchain.new(lock: lock, toolchain_dir: toolchain_dir,
                                                    is_with_chrome: AmberGameKit::Tooling.take_flag?(arguments, "--chrome"),
                                                    is_with_chrome_headless_shell: AmberGameKit::Tooling.take_flag?(arguments, "--chrome-headless-shell")).perform
    if github_env
      File.open(github_env, "a") { |file| file.puts(*AmberGameKit::Tooling.github_env_lines(toolchain_dir)) }
    end
    puts "toolchain ready: #{toolchain_dir}"
  end
end
