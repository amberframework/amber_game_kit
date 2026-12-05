require "./spec_helper"

# The correctness check for `GameMessageFrame`, the relay's hand-written
# reader: over generated and fuzzed messages it must read exactly the
# messages in its narrow form, and read each one as `Envelope.from_json`
# does. A message it refuses goes to `Envelope.from_json`, so refusing is
# always safe; reading a message `Envelope` would refuse or read
# differently is the defect this spec exists to catch.

private alias Frame = AmberGameKit::Relay::GameMessageFrame
private alias Envelope = AmberGameKit::Relay::Envelope

private LIST_OF_MEMBER_NAMES = %w[kind code player_id to_player_id body world_order]

private LIST_OF_KIND_NAMES = AmberGameKit::Relay::MessageKindSet::LIST_OF_KIT_KIND_NAMES +
                             %w[open join watch rtc_status rtc_open_time welcome refused cheer]

private LIST_OF_WORLD_ORDERS = [0_i64, 1_i64, -1_i64, 9_i64, 10_i64, -10_i64, Int32::MAX.to_i64, Int32::MIN.to_i64,
                                Int64::MAX, Int64::MAX - 1, -Int64::MAX, Int64::MIN]

private LIST_OF_ESCAPES = [%(\\"), %(\\\\), %(\\/), %(\\b), %(\\f), %(\\n), %(\\r), %(\\t)]

private LIST_OF_STRING_SIZES = [0, 1, 2, 15, 16, 255, 256, 2_500, 30_000]

private LIST_OF_EXTRA_MEMBERS = [%("role":"host"), %("list_of_player_ids":["p1"]), %("host_tenure":3),
                                 %("seat_proven":true), %("webrtc":null), %("unknown":{"a":[1,2]}), %("Kind":"x")]

private LIST_OF_SIGNIFICANT_BYTES = %({}[]:,"\\ -.0123456789eEu/tnfr\t\n\r).bytes + [0x00_u8, 0x1f_u8, 0x7f_u8, 0x80_u8, 0xc3_u8, 0xe9_u8, 0xff_u8]

# A JSON string body of about *size* bytes: printable ASCII and the escapes
# the narrow form reads.
private def generated_string(random : Random, size : Int32) : String
  String.build do |io|
    while io.bytesize < size
      if random.rand(6).zero?
        io << LIST_OF_ESCAPES.sample(random)
      else
        byte = random.rand(0x20..0x7e).to_u8
        io.write_byte(byte) unless byte == '"'.ord || byte == '\\'.ord
      end
    end
  end
end

private def generated_whitespace(random : Random) : String
  random.rand(4).zero? ? [" ", "\t", "\n", "\r\n", "  "].sample(random) : ""
end

# A message in the narrow form: `kind` and any of the other five members,
# each once, in any order, with whitespace between tokens.
private def generated_narrow_message(random : Random) : String
  list_of_names = ["kind"] + LIST_OF_MEMBER_NAMES[1..].select { random.rand(2).zero? }
  list_of_members = list_of_names.shuffle(random).map do |name|
    value = case name
            when "kind"        then %("#{LIST_OF_KIND_NAMES.sample(random)}")
            when "world_order" then LIST_OF_WORLD_ORDERS[..-2].sample(random).to_s
            else                    %("#{generated_string(random, LIST_OF_STRING_SIZES.sample(random))}")
            end
    space = generated_whitespace(random)
    %(#{space}"#{name}"#{space}:#{generated_whitespace(random)}#{value}#{space})
  end
  %(#{generated_whitespace(random)}{#{list_of_members.join(",")}}#{generated_whitespace(random)})
end

# The message changed the way a phone, a proxy or an attacker could change
# it: cut short, a byte replaced, inserted or removed, a member repeated or
# added, a value of another type, non-ASCII text or a `\u` escape.
private def mutated_message(random : Random, text : String) : String
  bytes = text.to_slice.dup
  case random.rand(9)
  when 0
    String.new(bytes[0, random.rand(bytes.size + 1)])
  when 1
    bytes[random.rand(bytes.size)] = LIST_OF_SIGNIFICANT_BYTES.sample(random) unless bytes.empty?
    String.new(bytes)
  when 2
    at = random.rand(bytes.size + 1)
    String.new(bytes[0, at]) + LIST_OF_SIGNIFICANT_BYTES.sample(random).unsafe_chr.to_s + String.new(bytes[at..])
  when 3
    at = random.rand(bytes.size + 1)
    at == bytes.size ? text : String.new(bytes[0, at]) + String.new(bytes[(at + 1)..])
  when 4
    text.sub("{", %({"#{LIST_OF_MEMBER_NAMES.sample(random)}":"dup",))
  when 5
    text.sub("{", "{#{LIST_OF_EXTRA_MEMBERS.sample(random)},")
  when 6
    name = LIST_OF_MEMBER_NAMES.sample(random)
    list_of_wrong_values = name == "world_order" ? LIST_OF_WRONG_WORLD_ORDERS : LIST_OF_WRONG_STRINGS
    text.sub("{", %({"#{name}":#{list_of_wrong_values.sample(random)},))
  when 7
    with_text_inside_string(with_text_inside_string(text, "kind", "café"), "body", "☃")
  else
    with_text_inside_string(with_text_inside_string(text, "body", "\\u00e9"), "to_player_id", "\\u0041")
  end
end

private LIST_OF_WRONG_WORLD_ORDERS = ["1.5", "1e3", "01", %("7"), "-", Int64::MIN.to_s, "99999999999999999999"]
private LIST_OF_WRONG_STRINGS      = ["7", "null", "true", "[]", %({"a":"b"})]

# *text* with *insertion* at the start of member *name*'s string value; the
# text unchanged when it has no such member.
private def with_text_inside_string(text : String, name : String, insertion : String) : String
  key_at = text.index(%("#{name}"))
  return text unless key_at
  colon_at = text.index(':', key_at)
  return text unless colon_at
  quote_at = text.index('"', colon_at)
  return text unless quote_at
  text.insert(quote_at + 1, insertion)
end

# Whether *text* is in the narrow form, judged apart from `GameMessageFrame`:
# stdlib's pull parser reads one object whose members are among the six,
# each once, `kind` among them, the others strings and `world_order` an
# integer above Int64::MIN; and the raw bytes are ASCII, with no `\u` escape
# and no escape at all in the kind, and nothing but whitespace follows the
# object (stdlib's parser lets `,` and more follow a top-level value).
private def narrow_form?(text : String) : Bool
  return false unless text.bytes.all? { |byte| byte < 0x80 }
  list_of_raw_strings, outside_strings = raw_strings_and_the_rest(text)
  return false unless outside_strings.count('{') == 1 && outside_strings.count('}') == 1 && outside_strings.rstrip.ends_with?('}')
  return false if list_of_raw_strings.any? { |raw| has_unicode_escape?(raw) }
  list_of_raw_strings.each_cons_pair do |key, value|
    return false if key == "kind" && value.includes?('\\')
  end
  parser = JSON::PullParser.new(text)
  list_of_names_seen = [] of String
  parser.read_object do |name|
    raise JSON::ParseException.new("other member", 0, 0) unless LIST_OF_MEMBER_NAMES.includes?(name)
    raise JSON::ParseException.new("member twice", 0, 0) if list_of_names_seen.includes?(name)
    list_of_names_seen << name
    if name == "world_order"
      raise JSON::ParseException.new("Int64::MIN", 0, 0) if parser.read_int == Int64::MIN
    else
      parser.read_string
    end
  end
  parser.kind.eof? && list_of_names_seen.includes?("kind")
rescue JSON::ParseException | OverflowError
  false
end

private def has_unicode_escape?(raw : String) : Bool
  bytes = raw.to_slice
  index = 0
  while index < bytes.size
    return true if bytes[index] == '\\'.ord && bytes[index + 1]? == 'u'.ord
    index += bytes[index] == '\\'.ord ? 2 : 1
  end
  false
end

# The raw text of every JSON string in *text*, escapes as written, in order,
# and the text outside them.
private def raw_strings_and_the_rest(text : String) : {Array(String), String}
  list_of_raw_strings = [] of String
  outside_strings = String::Builder.new
  bytes = text.to_slice
  index = 0
  while index < bytes.size
    if bytes[index] == '"'.ord
      start = index + 1
      index = start
      while index < bytes.size && bytes[index] != '"'.ord
        index += bytes[index] == '\\'.ord ? 2 : 1
      end
      list_of_raw_strings << String.new(bytes[start, Math.min(index, bytes.size) - start])
    else
      outside_strings.write_byte(bytes[index])
    end
    index += 1
  end
  {list_of_raw_strings, outside_strings.to_s}
end

private def envelope_or_nil(text : String) : Envelope?
  Envelope.from_json(text)
rescue JSON::ParseException | JSON::SerializableError
  nil
end

private def unescaped(escaped : Bytes) : String
  String.from_json(%("#{String.new(escaped)}"))
end

# Checks one message: the frame reads it exactly when it is in the narrow
# form, never when `Envelope` refuses it, and then reads every field as
# `Envelope` does; and `OutgoingGameMessage` writes an envelope that reads
# back as the one the relay would have built. `code` and `player_id` are not
# compared: both paths ignore what the sender wrote there and pass on
# `room.code` and the sender's seat `player_id`.
private def check_message(text : String, writer : AmberGameKit::Relay::OutgoingGameMessage) : Nil
  frame = Frame.parse?(text.to_slice)
  envelope = envelope_or_nil(text)
  if frame.nil?
    narrow_form?(text).should be_false, failure_message: "refused a narrow message: #{text[0, 300].inspect}"
    return
  end
  narrow_form?(text).should be_true, failure_message: "read a message outside the narrow form: #{text[0, 300].inspect}"
  if envelope.nil?
    fail "read a message Envelope refuses: #{text[0, 300].inspect}"
  else
    String.new(frame.kind).should eq envelope.kind
    unescaped(frame.escaped_to_player_id).should eq envelope.to_player_id
    unescaped(frame.escaped_body).should eq envelope.body
    frame.body_bytesize.should eq envelope.body.bytesize
    frame.world_order.should eq envelope.world_order
    written = Envelope.from_json(String.new(writer.write(envelope.kind, "ABCD", "p1", frame, frame.world_order)))
    expected = Envelope.new(envelope.kind, "ABCD", "p1", to_player_id: envelope.to_player_id, body: envelope.body,
      world_order: frame.world_order)
    written.to_json.should eq expected.to_json
  end
end

describe AmberGameKit::Relay::GameMessageFrame do
  describe ".parse?" do
    it "reads every generated narrow message, every kind and boundary size, as Envelope does" do
      random = Random.new(20261204)
      writer = AmberGameKit::Relay::OutgoingGameMessage.new
      list_of_texts = Array.new(3_000) { generated_narrow_message(random) }
      list_of_texts.each do |text|
        Frame.parse?(text.to_slice).should_not be_nil, failure_message: "refused #{text[0, 300].inspect}"
        check_message(text, writer)
      end
      LIST_OF_KIND_NAMES.each do |kind_name|
        check_message(%({"kind":"#{kind_name}"}), writer)
      end
      LIST_OF_WORLD_ORDERS.each do |world_order|
        check_message(%({"kind":"snapshot","world_order":#{world_order}}), writer)
      end
    end

    it "agrees with Envelope on accept or refuse and on every field, over fuzzed messages" do
      random = Random.new(1521)
      writer = AmberGameKit::Relay::OutgoingGameMessage.new
      list_of_read_counts = [0, 0]
      20_000.times do
        text = generated_narrow_message(random)
        random.rand(1..3).times { text = mutated_message(random, text) }
        check_message(text, writer)
        list_of_read_counts[Frame.parse?(text.to_slice) ? 0 : 1] += 1
      end
      # Both sides of the line are exercised.
      list_of_read_counts.each(&.should(be > 1_000))
    end

    it "refuses the malformed and outside-the-form messages Envelope refuses or reads differently" do
      writer = AmberGameKit::Relay::OutgoingGameMessage.new
      list_of_texts = [
        "", " ", "{", "}", "{}", "[]", "null", %("kind"), %({"kind"}), %({"kind":}), %({"kind":"a"),
        %({"kind":"a"}}), %({"kind":"a",}), %({,"kind":"a"}), %({"kind":"a" "body":"b"}),
        %({"kind":"a","kind":"b"}), %({"kind":"a","body":"b","body":"c"}), %({"kind":"a","world_order":1,"world_order":2}),
        %({"kind":"a","role":"host"}), %({"kind":"a","Body":"x"}), %({"kind":"a","body":null}),
        %({"kind":7}), %({"kind":"a","world_order":"7"}), %({"kind":"a","world_order":-}),
        %({"kind":"a","world_order":-9223372036854775808}), %({"kind":"a","world_order":9223372036854775808}),
        %({"kind":"a","body":"\\u0041"}), %({"kind":"a","body":"\\x"}), %({"kind":"a","body":"tab\there"}),
        %({"kind":"a","body":"é"}), %({"kind":"é"}), %({"ki\\u006ed":"a"}), %({"k\\/ind":"a"}),
        %({"kind":"a"}\u0000), %({"kind":"a"}{"kind":"b"}),
      ]
      list_of_texts.each { |text| check_message(text, writer) }
    end
  end
end
