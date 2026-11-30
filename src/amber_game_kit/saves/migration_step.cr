module AmberGameKit::Saves
  # Upgrades a game's world JSON from `from_version` to `from_version + 1`.
  record MigrationStep, from_version : Int32, upgrade : Proc(String, String)
end
