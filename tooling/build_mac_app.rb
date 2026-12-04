# Builds a kit game's Mac app (reports/week-relay-2026-11-28/GK8/mac-design.md section 9).
#
#   /usr/bin/ruby mac/shell/tooling/build_mac_app.rb build    # compile the shim and the game, assemble build/mac/<Name>.app
#   /usr/bin/ruby mac/shell/tooling/build_mac_app.rb sign     # sign with Developer ID (hardened runtime), verify
#   /usr/bin/ruby mac/shell/tooling/build_mac_app.rb notarize # notarize, staple, assess, write the zip
#   /usr/bin/ruby mac/shell/tooling/build_mac_app.rb all      # the three in order
#
# Run from the game's root. Settings come from config/mac_app.json; every
# step writes into build/mac/BUILD_RECEIPT.json. Apple Silicon macOS only.
require "json"
require "digest"
require "fileutils"
require "open3"
require "timeout"
require "time"

class BuildMacApp
  SHELL_FOLDER = "mac/shell"
  BUILD_FOLDER = "build/mac"
  ALLOWED_LIBRARY_PREFIXES = ["/usr/lib/", "/System/Library/Frameworks/"].freeze
  SIGN_PROBE_SECONDS = 20

  def initialize(step)
    @step = step
    @settings = JSON.parse(File.read("config/mac_app.json"))
    @receipt_path = File.join(BUILD_FOLDER, "BUILD_RECEIPT.json")
    @receipt = File.exist?(@receipt_path) ? JSON.parse(File.read(@receipt_path)) : {}
  end

  def perform
    refuse_unless_apple_silicon
    case @step
    when "build" then build
    when "sign" then sign
    when "notarize" then notarize
    when "all" then build; sign; notarize
    else stop("Unknown step #{@step}: build, sign, notarize or all")
    end
    File.write(@receipt_path, JSON.pretty_generate(@receipt) + "\n")
    puts "Receipt: #{@receipt_path}"
  end

  private

  def app_path
    File.join(BUILD_FOLDER, "#{@settings.fetch("display_name")}.app")
  end

  def executable_path
    File.join(app_path, "Contents", "MacOS", @settings.fetch("executable_name"))
  end

  def binary_path
    File.join(BUILD_FOLDER, @settings.fetch("executable_name"))
  end

  def minimum_macos
    @settings.fetch("minimum_macos")
  end

  def zip_path
    File.join(BUILD_FOLDER, "#{@settings.fetch("display_name").delete(" ")}-#{@settings.fetch("version")}.zip")
  end


  def stop(message)
    warn "build_mac_app: #{message}"
    exit 1
  end

  def run(*command, env: {})
    output, status = Open3.capture2e(env, *command)
    stop("#{command.join(" ")} failed:\n#{output}") unless status.success?
    output
  end

  def refuse_unless_apple_silicon
    stop("Mac apps are built on Apple Silicon macOS only") unless RUBY_PLATFORM.include?("darwin") && `uname -m`.strip == "arm64"
  end

  # --- build ---

  def build
    refuse_uncommitted_changes
    check_compiler
    FileUtils.mkdir_p(BUILD_FOLDER)
    shim_object = File.join(BUILD_FOLDER, "game_shell.o")
    run("clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", "-arch", "arm64",
        "-mmacosx-version-min=#{minimum_macos}", "-c", File.join(SHELL_FOLDER, "native", "game_shell.m"), "-o", shim_object)
    write_settings_source
    link_output = run("crystal-alpha", "build", "src/#{@settings.fetch("executable_name")}_mac.cr", "--release", "-Dmacos",
                      "-o", binary_path, "--link-flags", File.expand_path(shim_object), env: {"MACOSX_DEPLOYMENT_TARGET" => minimum_macos})
    stop("the build printed warnings:\n#{link_output}") unless link_output.strip.empty?
    check_minimum_macos(binary_path)
    list_of_libraries = check_linked_libraries(binary_path)
    assemble_bundle
    @receipt.merge!(
      "built_at" => Time.now.utc.iso8601, "compiler" => `crystal-alpha --version`.lines.first.strip,
      "game_commit" => `git rev-parse HEAD`.strip, "tree_clean" => true, "kit_commit" => kit_commit,
      "minos" => minimum_macos, "linked_libraries" => list_of_libraries,
      "binary_sha256" => Digest::SHA256.file(binary_path).hexdigest)
    puts "Built #{app_path}"
  end

# The receipt names the commit it was built from, so the tree must be that commit.
def refuse_uncommitted_changes
  changes = `git status --porcelain --untracked-files=no`.strip
  stop("commit or set aside these changes first; the receipt must name the code that was built:\n#{changes}") unless changes.empty?
