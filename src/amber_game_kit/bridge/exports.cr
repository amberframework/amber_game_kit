module AmberGameKit::Bridge
  # Filled at macro time by `export_rules` and `export_json`; read once by the
  # `macro finished` hook below. Read `list_of_export_names` or
  # `LIST_OF_EXPORT_NAMES`, never this.
  EXPORT_NAME_ACCUMULATOR = [] of String

  SHARED_EXPORT_SUFFIXES = %w(input_buffer output_size world_json load_world new_world advance apply
    save_json load_save step route action_manifest compare_copies adopt_room_world last_error)

  # Emits the `fun` exports every game shares, named `<prefix>_<name>`, over
  # a `RulesHost` kept in `AmberGameKit::Bridge::<PREFIX>_RULES_HOST`. Call it
  # at the top level of `src/<game>_wasm.cr`, where `fun` definitions belong:
  #
  # ```
  # AmberGameKit::Bridge.export_rules(prefix: "quest", world: Quest::World,
  #   action: Quest::PlayerAction, place_lookup: Quest::Atlas, input_capacity: 524_288)
  # ```
  macro export_rules(prefix, world, action, place_lookup, input_capacity = 524_288)
    {% for suffix in ::AmberGameKit::Bridge::SHARED_EXPORT_SUFFIXES %}
      {% ::AmberGameKit::Bridge::EXPORT_NAME_ACCUMULATOR << "#{prefix.id}_#{suffix.id}" %}
    {% end %}
    {% host = "::AmberGameKit::Bridge::#{prefix.id.upcase}_RULES_HOST".id %}

    {{host}} = ::AmberGameKit::Bridge::RulesHost({{world}}, {{action}}, {{place_lookup}}).new({{prefix.id.stringify}}, {{input_capacity}})

    fun {{prefix.id}}_input_buffer : UInt8*
      {{host}}.input_buffer.to_unsafe
    end

    fun {{prefix.id}}_output_size : Int32
      {{host}}.answer_holder.output_size
    end

    fun {{prefix.id}}_world_json : UInt8*
      {{host}}.answer({{host}}.world_json)
    end

    fun {{prefix.id}}_load_world(length : Int32) : Int32
      {{host}}.load_world(length)
    end

    fun {{prefix.id}}_new_world : Int32
      {{host}}.new_world
    end

    fun {{prefix.id}}_advance(elapsed_ms : Float64) : Int32
      {{host}}.advance(elapsed_ms)
    end

    fun {{prefix.id}}_apply(length : Int32) : UInt8*
      {{host}}.answer({{host}}.apply(length))
    end

    fun {{prefix.id}}_save_json(length : Int32) : UInt8*
      {{host}}.answer({{host}}.save_json(length))
    end

    fun {{prefix.id}}_load_save(length : Int32) : Int32
      {{host}}.load_save(length).value
    end

    fun {{prefix.id}}_step(place_index : Int32, feet_x : Float64, feet_y : Float64, delta_x : Float64, delta_y : Float64) : Float64*
      {{host}}.step(place_index, feet_x, feet_y, delta_x, delta_y).to_unsafe
    end

    fun {{prefix.id}}_route(place_index : Int32, feet_x : Float64, feet_y : Float64, goal_column : Int32, goal_row : Int32) : UInt8*
      {{host}}.answer({{host}}.route(place_index, feet_x, feet_y, goal_column, goal_row))
    end

    fun {{prefix.id}}_action_manifest : UInt8*
      {{host}}.answer({{host}}.action_manifest)
    end

    fun {{prefix.id}}_compare_copies(length : Int32) : UInt8*
      {{host}}.answer({{host}}.compare_copies(length))
    end

    fun {{prefix.id}}_adopt_room_world(length : Int32) : Int32
      {{host}}.adopt_room_world(length).value
    end

    # Why the latest refused call was refused: {"export_name", "error_class",
    # "message"} (message at most 200 bytes), or null when none was.
    fun {{prefix.id}}_last_error : UInt8*
      {{host}}.answer({{host}}.last_error_json)
    end
  end

  # Emits one game-specific export that answers a `String` through the same
  # answer holder. The block may take the game's `RulesHost` (for the world
  # and the input buffer); `export_rules` must be called for the same prefix.
  # When the block raises, the export answers `RulesHost::NO_ANSWER` ("null")
  # instead of trapping the wasm instance, and `<prefix>_last_error` names the cause.
  #
  # ```
  # AmberGameKit::Bridge.export_json("quest", "prompt", place_index : Int32, length : Int32) do |rules|
  #   rules.world.prompt_for(rules.input_buffer.text(length), place_index).to_json
  # end
  # ```
  macro export_json(prefix, name, *list_of_parameters, &block)
    {% ::AmberGameKit::Bridge::EXPORT_NAME_ACCUMULATOR << "#{prefix.id}_#{name.id}" %}
    {% host = "::AmberGameKit::Bridge::#{prefix.id.upcase}_RULES_HOST".id %}

    fun {{prefix.id}}_{{name.id}}({{list_of_parameters.splat}}) : UInt8*
      {% if block.args.size > 0 %}
        {{block.args[0]}} = {{host}}
      {% end %}
      %answer = begin
        {{block.body}}
      rescue %error : Exception
        {{host}}.note_game_error({{name.id.stringify}}, %error)
        ::AmberGameKit::Bridge::RulesHost::NO_ANSWER
      end
      {{host}}.answer(%answer)
    end
  end

  macro finished
    # Every export name declared by `export_rules` and `export_json` in any
    # required file; `build_wasm.rb` passes each to the linker as `--export=`.
    # A method, so it answers correctly however early it is called.
    def self.list_of_export_names : Array(String)
      [
        {% for export_name in EXPORT_NAME_ACCUMULATOR %}
          {{export_name}},
        {% end %}
      ] of String
    end

    # The same list as a constant. This hook expands at the end of the
    # program, so the constant is set only once the top level has run (always
    # true when the page or a spec calls an export); code that runs during the
    # top level, such as a native program printing the list, must call
    # `list_of_export_names` instead or it reads an unset constant.
    LIST_OF_EXPORT_NAMES = list_of_export_names

    # A wasm32 entry may not build natively, so a wasm32 compile (a
    # `--no-codegen` pass is enough) also writes the list to
    # build/export_names.txt under the working directory for the build tool.
    {% if flag?(:wasm32) && !EXPORT_NAME_ACCUMULATOR.empty? %}
      {% system("mkdir -p build && printf '%s\\n' " + EXPORT_NAME_ACCUMULATOR.join(" ") + " > build/export_names.txt") %}
    {% end %}
  end
end
