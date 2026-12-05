module AmberGameKit::Mac
  # When a `welcome`, `role` or `reopen_token` changes this Mac's tokens, then
  # they are written to *path* through a temporary file renamed over it, mode
  # 0600, so a crash never leaves half a token file.
  struct WriteRelayTokens
    def initialize(@path : Path, @relay_tokens : RelayTokens)
    end

    def perform : Nil
      Dir.mkdir_p(@path.parent, mode: 0o700)
      temporary = Path.new("#{@path}.writing")
      File.delete?(temporary)
      File.write(temporary, @relay_tokens.to_json, perm: 0o600)
      File.rename(temporary, @path)
    end
  end
end
