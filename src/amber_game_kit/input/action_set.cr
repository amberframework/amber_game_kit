module AmberGameKit::Input
  # A game declares its actions once, in order:
  #
  # ```
  # ACTIONS = AmberGameKit::Input::ActionSet.new
  #   .axis2(:move)
  #   .button(:use)
  #   .tap_target(:walk_to)
  # ```
  #
  # Each builder call returns a new set, so a declared constant never changes.
  struct ActionSet
    class DuplicateActionError < AmberGameKit::Error
    end

    getter list_of_actions : Array(DeclaredAction)

    def initialize(@list_of_actions : Array(DeclaredAction) = [] of DeclaredAction)
    end

    def axis2(action_identifier : Symbol | String) : ActionSet
      with_action(action_identifier, ActionKind::Axis2)
    end

    def axis1(action_identifier : Symbol | String) : ActionSet
      with_action(action_identifier, ActionKind::Axis1)
    end

    def button(action_identifier : Symbol | String) : ActionSet
      with_action(action_identifier, ActionKind::Button)
    end

    def tap_target(action_identifier : Symbol | String) : ActionSet
      with_action(action_identifier, ActionKind::TapTarget)
    end

    def manifest : ActionManifest
      ActionManifest.new(list_of_actions)
    end

    private def with_action(action_identifier : Symbol | String, action_kind : ActionKind) : ActionSet
      identifier = action_identifier.to_s
      if list_of_actions.any? { |action| action.action_identifier == identifier }
        raise DuplicateActionError.new("The action #{identifier} is declared twice")
      end
      ActionSet.new(list_of_actions + [DeclaredAction.new(identifier, action_kind)])
    end
  end
end
