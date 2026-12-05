require "./spec_helper"

include AmberGameKit::Relay

# Each character `String#to_json` must escape, in one string.
private ESCAPED_CHARACTERS = "q\"b\\n\nc\u0001"

describe OutgoingGameMessage do
  describe "#write" do
    it "writes the bytes Envelope#to_json writes when every escaped field holds a quote, a backslash, a newline and a control byte" do
      # The frame's fields keep the sender's escaping, and a frame never holds
      # a `\u` escape, so its body and `to_player_id` carry the three escapes
      # the reader admits.
      sent_text = %({"kind":"position","to_player_id":"to \\"x\\" \\\\ \\n","body":"[\\"q\\\\\\"\\n\\"]","world_order":-7})
      frame = GameMessageFrame.parse?(sent_text.to_slice).should_not be_nil
      sent = Envelope.from_json(sent_text)
      written = OutgoingGameMessage.new.write("kind #{ESCAPED_CHARACTERS}", "code #{ESCAPED_CHARACTERS}",
        "player #{ESCAPED_CHARACTERS}", frame, frame.world_order)
      expected = Envelope.new("kind #{ESCAPED_CHARACTERS}", "code #{ESCAPED_CHARACTERS}", "player #{ESCAPED_CHARACTERS}",
        to_player_id: sent.to_player_id, body: sent.body, world_order: frame.world_order).to_json
      String.new(written).should eq expected
    end

    it "escapes every control byte as String#to_json does" do
      list_of_control_characters = (0..0x1f).map(&.chr).join
      frame = GameMessageFrame.parse?(%({"kind":"position"}).to_slice).should_not be_nil
      written = OutgoingGameMessage.new.write(list_of_control_characters, "ABCD", "p1", frame, 0_i64)
      expected = Envelope.new(list_of_control_characters, "ABCD", "p1").to_json
      String.new(written).should eq expected
    end
  end
end
