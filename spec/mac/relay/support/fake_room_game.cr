# A small game for the room link specs: its world is a list of players, and
# it refuses (never raises) anything it cannot read, as RoomGame asks.
class FakeRoomGame
  include AmberGameKit::Mac::RoomGame

  struct Player
    include JSON::Serializable

    getter player_id : String

    def initialize(@player_id : String)
    end
  end

  struct World
    include JSON::Serializable

    getter list_of_players : Array(Player)

    def initialize(@list_of_players : Array(Player))
    end
  end

  struct Action
    include JSON::Serializable

    getter act : String
  end

  getter world_json : String
  getter world_identifier : String = "w-mac-world"
  getter list_of_local_player_identifiers : Array(String)
  getter list_of_applied_actions = [] of String
  getter list_of_parked = [] of Array(String)
  getter room_change_count = 0
  property? raising_on_snapshot : Bool = false

  def initialize(@list_of_local_player_identifiers : Array(String) = ["m-0123456789abcdef0123"],
                 list_of_players_in_world : Array(String) = ["m-0123456789abcdef0123"])
    @world_json = World.new(list_of_players_in_world.map { |player_identifier| Player.new(player_identifier) }).to_json
  end

  # The owners of players still in play: everyone in the world this game has
  # not parked.
  def list_of_player_identifiers_in_world : Array(String)
    world = AmberGameKit::Mac::ParseBody(World).new(@world_json).perform
    return [] of String unless world
    list_of_parked_players = @list_of_parked.flatten
    world.list_of_players.map(&.player_id).reject { |player_identifier| list_of_parked_players.includes?(player_identifier) }
  end

  def save_envelope_json(code : String) : String?
    AmberGameKit::Saves::SaveEnvelope.new("spec_game", 1, code, @world_identifier, 3_i64,
      [] of AmberGameKit::Saves::HostingStint, 0_i64, @world_json).to_json
  end

  def apply_guest_action(player_identifier : String, body : String) : Bool
    action = AmberGameKit::Mac::ParseBody(Action).new(body).perform
    return false unless action && {"move", "wave"}.includes?(action.act)
    @list_of_applied_actions << "#{player_identifier}:#{action.act}"
    true
  end

  def take_snapshot(body : String, now_ms : Float64) : Bool
    raise "the game broke" if @raising_on_snapshot
    return false unless AmberGameKit::Mac::ParseBody(World).new(body).perform
    @world_json = body
    true
  end

  # Adopts the party copy's world when it has one (as `Bridge::AdoptRoomWorld`
  # does for a matching copy), else the room's.
  def adopt_room_world(adoption : AmberGameKit::Bridge::RoomWorldAdoption) : AmberGameKit::Bridge::AdoptionOutcome
    party_copy = adoption.party_copy
    world_json = party_copy ? party_copy.world_json : adoption.world_json
    return AmberGameKit::Bridge::AdoptionOutcome::Refused unless AmberGameKit::Mac::ParseBody(World).new(world_json).perform
    @world_json = world_json
    @world_identifier = adoption.world_identifier
    party_copy ? AmberGameKit::Bridge::AdoptionOutcome::FromPartyCopy : AmberGameKit::Bridge::AdoptionOutcome::FromRoomWorldOnly
  end

  def park_players_who_left(list_of_player_identifiers : Array(String)) : Nil
    @list_of_parked << list_of_player_identifiers
  end

  def show_room_change(room_link : AmberGameKit::Mac::RoomLink) : Nil
    @room_change_count += 1
  end
end

def world_body(*list_of_player_identifiers : String) : String
  FakeRoomGame::World.new(list_of_player_identifiers.map { |player_identifier| FakeRoomGame::Player.new(player_identifier) }.to_a).to_json
end

# A room link over fake sockets, not yet in a room.
def room_link_with(game : FakeRoomGame, opener : AmberGameKit::Mac::FakeRelaySocketOpener,
                   relay_tokens_path : Path? = nil) : AmberGameKit::Mac::RoomLink
  link = relay_link_with(opener)
  relay_tokens = AmberGameKit::Mac::RelayTokens.new("m-0123456789abcdef0123")
  AmberGameKit::Mac::RoomLink.new(relay_link: link, room_game: game, relay_tokens: relay_tokens,
    relay_timing: spec_relay_timing, relay_tokens_path: relay_tokens_path)
end
