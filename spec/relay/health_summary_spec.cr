require "./spec_helper"

# Kit issue #11 item 5: the health line names the address the relay saw.
describe AmberGameKit::Relay::HealthSummary do
  describe "#text" do
    it "ends the line with the address it was given, and leaves it out when given none" do
      registry = spec_registry
      plain = AmberGameKit::Relay::HealthSummary.new(registry, "sample").text
      plain.should start_with("sample relay ok, 0 rooms open")
      plain.should_not contain("seen as")
      AmberGameKit::Relay::HealthSummary.new(registry, "sample", "203.0.113.7").text.should eq("#{plain}, seen as 203.0.113.7")
    end
  end

  describe ".of_request" do
    it "names the visitor the proxy header carries from loopback, as the per-network limits see it" do
      registry = spec_registry
      request = HTTP::Request.new("GET", "/sample/health", HTTP::Headers{"X-Game-Client-Address" => "203.0.113.7"})
      request.remote_address = Socket::IPAddress.new("127.0.0.1", 50_000)
      AmberGameKit::Relay::HealthSummary.of_request(registry, "sample", request).text.should end_with(", seen as 203.0.113.7")
    end

    it "names the peer itself when the header comes from anywhere but loopback" do
      registry = spec_registry
      request = HTTP::Request.new("GET", "/sample/health", HTTP::Headers{"X-Game-Client-Address" => "203.0.113.7"})
      request.remote_address = Socket::IPAddress.new("198.51.100.20", 50_000)
      AmberGameKit::Relay::HealthSummary.of_request(registry, "sample", request).text.should end_with(", seen as 198.51.100.20")
    end
  end
end
