require_relative "spec_helper"
require_relative "../record_poured_keg_sha256"

describe AmberGameKit::Tooling::RecordPouredKegSha256 do
  include ToolingSpecHelper

  before { @dir = Dir.mktmpdir }
  after { FileUtils.rm_rf(@dir) }

  # A bottle like the locked one: agent-crystal/<version>/ with the wrapper
  # carrying Homebrew's placeholder, as a bottle does before it is poured.
  def bottle
    keg = File.join(@dir, "bottle", "agent-crystal", "1.22.3-incremental-11")
    write_file(File.join(keg, "libexec", "agent-crystal-bin"), "compiler\n")
    write_file(File.join(keg, "bin", "crystal-alpha"), "exec @@HOMEBREW_CELLAR@@/agent-crystal/1.22.3-incremental-11/libexec/agent-crystal-bin\n")
    write_file(File.join(keg, "share", "agent-crystal", "src", "prelude.cr"), "# prelude\n")
    path = File.join(@dir, "bottle.tar.gz")
    system("tar", "-czf", path, "-C", File.join(@dir, "bottle"), "agent-crystal") or raise "tar failed"
    path
  end

  # A brew that answers --prefix with PREFIX and, for `brew ruby`, pours by
  # replacing the placeholder, as Homebrew's relocation does for the wrapper.
  def fake_brew(prefix = "/opt/homebrew")
    path = write_file(File.join(@dir, "brew"), <<~SH)
      #!/bin/sh
      if [ "$1" = "--prefix" ]; then echo "#{prefix}"; exit 0; fi
      if [ "$1" = "ruby" ]; then
        keg="$4"
        /usr/bin/sed -i '' 's|@@HOMEBREW_CELLAR@@|#{prefix}/Cellar|' "$keg/bin/crystal-alpha"
        exit 0
      fi
      exit 1
    SH
    File.chmod(0o755, path)
    path
  end

  def pin(bottle_path, bottle_tag = "arm64_tahoe")
    { "formula" => "crimson-knight/agent-crystal/agent-crystal", "pkg_version" => "1.22.3-incremental-11",
      "bottle_sha256" => { bottle_tag => Digest::SHA256.file(bottle_path).hexdigest } }
  end

  it "answers the poured compiler binary, wrapper and stdlib sha256 under the lock's prefix" do
    bottle_path = bottle
    entry = AmberGameKit::Tooling::RecordPouredKegSha256.new(bottle_path: bottle_path, bottle_tag: "arm64_tahoe", pin: pin(bottle_path), brew: fake_brew).perform
    assert_equal "/opt/homebrew", entry["homebrew_prefix"]
    assert_equal Digest::SHA256.hexdigest("compiler\n"), entry["compiler_binary"]
    assert_equal Digest::SHA256.hexdigest("exec /opt/homebrew/Cellar/agent-crystal/1.22.3-incremental-11/libexec/agent-crystal-bin\n"), entry["wrapper"]
    assert_equal Digest::SHA256.hexdigest("prelude.cr\0#{Digest::SHA256.hexdigest("# prelude\n")}\n"), entry["stdlib_tree"]
  end

  it "refuses a bottle whose sha256 is not the lock's, and a tag the lock has no bottle for" do
    bottle_path = bottle
    other_pin = pin(bottle_path).merge("bottle_sha256" => { "arm64_tahoe" => "0" * 64 })
    message = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::RecordPouredKegSha256.new(bottle_path: bottle_path, bottle_tag: "arm64_tahoe", pin: other_pin, brew: fake_brew).perform
    end.message
    assert_equal "#{bottle_path} has sha256 #{Digest::SHA256.file(bottle_path).hexdigest}; the lock's arm64_tahoe bottle is #{"0" * 64}", message
    message = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::RecordPouredKegSha256.new(bottle_path: bottle_path, bottle_tag: "arm64_sequoia", pin: pin(bottle_path), brew: fake_brew).perform
    end.message
    assert_equal "toolchain.lock.json has no crystal_alpha bottle_sha256 for arm64_sequoia", message
  end

  it "refuses a Homebrew at another prefix, whose pour would write other paths" do
    bottle_path = bottle
    message = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::RecordPouredKegSha256.new(bottle_path: bottle_path, bottle_tag: "arm64_tahoe", pin: pin(bottle_path), brew: fake_brew("/usr/local")).perform
    end.message
    assert_equal "Homebrew here is at /usr/local; the pins are for a keg poured under /opt/homebrew", message
  end
end
