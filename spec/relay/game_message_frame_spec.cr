require "./spec_helper"

private def frame_of(text : String) : AmberGameKit::Relay::GameMessageFrame?
  AmberGameKit::Relay::GameMessageFrame.parse?(text.to_slice)
end

describe AmberGameKit::Relay::GameMessageFrame do
  describe ".parse?" do
    it "reads a position and a snapshot as phones send them" do
      position = frame_of(%({"kind":"position","code":"ABCD","body":"[\\"start\\",12.5,40.25,\\"r\\",1,1234.5,77]"})).not_nil!
      String.new(position.kind).should eq "position"
      String.new(position.escaped_body).should eq %([\\"start\\",12.5,40.25,\\"r\\",1,1234.5,77])
      position.body_bytesize.should eq %(["start",12.5,40.25,"r",1,1234.5,77]).bytesize
      position.world_order.should eq 0

      snapshot = frame_of(%( { "kind" : "snapshot", "body":"{\\"pad\\":\\"www\\"}\\n", "world_order": 42 , "to_player_id":"p1" } )).not_nil!
      snapshot.world_order.should eq 42
      snapshot.body_bytesize.should eq %({"pad":"www"}\n).bytesize
      String.new(snapshot.escaped_to_player_id).should eq "p1"
    end

    it "agrees with Envelope on every field it reads" do
      list_of_texts = [
        %({"kind":"position","body":"a\\\\b\\/c\\td"}),
        %({"kind":"snapshot","code":"WXYZ","player_id":"spoof","body":"","world_order":-7}),
        %({"kind":"cheer"}),
      ]
      list_of_texts.each do |text|
        frame = frame_of(text).not_nil!
        envelope = AmberGameKit::Relay::Envelope.from_json(text)
        String.new(frame.kind).should eq envelope.kind
        frame.body_bytesize.should eq envelope.body.bytesize
        frame.world_order.should eq envelope.world_order
        String.from_json(%("#{String.new(frame.escaped_body)}")).should eq envelope.body
      end
    end

    it "leaves every other form to Envelope" do
      list_of_texts = [
        %({"kind":"position","body":"caf\\u00e9"}),                # \u escape
        %({"kind":"position","body":"café"}),                      # non-ASCII
        %({"kind":"position","role":"host"}),                      # another member
        %({"kind":"position","kind":"snapshot"}),                  # a member twice
        %({"kind":"position","world_order":1.5}),                  # not an integer
        %({"kind":"position","world_order":01}),                   # leading zero
        %({"kind":"position","world_order":99999999999999999999}), # past Int64
        %({"kind":"position","body":["a"]}),                       # not a string
        %({"kind":"position"} x),                                  # trailing bytes
        %({"kind":"position",}),                                   # trailing comma
        %({"kind":"posi\\tion"}),                                  # escaped kind
        %({"body":"no kind"}),                                     # no kind
        %({"kind":"position","body":"open),                        # cut short
        %({"kind":"position","body":"tab\there"}),                 # raw control byte
        %([1,2]),
        "",
      ]
      list_of_texts.each do |text|
        frame_of(text).should be_nil
      end
    end
  end
end