end

  def check_compiler
    lock = JSON.parse(File.read("lib/amber_game_kit/toolchain.lock.json"))
    wanted = lock.fetch("crystal_alpha").fetch("version_line")
    found = `crystal-alpha --version`.lines.first.to_s.strip
    stop("crystal-alpha says #{found.inspect}; the kit's toolchain.lock.json wants #{wanted.inspect}") unless found == wanted
  end

  def kit_commit
    lock = File.read("shard.lock")
    lock[/amber_game_kit:.*?git\.commit\.(\h{40})/m, 1] || lock[/amber_game_kit:.*?commit: (\h{40})/m, 1] || "unknown"
  end

  def write_settings_source
    File.write(File.join(BUILD_FOLDER, "mac_app_settings.cr"), <<~CR)
      # Written by mac/shell/tooling/build_mac_app.rb from config/mac_app.json; do not edit.
      module PocketRally::Mac
        APP_SETTINGS = AppSettings.new(bundle_identifier: #{@settings.fetch("bundle_identifier").inspect}, display_name: #{@settings.fetch("display_name").inspect},
          window_scale: #{Float(@settings.fetch("window_scale"))}, frames_per_second: #{Integer(@settings.fetch("frames_per_second"))})
      end
    CR
  end

  def check_minimum_macos(path)
    found = run("vtool", "-show-build", path)[/minos (\S+)/, 1]
    stop("#{path} records minos #{found}; config/mac_app.json says #{minimum_macos}") unless found == minimum_macos
  end

  def check_linked_libraries(path)
    list_of_libraries = run("otool", "-L", path).lines.drop(1).map { |line| line.strip.split(" (").first }
    outside = list_of_libraries.reject { |library| ALLOWED_LIBRARY_PREFIXES.any? { |prefix| library.start_with?(prefix) } }
    stop("#{path} links libraries outside the system: #{outside.join(", ")}") unless outside.empty?
    list_of_libraries
  end

  def assemble_bundle
    FileUtils.rm_rf(app_path)
    FileUtils.mkdir_p(File.dirname(executable_path))
    FileUtils.mkdir_p(File.join(app_path, "Contents", "Resources"))
    FileUtils.cp(binary_path, executable_path)
    File.write(File.join(app_path, "Contents", "Info.plist"), info_plist)
    icon = File.join(BUILD_FOLDER, "AppIcon.icns")
    if File.exist?(icon)
      FileUtils.cp(icon, File.join(app_path, "Contents", "Resources", "AppIcon.icns"))
    end
  end

  def info_plist
    entries = {
      "CFBundleDevelopmentRegion" => "en", "CFBundleExecutable" => @settings.fetch("executable_name"),
      "CFBundleIdentifier" => @settings.fetch("bundle_identifier"), "CFBundleInfoDictionaryVersion" => "6.0",
      "CFBundleName" => @settings.fetch("display_name"), "CFBundleDisplayName" => @settings.fetch("display_name"),
      "CFBundlePackageType" => "APPL", "CFBundleShortVersionString" => @settings.fetch("version"),
      "CFBundleVersion" => @settings.fetch("build_number"), "LSMinimumSystemVersion" => minimum_macos,
      "LSApplicationCategoryType" => @settings.fetch("category"), "NSHighResolutionCapable" => true,
      "GCSupportsControllerUserInteraction" => true, "LSSupportsGameMode" => true, "CFBundleIconFile" => "AppIcon",
      "NSHumanReadableCopyright" => "AgentC Consulting LLC",
    }
    body = entries.map do |key, value|
      rendered = value == true ? "<true/>" : "<string>#{value.to_s.gsub("&", "&amp;").gsub("<", "&lt;")}</string>"
      "  <key>#{key}</key>\n  #{rendered}"
    end.join("\n")
    <<~PLIST
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
      #{body}
      </dict>
      </plist>
    PLIST
  end

  # --- sign ---

  def sign
    stop("#{app_path} is missing: run the build step first") unless File.exist?(executable_path)
    identity = @settings.fetch("signing_identity")
    probe_signing_key(identity)
    run("codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, app_path)
    run("codesign", "--verify", "--strict", "--deep", "--verbose=2", app_path)
    details = run("codesign", "-dvvv", app_path)
    @receipt.merge!("signed_at" => Time.now.utc.iso8601, "signing_identity" => identity,
                    "codesign_details" => details.lines.map(&:strip).grep(/^(Authority|TeamIdentifier|Identifier|Runtime Version|Timestamp|CDHash)=/))
    puts "Signed #{app_path}"
  end

  # Signs a throwaway file first with a time limit, so a keychain prompt fails the step instead of waiting on someone's screen.
  def probe_signing_key(identity)
    probe = File.join(BUILD_FOLDER, "sign_probe")
    FileUtils.cp("/usr/bin/true", probe)
    pid = Process.spawn("codesign", "--force", "--sign", identity, probe, out: File::NULL, err: File::NULL)
    Timeout.timeout(SIGN_PROBE_SECONDS) { Process.wait(pid) }
    stop("the signing key #{identity.inspect} could not sign a probe file") unless $?.success?
  rescue Timeout::Error
    Process.kill("TERM", pid)
    stop("signing waited more than #{SIGN_PROBE_SECONDS} s (a keychain prompt?); nothing was signed")
  ensure
    FileUtils.rm_f(probe) if probe
  end

  # --- notarize ---

  def notarize
    run("codesign", "--verify", "--strict", "--deep", app_path)
    FileUtils.rm_f(zip_path)
    run("ditto", "-c", "-k", "--keepParent", app_path, zip_path)
    answer = run("xcrun", "notarytool", "submit", zip_path, "--keychain-profile", @settings.fetch("notary_profile"), "--wait", "--output-format", "json")
    result = JSON.parse(answer[/\{.*\}/m])
    @receipt["notary_submission"] = result.slice("id", "status")
    stop("notarization answered #{result["status"]}: xcrun notarytool log #{result["id"]} --keychain-profile #{@settings.fetch("notary_profile")}") unless result["status"] == "Accepted"
    run("xcrun", "stapler", "staple", app_path)
    assessment = run("spctl", "--assess", "--type", "execute", "-vv", app_path)
    FileUtils.rm_f(zip_path)
    run("ditto", "-c", "-k", "--keepParent", app_path, zip_path)
    @receipt.merge!("notarized_at" => Time.now.utc.iso8601, "gatekeeper" => assessment.lines.map(&:strip),
                    "stapled_zip" => zip_path, "stapled_zip_sha256" => Digest::SHA256.file(zip_path).hexdigest)
    puts "Notarized and stapled #{app_path}; #{zip_path}"
  end
end

BuildMacApp.new(ARGV.fetch(0, "build")).perform
