module AmberGameKit::Saves
  # A game's current world format version and the ordered steps that bring
  # an older save up to it. A game declares one; the default is version 1
  # with no steps.
  struct SaveFormatMigration
    getter current_version : Int32
    getter list_of_migration_steps : Array(MigrationStep)

    def initialize(@current_version : Int32 = 1, @list_of_migration_steps : Array(MigrationStep) = [] of MigrationStep)
    end

    def step_from(version : Int32) : MigrationStep?
      list_of_migration_steps.find { |step| step.from_version == version }
    end
  end
end
