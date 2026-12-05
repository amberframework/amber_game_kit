require "./spec_helper"

include AmberGameKit::Relay

# The text of every frame the relay wrote on *io*.
private def sent_texts(io : IO::Memory) : Array(String)
  protocol = HTTP::WebSocket::Protocol.new(IO::Memory.new(io.to_slice), masked: true)
  buffer = Bytes.new(262_144)
  list_of_texts = [] of String
  loop do
    frame_info = protocol.receive(buffer)
    list_of_texts << String.new(buffer[0, frame_info.size]) if frame_info.opcode.text?
  rescue IO::EOFError
    break
  end
  list_of_texts
end

private def last_text(io : IO::Memory) : String?
  sent_texts(io).last?
end

describe "Registry#pass_on_game_message_frame" do
  it "passes a position and a snapshot on as the same bytes the envelope path sends" do
    registry = spec_registry
    _code, list_of_phones = open_room_with_guests(registry, 2)
    host = list_of_phones[0][0]
    list_of_texts = [
      %({"kind":"position","code":"ZZZZ","body":"[\\"start\\",12.5,40.25,\\"r\\",1,1234.5,77]"}),
      %({"kind":"snapshot","body":"{\\"t\\":1234.5,\\"n\\":12,\\"pad\\":\\"www\\"}","world_order":12}),
    ]
    list_of_texts.each do |text|
      registry.pass_on_game_message_frame(text.to_slice, host).should be_true
      list_of_from_frame = list_of_phones[1..].map { |(_socket, io)| last_text(io) }
      registry.handle(Envelope.from_json(text), host)
      list_of_from_envelope = list_of_phones[1..].map { |(_socket, io)| last_text(io) }
      list_of_from_frame.should eq list_of_from_envelope
      list_of_from_frame.compact.size.should eq 2
    end
    sent_texts(list_of_phones[0][1]).map { |text| Envelope.from_json(text).kind }.should_not contain("position")
  end

  it "keeps a snapshot as the world a later phone is welcomed with" do
    registry = spec_registry
    code, list_of_phones = open_room_with_guests(registry, 1)
    world = %({"pad":"a \\"quoted\\" world\\n"})
    registry.pass_on_game_message_frame({kind: "snapshot", body: world, world_order: 3}.to_json.to_slice, list_of_phones[0][0]).should be_true
    late_guest = memory_socket
    registry.handle(Envelope.new("join", code, "late"), late_guest[0])
    welcome = sent_envelopes(late_guest[1]).find! { |envelope| envelope.kind == "welcome" }
    welcome.body.should eq world
    welcome.world_order.should eq 3
  end

  it "drops what the envelope path drops: the wrong role and an oversized body" do
    registry = spec_registry
    _code, list_of_phones = open_room_with_guests(registry, 1)
    guest, guest_io = list_of_phones[1]
    host_io = list_of_phones[0][1]
    sent_before = sent_texts(host_io).size
    registry.pass_on_game_message_frame(%({"kind":"snapshot","body":"{}"}).to_slice, guest).should be_true
    registry.pass_on_game_message_frame({kind: "position", body: "x" * 10_000}.to_json.to_slice, guest).should be_true
    sent_texts(host_io).size.should eq sent_before
    sent_texts(guest_io).map { |text| Envelope.from_json(text).kind }.should_not contain("snapshot")
  end

  it "leaves control kinds, direct_link_signal, unknown kinds and watchers to the envelope path" do
    registry = spec_registry
    code, list_of_phones = open_room_with_guests(registry, 1)
    host = list_of_phones[0][0]
    registry.pass_on_game_message_frame(%({"kind":"join","code":"#{code}"}).to_slice, host).should be_false
    registry.pass_on_game_message_frame(%({"kind":"direct_link_signal","to_player_id":"guest0","body":"{}"}).to_slice, host).should be_false
    registry.pass_on_game_message_frame(%({"kind":"no_such_kind"}).to_slice, host).should be_false
    registry.pass_on_game_message_frame(%({"kind":"position","body":"café"}).to_slice, host).should be_false
    tv = memory_socket
    registry.handle(Envelope.new("watch", code), tv[0])
    registry.pass_on_game_message_frame(%({"kind":"position","body":"[]"}).to_slice, tv[0]).should be_false
  end

  it "passes on a spoofed player_id and a to_player_id as the same bytes the envelope path sends, to watchers too" do
    registry = spec_registry
    code, list_of_phones = open_room_with_guests(registry, 2)
    host = list_of_phones[0][0]
    tv, tv_io = memory_socket
    registry.handle(Envelope.new("watch", code), tv)
    text = %({"kind":"position","code":"ZZZZ","player_id":"spoof","to_player_id":"guest0","body":"[\\"a\\\\\\"\\n\\",1]"})
    list_of_ios = list_of_phones[1..].map { |(_socket, io)| io } + [tv_io]
    registry.pass_on_game_message_frame(text.to_slice, host).should be_true
    list_of_from_frame = list_of_ios.map { |io| last_text(io) }
    registry.handle(Envelope.from_json(text), host)
    list_of_from_envelope = list_of_ios.map { |io| last_text(io) }
    list_of_from_frame.should eq list_of_from_envelope
    list_of_from_frame.compact.size.should eq 3
    list_of_from_frame.each { |sent| Envelope.from_json(sent.to_s).player_id.should eq "host" }
  end

  it "leaves every control kind name to the envelope path" do
    registry = spec_registry
    _code, list_of_phones = open_room_with_guests(registry, 1)
    host = list_of_phones[0][0]
    %w[open join watch rtc_status rtc_open_time].each do |control_kind_name|
      registry.message_kind_set[control_kind_name]?.should be_nil
      registry.pass_on_game_message_frame(%({"kind":"#{control_kind_name}","body":"{}"}).to_slice, host).should be_false
    end
  end

  it "allocates nothing per relayed message once warm" do
    registry = spec_registry
    _code, list_of_phones = open_room_with_guests(registry, 3)
    host = list_of_phones[0][0]
    position = %({"kind":"position","body":"[\\"start\\",12.5,40.25,\\"r\\",1,1234.5,77]"}).to_slice
    now = Time.instant
    1_000.times { |index| registry.pass_on_game_message_frame(position, host, now + index.seconds) }
    # Each memory socket keeps the room it grew to.
    list_of_phones.each { |(_socket, io)| io.clear }
    bytes_before = GC.stats.total_bytes
    1_000.times { |index| registry.pass_on_game_message_frame(position, host, now + (1_000 + index).seconds) }
    allocated = GC.stats.total_bytes - bytes_before
    allocated.should be < 64_000
  end
end
