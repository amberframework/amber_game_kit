module AmberGameKit::Mac
  # What a game gives the room link (design section 2). Each method answers
  # a refusal (false, nil, AdoptionOutcome::Refused) and never raises;
  # AnswerRelayEnvelope still rescues around every call.
  module RoomGame
    abstract def world_json : String
    abstract def world_identifier : String
    abstract def list_of_local_player_identifiers : Array(String)
    abstract def list_of_player_identifiers_in_world : Array(String)                  # owners of players still in play
    abstract def save_envelope_json(code : String) : String?                          # party copy
    abstract def apply_guest_action(player_identifier : String, body : String) : Bool # host: the game decides which acts pass
    abstract def take_snapshot(body : String, now_ms : Float64) : Bool                # guest: false for an unreadable world
    abstract def adopt_room_world(adoption : Bridge::RoomWorldAdoption) : Bridge::AdoptionOutcome
    abstract def park_players_who_left(list_of_player_identifiers : Array(String)) : Nil
    abstract def show_room_change(room_link : RoomLink) : Nil # HUD and save after a role or code change
  end
end
