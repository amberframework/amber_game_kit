module AmberGameKit::Mac
  # When an answer reads an envelope's body, then it is parsed as *T*, and a
  # body that is not a *T* gives nil instead of raising.
  struct ParseBody(T)
    def initialize(@body : String)
    end

    def perform : T?
      T.from_json(@body)
    rescue JSON::ParseException
      nil
    end
  end
end
