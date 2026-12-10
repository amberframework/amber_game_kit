require_relative "spec_helper"
require "yaml"

# An existing game copies the relay's limits from the upgrade notes, so the
# notes' block has to carry exactly what the sample relay runs with.
describe "the upgrade notes" do
  include ToolingSpecHelper

  def notes_settings
    changelog = File.read(File.join(kit_root, "CHANGELOG.md"))
    notes = changelog[/^### Upgrading a game from \S+ or earlier\n(.*?)(?=^##|\z)/m, 1].to_s
    block = notes[/^( *)```yaml\n(.*?)^\1```$/m, 2]
    block ? YAML.safe_load(block.gsub(/^#{Regexp.last_match(1)}/, "")) : {}
  end

  def sample_settings
    YAML.safe_load(File.read(File.join(kit_root, "sample_game", "relay", "config", "environments", "production.yml")))
  end

  it "carry the sample relay's server limits and TLS listener cap, leaving the game's own host, port and secret" do
    list_of_own_keys = %w[host port secret_key_base]
    assert_equal sample_settings["server"].reject { |key, _| list_of_own_keys.include?(key) }, notes_settings["server"]
    assert_equal sample_settings["tls_listener"], notes_settings["tls_listener"]
  end

  it "keep HTTP/2 off" do
    assert_equal false, notes_settings["server"]["http2"]["enabled"]
  end
end
